# frozen_string_literal: true

module GraphQL
  module NestedConnections
    # Pages a relation by the values of its order instead of by OFFSET, so that rows which come or go meanwhile neither
    # repeat nor hide others, and an index can start at the cursor. For lists that have no parent:
    #
    #   connections.add(ActiveRecord::Relation, GraphQL::NestedConnections::KeysetConnection)
    class KeysetConnection < GraphQL::Pagination::Connection
      TEXT = /\A\s*(?:["`]?(?<table>\w+)["`]?\.)?["`]?(?<column>\w+)["`]?
              (?:\s+(?<direction>asc|desc))?(?:\s+nulls\s+(?<nulls>first|last))?\s*\z/ix
      # Types whose values are equal in Ruby when they are in the database, and whose keys Ruby sorts as it does.
      # Collations make texts differ.
      EXACT = %i[integer decimal boolean date datetime timestamptz uuid].freeze
      private_constant :TEXT, :EXACT

      def nodes = page[0]
      def has_next_page = page[1]
      def has_previous_page = page[2]
      def cursor_for(item) = CursorCodec.encode(context, table, nil, item)

      # A first page with all rows already tells their number.
      def total_count
        return nodes.size if @page && !after && !before && !has_next_page && !has_previous_page

        count = items.size
        count.is_a?(Hash) ? count.size : count # of a relation with group
      end

      private

      def page
        @page ||= begin
          plan = Planner::Plan.new(first: first, last: last)
          error!("set max_page_size or default_page_size on the field or the schema") unless plan.size
          cursors = [after, before].map { |cursor| CursorCodec.decode(context, cursor, table) if cursor }
          plan.cut(rows(plan, *cursors), *cursors)
        end
      end

      # One row past the page, to tell whether there are more.
      def rows(plan, after, before)
        error!("cannot page a relation with a limit or offset") if items.limit_value || items.offset_value

        return plan.backward? ? loaded_rows.reverse : loaded_rows if !after && !before && loaded?

        order = plan.backward? ? Query.reverse(table.order) : table.order
        ordered = items.reorder(*Query.order_nodes(table.klass.arel_table, order))
        parts = Query.between_cursors(ordered, table, after, before, table.split_nulls?)
        # Those of a cursor before NULLs are in the order that has NULLs last.
        parts = parts.reverse if plan.backward? == table.nulls_last?(*table.order.first)
        parts.reduce([]) do |rows, part|
          missing = plan.size + 1 - rows.size
          missing.zero? ? rows : rows + part.limit(missing).to_a
        end
      end

      # The rows of a preloaded association, which are in the given order. Puts those that are equal in it in the order
      # of the primary key, as the query for the next page does.
      def loaded_rows
        given, added = table.order.map(&:first).partition { |column| given_order.key?(column) }
        ties = items.records.slice_when { |a, b| given.any? { |column| a[column] != b[column] } }
        ties.flat_map do |rows|
          sorted = rows.sort_by { |row| added.map { |column| row[column] } }
          Query.descending?(table.order.last.last) ? sorted.reverse : sorted
        end
      end

      def loaded?
        items.loaded? && items.records.all?(&:persisted?) &&
          table.order.all? { |column, _| EXACT.include?(items.klass.columns_hash[column].type) }
      end

      # The name keeps a cursor from being used in another order.
      def table
        @table ||= begin
          order = OrderedTable.full_order(items.klass, given_order) { |message| error!(message) }
          OrderedTable.new(items.klass, order, Zlib.crc32(order.join(" ")).to_s(36))
        end
      end

      def given_order
        values = items.order_values.flat_map { |value| value.is_a?(String) ? value.split(",") : [value] }
        values.each_with_object({}) do |value, order|
          column, direction = value.is_a?(String) ? parse_text(value) : parse_node(value)
          error!("can only order by columns of #{items.klass.table_name}, got #{sql(value)}") unless column
          order[column] ||= direction
        end
      end

      def parse_text(text)
        match = TEXT.match(text)
        return unless match && [nil, items.klass.table_name].include?(match[:table])

        nulls = "nulls_#{match[:nulls]}" if match[:nulls]
        [match[:column], [match[:direction] || "asc", nulls].compact.join("_").downcase.to_sym]
      end

      def parse_node(node)
        nulls = { Arel::Nodes::NullsFirst => "_nulls_first", Arel::Nodes::NullsLast => "_nulls_last" }[node.class]
        node = node.expr if nulls
        direction = node.is_a?(Arel::Nodes::Ordering) ? node.direction : :asc
        node = node.expr if node.is_a?(Arel::Nodes::Ordering)
        return unless node.is_a?(Arel::Attributes::Attribute) && node.relation.name == items.klass.table_name

        [node.name.to_s, :"#{direction}#{nulls}"]
      end

      def sql(value) = value.is_a?(String) ? value.strip.inspect : items.klass.unscoped.order(value).to_sql

      def error!(message)
        raise ConfigurationError, [field&.path, message].compact.join(": ")
      end
    end
  end
end
