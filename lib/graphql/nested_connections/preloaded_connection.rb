# frozen_string_literal: true

module GraphQL
  module NestedConnections
    # One parent's page of a batch. It ignores the first/after values graphql-ruby fills in.
    class PreloadedConnection < GraphQL::Pagination::Connection
      # Stands in for the relation of graphql-ruby's connections, whose size a total_count method usually returns.
      Items = Data.define(:connection) do
        def size = connection.total_count

        def count(column = :all)
          raise ArgumentError, "count takes a column and no block, which would need every child" if block_given?

          column == :all ? size : connection.aggregate(:count, column)
        end

        def empty? = connection.none?
        def exists? = !empty?

        %i[sum average minimum maximum].each do |operation|
          define_method(operation) { |column| connection.aggregate(operation, column) }
        end
      end

      def initialize(batch, parent_key, context)
        super(nil, context: context)
        @batch = batch
        @parent_key = parent_key
      end

      # Another operation gets a connection of its own, because graphql-ruby and the application's types find the
      # context, the arguments and the parent in it.
      def for(context) = context.equal?(self.context) ? self : PreloadedConnection.new(@batch, @parent_key, context)

      def items = Items.new(connection: self)
      def nodes = page[0]
      def first_node = nodes.first
      def has_next_page = page[1]
      def has_previous_page = page[2]
      def cursor_for(item) = CursorCodec.encode(context, @batch.target, @parent_key, item)
      def total_count = @batch.counts.fetch(@parent_key, 0)

      def none? = @batch.empty?(@parent_key)

      # As Active Record's, over all children and not only the page.
      def aggregate(operation, column)
        @batch.aggregates(operation, column).fetch(@parent_key) { @batch.target.empty_aggregate(operation, column) }
      end

      private

      def page = @page ||= @batch.page(@parent_key)
    end
  end
end
