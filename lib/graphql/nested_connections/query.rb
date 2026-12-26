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
        split = strategy != :window && target.split_nulls?
        parts = between_cursors(base, target, after, before, split)
        order = plan.backward? ? reverse(target.order) : target.order
        public_send(strategy, parts, target, order, limit, keys)
      end

      def self.between_cursors(relation, target, after, before, split)
        [[after, target.order], [before, reverse(target.order)]].reduce([relation]) do |parts, (cursor, order)|
          next parts unless cursor

          parts.flat_map { |part| beyond_cursor(part, target, order, cursor.values, split) }
        end
      end

      # The relations that together have the rows after the cursor. Two when NULLs follow the values and split is true:
      # PostgreSQL has no index condition for "at least this value, or NULL", and would read all rows before the cursor.
      def self.beyond_cursor(relation, target, order, values, split)
        rows = relation.where(keyset(target, order, values))
        column, direction = order.first
        return [rows] if !split || values.first.nil? || !target.nulls_last?(column, direction)

        attribute = target.klass.arel_table[column]
        bound = descending?(direction) ? attribute.lteq(values.first) : attribute.gteq(values.first)
        [rows.where(bound), relation.where(attribute.eq(nil))]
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
        page = target.sqlite? ? "SELECT * FROM (#{page})" : "(#{page})" # SQLite takes no parentheses around a SELECT
        limited_pages("(#{per_parent(page, marks, target, keys)}) #{PAGE}", target, order)
      end

      def self.limited(parts, target, order, limit, owners = [])
        table = target.klass.arel_table
        pages = parts.map do |part|
          part.select(table[Arel.star], *owners)
              .order(*order_nodes(table, order)).limit(limit).to_sql
        end
        return pages.first if pages.one?

        limited_pages("((#{pages.join(") UNION ALL (")})) #{PAGE}", target, order).limit(limit).to_sql
      end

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
