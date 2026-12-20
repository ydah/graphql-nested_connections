# frozen_string_literal: true

module GraphQL
  module NestedConnections
    # One parent's page, already loaded by the batch. It ignores the first/after values graphql-ruby fills in.
    class PreloadedConnection < GraphQL::Pagination::Connection
      def initialize(nodes:, has_next_page:, has_previous_page:, counts:, parent_key:, target:, context:)
        super(nodes, context: context)
        @preloaded_nodes = nodes
        @preloaded_has_next_page = has_next_page
        @preloaded_has_previous_page = has_previous_page
        @counts = counts
        @parent_key = parent_key
        @target = target
      end

      def nodes = @preloaded_nodes
      def has_next_page = @preloaded_has_next_page
      def has_previous_page = @preloaded_has_previous_page
      def cursor_for(item) = CursorCodec.encode(context, @target, @parent_key, item)
      def total_count = @counts.call.fetch(@parent_key, 0)
    end
  end
end
