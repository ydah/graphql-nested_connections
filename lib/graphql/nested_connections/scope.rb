# frozen_string_literal: true

module GraphQL
  module NestedConnections
    # The children of all parents that an operation gets: those of the association that filter: and scope_items leave.
    Scope = Data.define(:target, :relation, :narrowed) do
      def self.of(config, target, plan, context)
        node_type = config.node_type
        children = target.relation
        scoped = node_type.scope_items(config.filter(children, plan.filter, context), context)
        unless scoped.is_a?(ActiveRecord::Relation)
          raise ConfigurationError, "#{node_type.graphql_name}.scope_items must return an ActiveRecord::Relation"
        end
        if scoped.limit_value || scoped.offset_value
          raise ConfigurationError, "#{config.field.path}: a limit or offset would apply to all parents together"
        end

        new(target: target, relation: normalize(scoped, target.klass), narrowed: !scoped.equal?(children))
      end

      # The page and count queries choose their own columns and order. DISTINCT, GROUP BY and eager loading do not
      # survive an added column, so such a relation becomes a condition on the primary key.
      def self.normalize(relation, klass)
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
      private_class_method :normalize

      # Equal for two operations that load the same children, and the same with them.
      def key
        [target, narrowed, relation.to_sql, relation.preload_values, relation.includes_values, relation.readonly_value,
         relation.strict_loading_value]
      end
    end
  end
end
