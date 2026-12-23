# frozen_string_literal: true

module GraphQL
  module NestedConnections
    # Builds the page query: every parent's children ranked with ROW_NUMBER() and cut one row past the page.
    module Query
      RANK = "__nc_rn"
      COUNT = "__nc_count"
      REVERSE = { asc: :desc, desc: :asc }.freeze

      def self.page(base, target, plan, after, before)
        table = target.klass.arel_table
        base = base.where(keyset(table, target.order, after.values)) if after
        base = base.where(keyset(table, reverse(target.order), before.values)) if before
        order = plan.backward? ? reverse(target.order) : target.order
        window = Arel::Nodes::Window.new.partition(target.owner)
                                    .order(*order.map { |column, direction| table[column].public_send(direction) })
        rank = Arel::Nodes::NamedFunction.new("ROW_NUMBER", []).over(window).as(RANK)
        columns = [table[Arel.star], (target.owner if target.through?), rank].compact
        target.klass.unscoped
              .from(base.select(columns), target.klass.table_name)
              .where(table[RANK].lteq(plan.size + 1))
              .order(table[target.owner_name].asc, table[RANK].asc)
      end

      def self.count(base, target)
        base.select(target.owner.as(Target::OWNER), Arel.star.count.as(COUNT)).group(target.owner)
      end

      def self.reverse(order) = order.map { |column, direction| [column, REVERSE.fetch(direction)] }

      # Rows strictly after the cursor in the given order, expanded instead of a row-value comparison because
      # databases differ in whether (a, b) < (x, y) can use an index.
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
