# frozen_string_literal: true

module GraphQL
  module NestedConnections
    # Extend a GraphQL object type with this to get nested_connection and top_n.
    module DSL
      def nested_connection_configs
        @nested_connection_configs ||= {}
      end

      def nested_connection(name, type, association: name, order: {}, model: nil, cursor_scope: :parent,
                            max_parents_per_query: 1000, strategy: :auto, extras: [], **)
        batch_method = :"__nc_#{name}"
        field = field(name, type, resolve_batch: batch_method, extras: extras | [:lookahead], scope: false, **)
        config = Config.new(field: field, association: association, order: order, model: model,
                            cursor_scope: cursor_scope, max_parents_per_query: max_parents_per_query,
                            strategy: strategy)
        nested_connection_configs[field.original_name] = config

        define_batch_method(batch_method) do |objects, context, lookahead:, **|
          Loader.call(config, objects, context, Planner.plan(lookahead, context))
        end
        define_method(field.method_sym) do |lookahead:, **|
          dataload(Source, config, Planner.plan(lookahead, context), context, object)
        end
        field
      end

      def top_n(name, type, limit:, association: name, order: {}, model: nil, max_parents_per_query: 1000,
                strategy: :auto, **)
        batch_method = :"__nc_#{name}"
        field = field(name, type, resolve_batch: batch_method, scope: false, **)
        config = Config.new(field: field, association: association, order: order, model: model, cursor_scope: :parent,
                            max_parents_per_query: max_parents_per_query, strategy: strategy, limit: limit)
        nested_connection_configs[field.original_name] = config
        plan = Planner::Plan.new(first: limit)

        define_batch_method(batch_method) do |objects, context, **|
          Loader.call(config, objects, context, plan).map(&:nodes)
        end
        define_method(field.method_sym) do |**|
          dataload(Source, config, plan, context, object).nodes
        end
        field
      end

      private

      # The object type resolves the field, also when an interface defines it.
      def define_batch_method(name, &)
        is_a?(Class) ? define_singleton_method(name, &) : resolver_methods { define_method(name, &) }
      end
    end
  end
end
