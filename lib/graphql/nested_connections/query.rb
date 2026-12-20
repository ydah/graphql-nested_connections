# frozen_string_literal: true

module GraphQL
  module NestedConnections
    # Builds the page query: every parent's children ranked with ROW_NUMBER() and cut at first + 1.
    module Query
      RANK = "__nc_rn"

      def self.page(base, target, first, cursor)
        table = target.klass.arel_table
        base = base.where(keyset(table, target.order, cursor.values)) if cursor
        order = target.order.map { |column, direction| table[column].public_send(direction) }
        window = Arel::Nodes::Window.new.partition(table[target.foreign_key]).order(*order)
        rank = Arel::Nodes::NamedFunction.new("ROW_NUMBER", []).over(window).as(RANK)
        target.klass.unscoped
              .from(base.select(table[Arel.star], rank), target.klass.table_name)
              .where(table[RANK].lteq(first + 1))
              .order(table[target.foreign_key].asc, table[RANK].asc)
      end

      # Rows strictly after the cursor, expanded instead of a row-value comparison because databases differ in
      # whether (a, b) < (x, y) can use an index.
      def self.keyset(table, order, values)
        order.each_index.map do |i|
          equal = order.first(i).zip(values).map { |(column, _), value| table[column].eq(value) }
          column, direction = order[i]
          after = direction == :desc ? table[column].lt(values[i]) : table[column].gt(values[i])
          [*equal, after].reduce(:and)
        end.reduce(:or)
      end
    end
  end
end
