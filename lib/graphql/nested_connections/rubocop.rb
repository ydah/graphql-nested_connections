# frozen_string_literal: true

require "rubocop"

module RuboCop
  module Cop
    module NestedConnections
      # Flags a connection field that is resolved from `object`, which runs a query for every parent.
      #
      #   # bad
      #   field :comments, Types::CommentType.connection_type
      #
      #   # bad
      #   field :comments, Types::CommentType.connection_type
      #   def comments = object.comments.order(created_at: :desc)
      #
      #   # good
      #   nested_connection :comments, Types::CommentType.connection_type, order: { created_at: :desc }
      #
      # It sees one class body at a time: a resolver method that is inherited or included counts as missing.
      class UnbatchedConnection < Base
        MSG = "This connection runs a query for every parent. Use `nested_connection` or `resolve_batch:`."
        RESTRICT_ON_SEND = %i[field].freeze
        # Options that resolve the field in some other way than by calling a method of `object`.
        RESOLVED_ELSEWHERE = %i[
          resolver mutation subscription resolve_batch resolve_each resolve_static dataload hash_key dig
        ].freeze

        # @!method connection_type?(node)
        def_node_matcher :connection_type?, <<~PATTERN
          {(call _ :connection_type) (const _ /Connection(Type)?\\z/)}
        PATTERN

        # @!method reads_object?(node)
        def_node_search :reads_object?, "(call {(send nil? :object) (ivar :@object)} !:[] ...)"

        # With GraphQL::Dataloader, graphql-batch or batch-loader.
        # @!method batched?(node)
        def_node_search :batched?, <<~PATTERN
          {(send _ /\\Adataload/ ...) (send _ {:load :load_many} _ ...) (send (send _ :for _) :batch ...)}
        PATTERN

        def on_send(node)
          name, type = *node.arguments
          return unless node.receiver.nil? && name&.type?(:sym, :str)

          options = options(node)
          type = options[:type] || block_type(node) if type.nil? || type.hash_type?
          return if options.keys.intersect?(RESOLVED_ELSEWHERE) || !connection?(type, options[:connection])

          add_offense(node.loc.selector) if per_parent?(node, name, options)
        end

        private

        def options(node)
          last = node.last_argument
          return {} unless last.hash_type?

          last.pairs.select { |pair| pair.key.sym_type? }.to_h { |pair| [pair.key.value, pair.value] }
        end

        # The type in `field(:comments) { type Types::CommentType.connection_type }`.
        def block_type(node)
          body = node.block_node&.body or return
          calls = body.begin_type? ? body.children : [body]
          calls.find { |call| call.send_type? && call.method?(:type) && call.arguments.one? }&.first_argument
        end

        def connection?(type, option) = option ? option.true_type? : connection_type?(type)

        def per_parent?(node, name, options)
          return true if options[:method]

          resolver = options[:resolver_method] || name
          return false unless resolver.type?(:sym, :str)

          definition = definition(node, resolver.value.to_sym)
          definition.nil? || (reads_object?(definition) && !batched?(definition))
        end

        # Looks through blocks such as with_options up to the class.
        def definition(node, name)
          scopes = node.each_ancestor(:class, :module, :any_block).to_a
          last = scopes.index { |scope| !scope.any_block_type? } || -1
          scopes[..last].flat_map { |scope| statements(scope.body) }.find { |child| child.method?(name) }
        end

        # The methods defined in a body, including those after private.
        def statements(body)
          return [] unless body

          (body.begin_type? ? body.children : [body]).flat_map { |child| child.send_type? ? child.arguments : child }
                                                     .select(&:def_type?)
        end
      end
    end
  end
end
