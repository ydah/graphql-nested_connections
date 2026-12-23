# frozen_string_literal: true

module GraphQL
  module NestedConnections
    # One parent's page of a batch. It ignores the first/after values graphql-ruby fills in.
    class PreloadedConnection < GraphQL::Pagination::Connection
      def initialize(batch, parent_key)
        super(nil, context: batch.context)
        @batch = batch
        @parent_key = parent_key
      end

      def nodes = page[0]
      def has_next_page = page[1]
      def has_previous_page = page[2]
      def cursor_for(item) = CursorCodec.encode(context, @batch.target, @parent_key, item)
      def total_count = @batch.counts.fetch(@parent_key, 0)

      private

      def page = @page ||= @batch.page(@parent_key)
    end
  end
end
