# frozen_string_literal: true

module GraphQL
  module NestedConnections
    # Builds the page query, which returns every parent's children in page order, one row past the page.
    module Query
      RANK = "__nc_rn"
      COUNT = "__nc_count"
      PAGE = "__nc_page"
      REVERSE = { asc: :desc, desc: :asc }.freeze

      def self.page(strategy, base, target, plan, after, before, keys)
        table = target.klass.arel_table
        base = base.where(keyset(table, target.order, after.values)) if after
        base = base.where(keyset(table, reverse(target.order), before.values)) if before
        order = plan.backward? ? reverse(target.order) : target.order
        public_send(strategy, base, target, order, plan.size + 1, keys)
      end

      # Ranks every child of the parents, then cuts.
      def self.window(base, target, order, limit, keys)
        table = target.klass.arel_table
        window = Arel::Nodes::Window.new.partition(target.owners).order(*order_nodes(table, order))
        rank = Arel::Nodes::NamedFunction.new("ROW_NUMBER", []).over(window).as(RANK)
        columns = [table[Arel.star], *(target.owners if target.through?), rank]
        page = Arel::Table.new(PAGE)
        pages(target, target.for_parents(base, keys).select(columns), PAGE)
          .where(page[RANK].lteq(limit)).order(page[RANK].asc)
      end

      # Runs one LIMIT per parent, so an index on the parent's key and the order stops after the page.
      def self.lateral(base, target, order, limit, keys)
        parents = Arel::Table.new("__nc_parents")
        same_key = target.owners.zip(target.owner_aliases).map { |owner, name| owner.eq(parents[name]) }.reduce(:and)
        children = limited(base.where(same_key), target, order, limit)
        limited_pages("(#{target.parents(keys).to_sql}) __nc_parents CROSS JOIN LATERAL (#{children}) #{PAGE}",
                      target, order)
      end

      # The same LIMIT per parent for MySQL, which sorts all of a parent's children inside LATERAL and uses the index
      # order only when the parent's key is a constant.
      def self.union(base, target, order, limit, keys)
        pages = keys.map { |key| "(#{limited(target.for_parents(base, [key]), target, order, limit)})" }
        limited_pages("(#{pages.join(" UNION ALL ")}) #{PAGE}", target, order)
      end

      def self.limited(relation, target, order, limit)
        table = target.klass.arel_table
        relation.select([table[Arel.star], *(target.owners if target.through?)])
                .order(*order_nodes(table, order)).limit(limit).to_sql
      end

      def self.limited_pages(from, target, order)
        pages(target, from).order(*order_nodes(Arel::Table.new(PAGE), order))
      end

      # The pages one after another. The inner query has the condition on the type of an STI class already, and this one
      # has no table of that name.
      def self.pages(target, *from)
        page = Arel::Table.new(PAGE)
        target.klass.unscoped.unscope(where: target.klass.inheritance_column).from(*from).select(page[Arel.star])
              .order(*target.owners.map { |owner| page[owner.name].asc })
      end

      def self.order_nodes(table, order) = order.map { |column, direction| table[column].public_send(direction) }

      def self.count(base, target)
        owners = target.owners.zip(target.owner_aliases).map { |owner, name| owner.as(name) }
        base.select(*owners, Arel.star.count.as(COUNT)).group(*target.owners)
      end

      def self.reverse(order) = order.map { |column, direction| [column, REVERSE.fetch(direction)] }

      # Rows strictly after the cursor in the given order, expanded instead of a row-value comparison because
      # databases differ in whether (a, b) < (x, y) can use an index. The first column's own bound is implied by the
      # rest, but lets an index start at the cursor instead of reading every row before it.
      def self.keyset(table, order, values)
        after = order.each_index.map do |i|
          equal = order.first(i).zip(values).map { |(column, _), value| table[column].eq(value) }
          column, direction = order[i]
          [*equal, table[column].public_send(direction == :desc ? :lt : :gt, values[i])].reduce(:and)
        end.reduce(:or)
        column, direction = order.first
        table[column].public_send(direction == :desc ? :lteq : :gteq, values.first).and(after)
      end
    end
  end
end
