# frozen_string_literal: true

module GraphQL
  module NestedConnections
    # The pages and counts of one field for a batch of parents. Both load once for the whole batch, when first asked
    # for, so what the query does not select costs nothing.
    class Batch
      attr_reader :target

      def initialize(config, target, plan, cursors, parents, context)
        @config = config
        @target = target
        @plan = plan
        @after, @before = cursors
        @parents = parents # { parent key => record }
        @context = context
        @base = base_relation
        @loaded = {}
        @errors = {}
        @locks = Hash.new { |locks, name| locks[name] = Mutex.new }
      end

      def strategy = @config.strategy(target)

      # { parent key => records }, holding one row past the page when there are more in the direction it was read. A
      # list does not tell whether there are more.
      def rows
        once(:rows) do
          rows = {}
          limit = @config.limit || (@plan.size + 1)
          slices(@parents.keys, @config.strategy(target)).each do |keys|
            load_rows(Query.page(strategy, @base, target, @plan, @after, @before, keys, limit), rows)
          end
          preload(rows.values.flatten)
          rows
        end
      end

      # { parent key => totalCount }. A page that holds all of a parent's children already tells their number.
      def counts
        once(:counts) do
          counts = @after || @before || !@loaded.key?(:rows) ? {} : complete_pages
          counts = cached_counts.merge(counts) if @config.counter_cache? && !@narrowed
          uncounted = @parents.keys - counts.keys
          @count_query = uncounted.any?
          max = @config.max_count
          slices(uncounted, (strategy if max)).each { |keys| load_counts(count_query(keys, max), counts) }
          max ? counts.transform_values { |count| [count, max].min } : counts
        end
      end

      # A page that starts at the first child tells it too.
      def empty?(key)
        return !rows.key?(key) if @loaded.key?(:rows) && !@after && !@before

        counts.fetch(key, 0).zero?
      end

      # { parent key => value } without the parents that have no children.
      def aggregates(operation, column)
        once([operation, column]) do
          slices(@parents.keys).each_with_object({}) do |keys, values|
            # Active Record would join the associations of includes, and cast the keys if it knew their columns.
            owners = target.owners.map { |owner| Arel.sql(Arel::Nodes::Grouping.new(owner).to_sql(target.klass)) }
            children = target.for_parents(@base, keys).unscope(:includes, :preload).group(*owners)
            children.calculate(operation, column).each do |key, value|
              values[target.owner_key(Array.wrap(key), decoded: true)] = value
            end
          end
        end
      end

      # Whether #counts ran a query.
      def count_query? = @count_query == true

      # On the other side of a cursor there is always at least the row the cursor points at.
      def page(key)
        rows = self.rows.fetch(key, [])
        nodes = rows.first(@plan.size)
        more = rows.size > nodes.size
        return [nodes.reverse, !@before.nil?, !@after.nil? || more] if @plan.backward?

        page = @plan.last ? nodes.last(@plan.last) : nodes
        [page, !@before.nil? || more, !@after.nil? || page.size < nodes.size]
      end

      private

      # With AsyncDataloader, the fields of other parents run while the first one waits for the database. A failed query
      # would fail for them too, perhaps after a long time. graphql-ruby changes the errors it rescues.
      def once(name)
        @locks[name].synchronize do
          raise @errors[name].dup if @errors.key?(name)

          @loaded.fetch(name) { @loaded[name] = yield }
        rescue StandardError => e
          @errors[name] ||= e
          raise
        end
      end

      def slices(keys, strategy = nil)
        keys.each_slice([@config.max_parents_per_query, target.max_parents(strategy)].compact.min)
      end

      def complete_pages
        @parents.keys.to_h { |key| [key, rows.fetch(key, []).size] }.select { |_, size| size <= @plan.size }
      end

      # Without the parents that were loaded without the column.
      def cached_counts
        column = target.counter_cache_column
        @parents.transform_values { |parent| parent[column] if parent.has_attribute?(column) }.compact
      end

      # select_all + instantiate, so the columns the query added are read and dropped instead of becoming attributes.
      def load_rows(query, rows)
        result = select_all(query.arel, "Load")
        names = target.owners.map { |owner| owner.name.to_s }
        # Like Active Record's own queries: the database's types are only for columns the model does not know.
        types = result.column_types.except(*target.klass.attribute_types.keys)
        added = [Query::RANK, *target.owner_aliases]
        owner_keys = Hash.new { |keys, values| keys[values] = target.owner_key(values) }
        result.each do |row|
          key = owner_keys[row.values_at(*names)]
          # The database may match a key that differs, for example in case. Like preload, that is not a child.
          next unless (parent = @parents[key])

          record = target.klass.instantiate(row.except(*added), types)
          record.readonly! if @base.readonly_value
          record.strict_loading! if @base.strict_loading_value
          target.link(parent, record)
          (rows[key] ||= []) << record
        end
      end

      def count_query(keys, max)
        return Query.capped_count(strategy, @base, target, keys, max) if max

        Query.count(target.for_parents(@base, keys), target).arel
      end

      def load_counts(query, counts)
        select_all(query, "Count").rows.each do |*key, count|
          counts[target.owner_key(key)] = count
        end
      end

      def select_all(query, name)
        name = "#{target.klass.name} #{name}"
        target.klass.with_connection { |connection| connection.select_all(query, name) }
      end

      def base_relation
        node_type = @config.node_type
        children = target.relation
        scoped = node_type.scope_items(@config.filter(children, @plan.filter, @context), @context)
        unless scoped.is_a?(ActiveRecord::Relation)
          raise ConfigurationError, "#{node_type.graphql_name}.scope_items must return an ActiveRecord::Relation"
        end

        @narrowed = !scoped.equal?(children)
        if scoped.limit_value || scoped.offset_value
          raise ConfigurationError, "#{@config.field.path}: a limit or offset would apply to all parents together"
        end

        normalize(scoped, target.klass)
      end

      # The page and count queries choose their own columns and order. DISTINCT, GROUP BY and eager loading do not
      # survive an added column, so such a relation becomes a condition on the primary key.
      def normalize(relation, klass)
        plain = relation.unscope(:order, :select)
        return plain unless relation.distinct_value || relation.group_values.any? || relation.eager_loading?

        associations = relation.preload_values + relation.includes_values + relation.eager_load_values
        if relation.eager_loading?
          joined = relation.includes_values + relation.eager_load_values
          plain = plain.unscope(:includes, :eager_load).left_outer_joins(*joined)
        end
        key = Array(klass.primary_key).map { |column| klass.arel_table[column] }
        klass.unscoped.where(Arel::Nodes::Grouping.new(key).in(plain.select(*key).arel)).preload(associations)
             .readonly(relation.readonly_value).strict_loading(relation.strict_loading_value)
      end

      def preload(records)
        associations = @base.preload_values + @base.includes_values
        return if associations.empty?

        ActiveRecord::Associations::Preloader.new(records: records, associations: associations).call
      end
    end
  end
end
