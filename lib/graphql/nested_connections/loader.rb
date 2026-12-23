# frozen_string_literal: true

module GraphQL
  module NestedConnections
    # Loads one field for a batch of parents and returns one PreloadedConnection (or ExecutionError) per parent,
    # in the parents' order.
    module Loader
      def self.call(config, parents, context, plan)
        return [] if parents.empty?
        unless parents.all?(ActiveRecord::Base)
          raise ConfigurationError, "#{config.field.path}: parents must be ActiveRecord records"
        end

        target = config.target(parents.first.class)
        after, before = [plan.after, plan.before].map { |cursor| cursor && CursorCodec.decode(context, cursor, target) }
        keys = parents.map { |parent| parent[target.parent_key] }
        owners = config.cursor_scope == :parent ? [after, before].compact.map(&:parent_key) : []
        mismatched = ->(key) { owners.any? { |owner| owner != key } }
        slices = keys.reject(&mismatched).uniq.each_slice(config.max_parents_per_query).to_a
        base = base_relation(config, target, context)
        payload = { field: config.field.path, parents: parents.size, strategy: config.strategy,
                    count_query: plan.total_count }

        ActiveSupport::Notifications.instrument(EVENT, payload) do
          records = slices.flat_map do |ids|
            load_page(Query.page(base.where(target.foreign_key => ids), target, plan, after, before), target)
          end
          pages = preload(records, base).group_by { |record| record[target.foreign_key] }
          payload[:rows] = pages.sum { |_, records| records.size }
          counts = lazy_counts(base, target, slices)
          counts.call if plan.total_count

          keys.map do |key|
            next GraphQL::ExecutionError.new("Cursor belongs to another parent") if mismatched.call(key)

            PreloadedConnection.new(**cut(pages.fetch(key, []), plan), counts: counts, parent_key: key, target: target,
                                                                       context: context)
          end
        end
      end

      # The rows hold one more than the page when there are more in the direction it was read. On the other side of a
      # cursor there is always at least the row the cursor points at.
      def self.cut(rows, plan)
        nodes = rows.first(plan.size)
        more = rows.size > nodes.size
        if plan.backward?
          { nodes: nodes.reverse, has_next_page: !plan.before.nil?, has_previous_page: !plan.after.nil? || more }
        else
          page = plan.last ? nodes.last(plan.last) : nodes
          { nodes: page, has_next_page: !plan.before.nil? || more,
            has_previous_page: !plan.after.nil? || page.size < nodes.size }
        end
      end

      def self.base_relation(config, target, context)
        relation = target.klass.all
        relation = target.reflection.scope_for(relation) if target.reflection.scope
        node_type = config.field.type.unwrap
        node_type = node_type.node_type if node_type.respond_to?(:node_type)
        scoped = node_type.scope_items(relation, context)
        unless scoped.is_a?(ActiveRecord::Relation)
          raise ConfigurationError, "#{node_type.graphql_name}.scope_items must return an ActiveRecord::Relation"
        end
        if scoped.limit_value || scoped.offset_value
          raise ConfigurationError, "#{config.field.path}: a limit or offset would apply to all parents together"
        end

        normalize(scoped, target.klass)
      end

      # The page and count queries choose their own columns and order. DISTINCT, GROUP BY and eager loading do not
      # survive an added column, so such a relation becomes a condition on the primary key.
      def self.normalize(relation, klass)
        plain = relation.unscope(:order, :select)
        return plain unless relation.distinct_value || relation.group_values.any? || relation.eager_loading?

        associations = relation.preload_values + relation.includes_values + relation.eager_load_values
        klass.unscoped.where(klass.primary_key => plain.select(klass.arel_table[klass.primary_key]))
             .preload(associations)
      end

      def self.preload(records, relation)
        associations = relation.preload_values + relation.includes_values
        return records if associations.empty?

        ActiveRecord::Associations::Preloader.new(records: records, associations: associations).call
        records
      end

      # select_all + instantiate, so the ranking column is read and dropped instead of becoming an attribute.
      def self.load_page(page, target)
        result = target.klass.with_connection do |connection|
          connection.select_all(page.arel, "#{target.klass.name} Load")
        end
        result.map { |row| target.klass.instantiate(row.except(Query::RANK), result.column_types) }
      end

      # Shared by every connection of the batch, so an unselected totalCount costs nothing and a selected one
      # costs one query per slice, not one per parent.
      def self.lazy_counts(base, target, slices)
        counts = nil
        lambda do
          counts ||= slices.map { |ids| base.where(target.foreign_key => ids).group(target.foreign_key).count }
                           .reduce({}, :merge)
        end
      end
    end
  end
end
