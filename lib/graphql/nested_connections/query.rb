# frozen_string_literal: true

module GraphQL
  module NestedConnections
    # Builds the page query, which returns every parent's children in page order, up to limit rows.
    module Query
      RANK = "__nc_rn"
      COUNT = "__nc_count"
      PAGE = "__nc_page"
      # NULLs come where the database puts them, unless the direction says where.
      REVERSE = { asc: :desc, asc_nulls_first: :desc_nulls_last, asc_nulls_last: :desc_nulls_first }
                .then { |pairs| pairs.merge(pairs.invert) }.freeze

      def self.page(strategy, base, target, plan, after, before, keys, limit)
        split = strategy != :window && target.split?
        parts = between_cursors(base, target, after, before, split)
        order = plan.backward? ? reverse(target.order) : target.order
        public_send(strategy, parts, target, order, limit, keys)
      end

      # The relations that together have the rows between the cursors, in the order of the pages. More than one only
      # with split.
      def self.between_cursors(relation, target, after, before, split)
        parts = after ? beyond_cursor(relation, target, target.order, after.values, split) : [relation]
        return parts unless before

        order = reverse(target.order)
        parts.flat_map { |part| beyond_cursor(part, target, order, before.values, split).reverse }
      end

      # With split, relations that each read an index on the order from their first row on, the nearest to the cursor
      # first. The condition of #keyset would start at the first row that has the cursor's value in the first column,
      # and at the first of all rows for "at least this value, or NULL".
      def self.beyond_cursor(relation, target, order, values, split)
        return [relation.where(keyset(target, order, values))] unless split

        (column, direction), *others = order
        attribute = target.klass.arel_table[column]
        nulls_last = target.nulls_last?(column, direction)
        nulls = relation.where(attribute.eq(nil)) if nulls_last && !values.first.nil?
        if (rows = row_comparison(target, order, values))
          return [relation.where(rows), nulls].compact
        end

        ties = relation.where(attribute.eq(values.first))
        parts = others.any? ? beyond_cursor(ties, target, others, values.drop(1), split) : []
        parts << relation.where(beyond_value(attribute, direction, values.first)) unless nulls_last && values.first.nil?
        [*parts, nulls].compact
      end

      # (a, b) > (x, y), which PostgreSQL finds in an index, or nil when it does not say the same as the order. SQLite
      # finds only a in the index.
      def self.row_comparison(target, order, values)
        return if !target.postgresql? || order.one? || values.any?(&:nil?)
        return if order.drop(1).any? { |column, _| target.nullable?(column) }
        return if order.map { |_, direction| descending?(direction) }.uniq.many?

        columns = order.map { |column, _| target.klass.arel_table[column] }
        values = columns.zip(values).map { |column, value| column.eq(value).right }
        beyond_value(Arel::Nodes::Grouping.new(columns), order.first.last, Arel::Nodes::Grouping.new(values))
      end

      def self.beyond_value(attribute, direction, value)
        return attribute.not_eq(nil) if value.nil?

        descending?(direction) ? attribute.lt(value) : attribute.gt(value)
      end

      # The rows of a query that the FROM clause calls by this name. Rails 8.2 deprecates Arel::Table.new(name).
      def self.derived(name) = Arel::Nodes::TableAlias.new(nil, name)

      # Ranks every child of the parents, then cuts.
      def self.window(parts, target, order, limit, keys)
        table = target.klass.arel_table
        window = Arel::Nodes::Window.new.partition(target.owners).order(*order_nodes(table, order))
        rank = Arel::Nodes::NamedFunction.new("ROW_NUMBER", []).over(window).as(RANK)
        columns = [table[Arel.star], *(target.owners if target.through?), rank]
        page = derived(PAGE)
        pages(target, target.for_parents(parts.sole, keys).select(columns), PAGE)
          .where(page[RANK].lteq(limit)).order(page[RANK].asc)
      end

      # Runs one LIMIT per parent, so an index on the parent's key and the order stops after the page.
      def self.lateral(parts, target, order, limit, keys)
        parents = derived("__nc_parents")
        same_key = target.owners.zip(target.owner_aliases).map { |owner, name| owner.eq(parents[name]) }.reduce(:and)
        children = limited(parts.map { |part| part.where(same_key) }, target, order, limit)
        limited_pages("(#{target.parents(keys).to_sql}) __nc_parents CROSS JOIN LATERAL (#{children}) #{PAGE}",
                      target, order)
      end

      # The same LIMIT per parent for SQLite, which has no LATERAL, and for MySQL, which sorts all of a parent's
      # children inside LATERAL and uses the index order only when the parent's key is a constant.
      def self.union(parts, target, order, limit, keys)
        # Active Record takes longer to write the SQL of a page than the database to run it, so it does that once.
        marks = target.key_marks
        owners = target.through? ? marks.zip(target.owner_aliases).map { |mark, name| mark.as(name) } : []
        page = limited(parts.map { |part| target.for_parent(part, marks) }, target, order, limit, owners)
        limited_pages("(#{per_parent(term(page, target), marks, target, keys)}) #{PAGE}", target, order)
      end

      def self.limited(parts, target, order, limit, owners = [])
        table = target.klass.arel_table
        pages = parts.map do |part|
          part.select(table[Arel.star], *owners)
              .order(*order_nodes(table, order)).limit(limit).to_sql
        end
        return pages.first if pages.one?

        pages = pages.map { |page| term(page, target) }
        limited_pages("(#{pages.join(" UNION ALL ")}) #{PAGE}", target, order).limit(limit).to_sql
      end

      # A SELECT with a LIMIT, to put in a UNION ALL. SQLite takes no parentheses around it.
      def self.term(sql, target) = target.sqlite? ? "SELECT * FROM (#{sql})" : "(#{sql})"

      def self.limited_pages(from, target, order)
        pages(target, from).order(*order_nodes(derived(PAGE), order))
      end

      # The pages one after another. The inner query has the condition on the type of an STI class already, and this one
      # has no table of that name.
      def self.pages(target, *from)
        page = derived(PAGE)
        target.klass.unscoped.unscope(where: target.klass.inheritance_column).from(*from).select(page[Arel.star])
              .order(*target.owners.map { |owner| page[owner.name].asc })
      end

      def self.order_nodes(table, order)
        order.map do |column, direction|
          direction, nulls = direction.to_s.split("_", 2)
          node = table[column].public_send(direction)
          nulls ? node.public_send(nulls) : node
        end
      end

      def self.descending?(direction) = direction.start_with?("desc")

      def self.count(base, target)
        owners = target.owners.zip(target.owner_aliases).map { |owner, name| owner.as(name) }
        base.select(*owners, Arel.star.count.as(COUNT)).group(*target.owners)
      end

      # Counts at most max children of each parent, one LIMIT per parent as in the page queries. Ranking every child
      # would take longer than counting them all, so :window does that.
      def self.capped_count(strategy, base, target, keys, max)
        return count(target.for_parents(base, keys), target).arel if strategy == :window

        base = base.unscope(:includes, :preload).select(Arel.sql("1")).limit(max)
        Arel.sql(strategy == :lateral ? lateral_count(base, target, keys) : union_count(base, target, keys))
      end

      def self.lateral_count(base, target, keys)
        parents = derived("__nc_parents")
        same_key = target.owners.zip(target.owner_aliases).map { |owner, name| owner.eq(parents[name]) }.reduce(:and)
        "SELECT __nc_parents.*, #{COUNT} FROM (#{target.parents(keys).to_sql}) __nc_parents CROSS JOIN LATERAL " \
          "(SELECT COUNT(*) AS #{COUNT} FROM (#{base.where(same_key).to_sql}) #{PAGE}) __nc_counts"
      end

      def self.union_count(base, target, keys)
        marks = target.key_marks
        owners = marks.zip(target.owner_aliases).map { |mark, name| "#{mark} AS #{name}" }.join(", ")
        per_parent("SELECT #{owners}, COUNT(*) AS #{COUNT} FROM (#{target.for_parent(base, marks).to_sql}) #{PAGE}",
                   marks, target, keys)
      end

      # The SQL once for each parent, with its key in place of the marks.
      def self.per_parent(sql, marks, target, keys)
        mark = Regexp.union(marks)
        target.quote_keys(keys).map { |values| sql.gsub(mark, marks.zip(values).to_h) }.join(" UNION ALL ")
      end

      def self.reverse(order) = order.map { |column, direction| [column, REVERSE.fetch(direction)] }

      # Rows strictly after the cursor in the given order, expanded instead of a row-value comparison because
      # databases differ in whether (a, b) < (x, y) can use an index. The first column's own bound is implied by the
      # rest, but lets an index start at the cursor instead of reading every row before it.
      def self.keyset(target, order, values)
        table = target.klass.arel_table
        after = order.each_index.filter_map do |i|
          equal = order.first(i).zip(values).map { |(column, _), value| table[column].eq(value) }
          beyond = beyond(target, *order[i], values[i])
          [*equal, beyond].reduce(:and) if beyond
        end.reduce(:or)
        column, direction = order.first
        first = beyond(target, column, direction, values.first, or_equal: true)
        first ? first.and(after) : after
      end

      # The condition for a value of the column to come after the given one, or nil when it says nothing: no value does,
      # or with or_equal: every value does.
      def self.beyond(target, column, direction, value, or_equal: false)
        attribute = target.klass.arel_table[column]
        nulls_last = target.nulls_last?(column, direction)
        if value.nil?
          return (attribute.eq(nil) if nulls_last) if or_equal

          return nulls_last ? nil : attribute.not_eq(nil)
        end

        operator = descending?(direction) ? :lt : :gt
        condition = attribute.public_send(or_equal ? :"#{operator}eq" : operator, value)
        nulls_last ? condition.or(attribute.eq(nil)) : condition
      end
    end
  end
end
