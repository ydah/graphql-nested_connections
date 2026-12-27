# frozen_string_literal: true

module GraphQL
  module NestedConnections
    # Extend a GraphQL object type with this to get nested_connection, top_n and top_one.
    module DSL
      # { field name => { name of the order => Config } }, where the name is nil for a field without orders:.
      def nested_connection_configs
        @nested_connection_configs ||= {}
      end

      def nested_connection(name, type, association: name, order: {}, orders: nil, model: nil, cursor_scope: :parent,
                            max_parents_per_query: 1000, strategy: :auto, filter: nil, counter_cache: false,
                            max_count: nil, extras: [], connection_extension: field_class.connection_extension, **, &)
        raise ConfigurationError, "#{graphql_name}.#{name}: pass order: or orders:, not both" if orders && order.any?
        raise ConfigurationError, "#{graphql_name}.#{name}: orders: has no order" if orders && orders.empty?

        batch_method = :"__nc_#{name}"
        connection_extension = Class.new(connection_extension) { include Planner::PageArguments }
        field = field(name, type, connection: true, connection_extension: connection_extension, scope: false,
                                  resolve_batch: batch_method, extras: extras | [:lookahead], **, &)
        configs = (orders || { nil => order }).to_h do |order_name, columns|
          [order_name, Config.new(field: field, association: association, order: columns, model: model,
                                  cursor_scope: cursor_scope, max_parents_per_query: max_parents_per_query,
                                  strategy: strategy, order_name: order_name, filter: filter,
                                  counter_cache: counter_cache, max_count: max_count)]
        end
        nested_connection_configs[field.original_name] = configs
        keep_from_broadcasts(field, configs.each_value.first)
        add_order_argument(field, orders.keys) if orders

        choose = lambda do |lookahead, context, page_arguments:, **arguments|
          config = configs.fetch(orders && arguments[:order_by])
          [config, Planner.plan(lookahead, page_arguments, context, config.filter_arguments(arguments))]
        end
        define_batch_method(batch_method) do |objects, context, lookahead:, **arguments|
          config, plan = choose.call(lookahead, context, **arguments)
          BatchSource.load(config, objects, context, plan)
        end
        # Called for every parent. Each place in the query has the same arguments for all of them.
        define_method(field.method_sym) do |lookahead:, **arguments|
          chosen = context.namespace(:nested_connections)
          config, plan = chosen[[field, lookahead.ast_nodes]] ||= choose.call(lookahead, context, **arguments)
          Source.load_later(config, object, context, plan)
        end
        field
      end

      def top_n(name, type, limit:, **, &)
        unless limit.is_a?(Integer) && !limit.negative?
          raise ConfigurationError, "#{graphql_name}.#{name}: limit must be an Integer, 0 or more, got #{limit.inspect}"
        end

        top(name, type, limit, :nodes, **, &)
      end

      # The first child in the order, or nil.
      def top_one(name, type, **, &) = top(name, type, 1, :first_node, **, &)

      private

      def top(name, type, limit, result, association: name, order: {}, model: nil, max_parents_per_query: 1000,
              strategy: :auto, filter: nil, **, &)
        batch_method = :"__nc_#{name}"
        field = field(name, type, resolve_batch: batch_method, scope: false, **, &)
        config = Config.new(field: field, association: association, order: order, model: model, cursor_scope: :parent,
                            max_parents_per_query: max_parents_per_query, strategy: strategy, limit: limit,
                            filter: filter, single: result == :first_node)
        nested_connection_configs[field.original_name] = { nil => config }
        keep_from_broadcasts(field, config)

        define_batch_method(batch_method) do |objects, context, **arguments|
          plan = Planner::Plan.new(first: limit, filter: config.filter_arguments(arguments))
          BatchSource.load(config, objects, context, plan).map(&result)
        end
        define_method(field.method_sym) do |**arguments|
          plan = Planner::Plan.new(first: limit, filter: config.filter_arguments(arguments))
          Source.load_later(config, object, context, plan, &result)
        end
        field
      end

      # With default_broadcastable: true, graphql-ruby would send one viewer's children to every subscriber. Asks late,
      # because the node type may not be loaded yet.
      def keep_from_broadcasts(field, config)
        field.define_singleton_method(:broadcastable?) do
          given = super()
          given.nil? && !config.context_free? ? false : given
        end
      end

      def add_order_argument(field, names)
        enum = Class.new(GraphQL::Schema::Enum)
        enum.graphql_name("#{graphql_name}#{field.name.upcase_first}Order")
        names.each { |name| enum.value(name.to_s.upcase, value: name) }
        field.argument(:order_by, enum, required: false, default_value: names.first, replace_null_with_default: true)
      end

      # The object type resolves the field, also when an interface defines it.
      def define_batch_method(name, &)
        is_a?(Class) ? define_singleton_method(name, &) : resolver_methods { define_method(name, &) }
      end
    end
  end
end
