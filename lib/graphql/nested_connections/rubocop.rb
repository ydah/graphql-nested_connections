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
        def_node_search :reads_object?, "(call (send nil? :object) !:[] ...)"

        # @!method batched?(node)
        def_node_search :batched?, "(send _ /\\Adataload/ ...)"

        def on_send(node)
          name, type = *node.arguments
          return unless node.receiver.nil? && name&.type?(:sym, :str)

          options = options(node)
          type = options[:type] if type.nil? || type.hash_type?
          return if options.keys.intersect?(RESOLVED_ELSEWHERE) || !connection?(type, options[:connection])

          add_offense(node.loc.selector) if per_parent?(node, name, options)
        end

        private

        def options(node)
          last = node.last_argument
          return {} unless last.hash_type?

          last.pairs.select { |pair| pair.key.sym_type? }.to_h { |pair| [pair.key.value, pair.value] }
        end

        def connection?(type, option) = option ? option.true_type? : connection_type?(type)

        def per_parent?(node, name, options)
          return true if options[:method]

          definition = definition(node, (options[:resolver_method] || name).value.to_sym)
          definition.nil? || (reads_object?(definition) && !batched?(definition))
        end

        def definition(node, name)
          body = node.each_ancestor(:class, :module, :block).first&.body or return
          (body.begin_type? ? body.children : [body]).find { |child| child.def_type? && child.method?(name) }
        end
      end
    end
  end
end
