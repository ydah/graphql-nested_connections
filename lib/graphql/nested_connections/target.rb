# frozen_string_literal: true

module GraphQL
  module NestedConnections
    # How one parent model reaches the children of one field. `holder` is the reflection whose table holds the parent's
    # key: the association itself, or the first of those it goes through.
    class Target
      OWNER = "__nc_owner"
      LINK = "__nc_link"
      PAIRS = "__nc_pairs"

      attr_reader :klass, :order, :order_name

      def initialize(parent_class, reflection, order, order_name = nil)
        @parent_class = parent_class
        @reflection = reflection
        @through = reflection.through_reflection
        @source = reflection.source_reflection if @through
        @holder = reflection
        @holder = @holder.through_reflection while @holder.through_reflection?
        @klass = reflection.klass
        @order = order.map { |column, direction| [column, simplify(column, direction)] }
        @order_name = order_name
        @parent_columns, @owner_columns = join_columns(@holder)
      end

      def through? = !@through.nil?

      # The columns of the page and count queries that tell which parent a row belongs to.
      def owners
        table, names = through? ? [Arel::Table.new(PAIRS), owner_aliases] : [klass.arel_table, @owner_columns]
        names.map { |name| table[name] }
      end

      # The names the parent's key goes by where it is not in the children's own columns.
      def owner_aliases = @owner_columns.each_index.map { |i| i.zero? ? OWNER : "#{OWNER}#{i}" }

      # A parent's key is one value, or an array when the key has several columns. nil when a column is NULL.
      def parent_key(parent)
        values = @parent_columns.map { |name| parent[name] }
        return key(values) unless values.any?(nil)

        # Active Record finds no children then, as if the parent had none.
        missing = @parent_columns.zip(values).filter_map { |name, value| name if value.nil? }
        return unless parent.persisted? && missing.intersect?(Array(parent.class.primary_key))

        raise ConfigurationError, "a #{parent.class.name} was loaded without #{missing.join(", ")}, which finds its " \
                                  "#{@reflection.name}"
      end

      # The key of the parent a row belongs to, from the owner columns' values as the database returned them. The column
      # may have another type than the parent's key, as a polymorphic id that is a string.
      # Active Record's calculations have decoded the values already on some databases, and a binary one must not be
      # decoded twice.
      def owner_key(values, decoded: false)
        key(values.zip(key_types).map do |value, (type, parent_type)|
          value = type.deserialize(decoded ? type.serialize(value) : value)
          type == parent_type ? value : parent_type.cast(value)
        end)
      end

      # What Active Record gives for no children: the sum is 0 as the column's type has it, or 0 for an SQL expression.
      def empty_aggregate(operation, column)
        return (0 if operation == :count) unless operation == :sum

        type = klass.type_for_attribute(column.to_s.split(".").last)
        type = type.subtype if type.is_a?(ActiveRecord::Enum::EnumType)
        type.deserialize(0)
      end

      # The parent's column that Active Record's own post.comments.size reads, or nil.
      def counter_cache_column
        return unless @reflection.has_active_cached_counter?

        column = @reflection.counter_cache_column
        column if @parent_class.columns_hash.key?(column)
      end

      # The children with the association's conditions, before they are limited to some parents.
      def relation
        relation = scoped
        if nested? && relation.having_clause.any?
          raise ConfigurationError, "#{@reflection.name} has a scope with having, which a join leaves out"
        end
        return relation unless nested? || joint_scope?

        # #pairs applies the conditions, which need the other tables.
        relation = relation.unscope(:where, :joins, :left_outer_joins, :group, :having)
        relation.references_values = []
        relation
      end

      def for_parents(relation, keys)
        return where_key(relation, @owner_columns, keys) unless through?

        pairs = pairs(keys).arel.as(PAIRS)
        links = link_columns.each_with_index
        on = links.map { |name, i| klass.arel_table[name].eq(pairs["#{LINK}#{i}"]) }.reduce(:and)
        relation.joins(klass.arel_table.join(pairs).on(on).join_sources)
      end

      # The children of the one parent that the key marks stand for. IN lets the database choose: read the parent's
      # children and sort them, or read all children in order and stop when enough of them are the parent's.
      def for_parent(relation, marks)
        return where_key(relation, @owner_columns, marks) unless through?

        pairs = pairs(marks)
        links = pairs.distinct(false).reselect(*pairs.select_values.drop(marks.size))
        columns = Arel::Nodes::Grouping.new(link_columns.map { |name| klass.arel_table[name] })
        relation.where(Arel::Nodes::In.new(columns, links.arel.ast))
      end

      # Stand for one parent's key in the SQL of for_parent. Random, so that no value in the query can hold one.
      def key_marks = Array.new(@owner_columns.size) { Arel.sql("__nc_key_#{SecureRandom.hex(8)}") }

      # The SQL of every key's values, in place of the key marks. NULL, which equals nothing, for one that the column
      # cannot hold.
      def quote_keys(keys)
        types = key_types.map(&:first)
        @holder.klass.with_connection do |connection|
          keys.map do |key|
            (types.one? ? [key] : key).zip(types).map do |value, type|
              type.serializable?(value) ? connection.quote(type.serialize(value)).to_s : "NULL"
            end
          end
        end
      end

      # What parent.comments would do, so that comment.post does not query for the parent again. Active Record would
      # look the inverse up for every child, and compare a foreign key that has found the parent already.
      def link(parent, child)
        child.association(inverse).target = parent if inverse
      end

      # The parents' keys as a query, for LATERAL to join the children to.
      def parents(keys)
        columns = @parent_columns.zip(owner_aliases).map { |name, as| @parent_class.arel_table[name].as(as) }
        where_key(@parent_class.unscoped, @parent_columns, keys).select(columns).distinct
      end

      # A LIMIT per parent where it can stop early, that is, where an index leads to a parent's children. Without one it
      # would scan the whole child table once per parent. Through a join it has to read all of a parent's children
      # anyway.
      def best_strategy
        @best_strategy ||= begin
          indexed = !through? && indexes.any? { |columns| holder_keys.include?(columns.first.first) }
          (%i[lateral union].find { |strategy| obstacle(strategy).nil? } if indexed) || :window
        end
      end

      # Why the strategy cannot work here, or nil.
      def obstacle(strategy)
        case strategy
        when :union then "needs PostgreSQL, MySQL or SQLite" unless adapter.match?(/postg|mysql|trilogy|sqlite/i)
        when :lateral
          if !adapter.match?(/postg/i) then "needs PostgreSQL"
          elsif through? then "cannot go through another association"
          elsif key_types.any? { |types| types.map(&:type).uniq.size > 1 }
            "needs the foreign key and the parent's key to have the same type"
          elsif @parent_class.connection_specification_name != klass.connection_specification_name
            "needs the parents and the children in one database"
          end
        end
      end

      # SQLite allows expressions 1000 levels deep, and Active Record's condition on several columns takes one per key.
      # Half of that leaves room for scopes. It also allows 500 SELECTs in a UNION ALL.
      def max_parents(strategy = nil) = (500 if sqlite? && (@owner_columns.size > 1 || strategy == :union))

      def sqlite? = adapter.match?(/sqlite/i)

      # An infinite number or NaN for a condition, or nil when the column cannot have it. Active Record would quote it
      # as a text on SQLite, where every number is less than a text.
      def float(value, type)
        return if value.nan? && type.type != :float
        return value if adapter.match?(/postg/i)

        Arel.sql(value.positive? ? "9e999" : "-9e999") if sqlite? && value.infinite?
      end

      def nullable?(column) = klass.columns_hash[column].null

      # Whether NULL comes after every value. By itself PostgreSQL takes it for the largest value, the others for the
      # smallest.
      def nulls_last?(column, direction)
        return false if !nullable?(column) || direction.end_with?("nulls_first")

        direction.end_with?("nulls_last") || (direction == :asc) == adapter.match?(/postg/i)
      end

      # Not on MySQL, whose range scan takes "or NULL", and which sorts all NULLs of a parent in a query of their own.
      def split_nulls? = adapter.match?(/postg/i)

      # [[column, direction], ...] of every index that the queries can use.
      def indexes
        model = @holder.klass
        indexes = model.with_connection { |connection| connection.indexes(model.table_name) }
        indexes.select { |index| index.where.nil? || condition_met?(index.where) }.map do |index|
          Array(index.columns).map do |column|
            direction = (index.orders.is_a?(Hash) ? index.orders[column] : index.orders).to_s.downcase.tr(" ", "_")
            [column, (direction.match?(/\A(asc|desc)/) ? direction : "asc_#{direction}".chomp("_")).to_sym]
          end
        end
      end

      # [model, columns that hold the key, rest of the order] of the index the queries want.
      def wanted_index
        return if @owner_columns == Array(@holder.klass.primary_key)

        columns = through? ? [] : order.to_h.except(*holder_keys).to_a
        # Only PostgreSQL has indexes with NULL anywhere else than by itself.
        columns = columns.take_while { |_, direction| %i[asc desc].include?(direction) } unless adapter.match?(/postg/i)
        [@holder.klass, holder_keys, columns]
      end

      private

      # The name of the children's association that leads back to the parent, or nil.
      def inverse
        return @inverse if defined?(@inverse)

        @inverse = through? ? nil : @reflection.inverse_of&.name
      end

      # Without the place of NULL where that is the database's own, or the column has none.
      def simplify(column, direction)
        plain = Query.descending?(direction) ? :desc : :asc
        nulls_last?(column, direction) == nulls_last?(column, plain) ? plain : direction
      end

      # [type of the column that holds the parent's key, type of the key in the parent's own table], for every column.
      def key_types
        @key_types ||= @owner_columns.zip(@parent_columns).map do |owner, parent|
          type = @parent_class.type_for_attribute(parent)
          [nested? ? type : @holder.klass.type_for_attribute(owner), type]
        end
      end

      # Whether the association limits the children to those in a partial index.
      # ponytail: compares which columns the conditions name, not what they say about them; only the database could.
      def condition_met?(index_condition)
        association = apply_scope(@holder, @holder.klass.all).to_sql
        named = ->(sql) { @holder.klass.column_names.select { |name| sql.match?(/\b#{Regexp.escape(name)}\b/) } }
        (named.call(index_condition) - named.call(association) - holder_keys).empty?
      end

      def adapter = klass.with_connection(&:adapter_name)

      def holder_keys = [@holder.type, *@owner_columns].compact

      def key(values) = values.one? ? values.first : values

      # keys may be key_marks.
      def where_key(relation, columns, keys)
        if keys.first.is_a?(Arel::Nodes::SqlLiteral)
          table = relation.klass.arel_table
          return relation.where(columns.zip(keys).map { |name, mark| table[name].eq(mark) }.reduce(:and))
        end

        relation.where((columns.one? ? columns.first : columns) => keys)
      end

      # The association's children with its scope and its source's.
      def scoped
        sources = [@reflection]
        sources << sources.last.source_reflection while sources.last.through_reflection?
        relation = sources.reverse.reduce(klass.all) { |scoped, source| apply_scope(source, scoped) }
        as = sources.last
        return relation unless as.type

        relation.where(as.type => (@through ? @through.klass : @parent_class).polymorphic_name)
      end

      # Whether the children are more than one association away.
      def nested? = through? && (!@through.equal?(@holder) || @source.through_reflection?)

      # Whether a scope has a condition on the other table of a through association. Active Record notes the tables that
      # a Hash condition or #references names.
      def joint_scope?
        return @joint_scope if defined?(@joint_scope)

        names = ->(relation, model) { relation.references_values.map(&:to_s).include?(model.table_name) }
        @joint_scope = through? && !nested? && @through.klass.table_name != klass.table_name &&
                       (names.call(scoped, @through.klass) || names.call(through_relation, klass))
      end

      # The columns that an association without through: compares, first those of the model that has it and then those
      # of the other. Not join_foreign_key and join_primary_key, which Rails 8.2 no longer has.
      def join_columns(reflection)
        keys = [reflection.foreign_key]
        if reflection.belongs_to?
          keys.push(reflection.association_primary_key((klass if reflection.polymorphic?)))
        else
          keys.unshift(reflection.active_record_primary_key)
        end
        keys.map { |columns| Array(columns).map(&:to_s) }
      end

      # The children's columns that #pairs links to.
      def link_columns = nested? || joint_scope? ? Array(klass.primary_key) : join_columns(@source).last

      # The rows of the through table, for all parents.
      def through_relation = apply_scope(@through, @through.klass.all).unscope(:order, :select, :limit, :offset)

      # DISTINCT, because two rows of the through table may link the same parent and child, and a page (and its
      # cursors) must hold a child once.
      def pairs(keys)
        return nested_pairs(keys) if nested?

        table = @through.klass.arel_table
        relation = where_key(through_relation, @owner_columns, keys)
        relation = relation.where(@through.type => @parent_class.polymorphic_name) if @through.type
        source_type = @reflection.options[:source_type]
        relation = relation.where(@source.foreign_type => source_type) if source_type
        owners = @owner_columns.zip(owner_aliases).map { |name, as| table[name].as(as) }
        return joint_pairs(relation, owners) if joint_scope?

        links = join_columns(@source).first.each_with_index.map { |name, i| table[name].as("#{LINK}#{i}") }
        relation.select(*owners, *links).distinct
      end

      def joint_pairs(through, owners)
        table = @through.klass.arel_table
        on = join_columns(@source).transpose.map { |link, child| klass.arel_table[child].eq(table[link]) }.reduce(:and)
        links = Array(klass.primary_key).each_with_index.map { |name, i| klass.arel_table[name].as("#{LINK}#{i}") }
        plain = [scoped, through].map { |relation| relation.unscope(:order, :select, :includes, :eager_load, :preload) }
        plain.first.joins(klass.arel_table.join(table).on(on).join_sources).merge(plain.last)
             .select(*owners, *links).distinct
      end

      # Active Record joins what lies between, with every scope on the way.
      def nested_pairs(keys)
        relation = where_key(@parent_class.unscoped, @parent_columns, keys).joins(@reflection.name)
        owners = @parent_columns.zip(owner_aliases).map { |name, as| @parent_class.arel_table[name].as(as) }
        child = child_table(relation)
        links = Array(klass.primary_key).each_with_index.map { |name, i| child[name].as("#{LINK}#{i}") }
        relation.select(*owners, *links).distinct
      end

      # Active Record joins the children last, under an alias when their table is in the query already.
      def child_table(relation)
        tables = relation.arel.join_sources.map(&:left)
        tables.reverse.find do |table|
          (table.is_a?(Arel::Nodes::TableAlias) ? table.relation : table).try(:name) == klass.table_name
        end
      end

      def apply_scope(reflection, relation) = reflection.scope ? reflection.scope_for(relation) : relation
    end
  end
end
