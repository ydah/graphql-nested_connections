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
        cursor = plan.after && CursorCodec.decode(context, plan.after, target)
        keys = parents.map { |parent| parent[target.parent_key] }
        mismatched = ->(key) { cursor && config.cursor_scope == :parent && key != cursor.parent_key }
        slices = keys.reject(&mismatched).uniq.each_slice(config.max_parents_per_query).to_a
        base = base_relation(config, target, context)
        payload = { field: config.field.path, parents: parents.size, strategy: config.strategy,
                    count_query: plan.total_count }

        ActiveSupport::Notifications.instrument(EVENT, payload) do
          pages = slices.flat_map { |ids| load_page(base.where(target.foreign_key => ids), target, plan.first, cursor) }
                        .group_by { |record| record[target.foreign_key] }
          payload[:rows] = pages.sum { |_, records| records.size }
          counts = lazy_counts(base, target, slices)
          counts.call if plan.total_count

          keys.map do |key|
            next GraphQL::ExecutionError.new("Cursor belongs to another parent") if mismatched.call(key)

            page = pages.fetch(key, [])
            PreloadedConnection.new(
              nodes: page.first(plan.first), has_next_page: page.size > plan.first, has_previous_page: !cursor.nil?,
              counts: counts, parent_key: key, target: target, context: context
            )
          end
        end
      end

      def self.base_relation(config, target, context)
        relation = target.klass.all
        relation = target.reflection.scope_for(relation) if target.reflection.scope
        node_type = config.field.type.unwrap
        node_type = node_type.node_type if node_type.respond_to?(:node_type)
        scoped = node_type.scope_items(relation, context)
        return scoped if scoped.is_a?(ActiveRecord::Relation)

        raise ConfigurationError, "#{node_type.graphql_name}.scope_items must return an ActiveRecord::Relation"
      end

      # select_all + instantiate, so the ranking column is read and dropped instead of becoming an attribute.
      def self.load_page(relation, target, first, cursor)
        page = Query.page(relation, target, first, cursor)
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
