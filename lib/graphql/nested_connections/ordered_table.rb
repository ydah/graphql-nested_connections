# frozen_string_literal: true

module GraphQL
  module NestedConnections
    # A model's table in an order without ties, so that a cursor names one place in it.
    class OrderedTable
      # Active Record reads a JSON null and an empty range as nil, and quotes the others in a way that PostgreSQL does
      # not compare with the column.
      INEXACT = %i[binary json jsonb hstore money int4range int8range numrange daterange tsrange tstzrange].freeze
      private_constant :INEXACT

      attr_reader :klass, :order, :order_name

      # [[column, direction], ...] with the primary key at the end. The block raises the message it gets.
      def self.full_order(klass, order)
        yield "#{klass.name} has no primary key" unless klass.primary_key
        direction = Query.descending?(order.values.last || :asc) ? :desc : :asc
        columns = Array(klass.primary_key).to_h { |column| [column, direction] }
        columns = order.merge(columns) { |_, given, _| given }
        columns.each_key do |column|
          definition = klass.columns_hash[column]
          yield "#{klass.table_name}.#{column} does not exist#{suggest(column, klass.column_names)}" unless definition
          if definition.null && Array(klass.primary_key).include?(column)
            yield "primary key column #{klass.table_name}.#{column} must be NOT NULL"
          end
          if inexact?(klass, definition)
            yield "a cursor cannot hold the exact value of #{klass.table_name}.#{column} (#{definition.sql_type})"
          end
        end
        columns.to_a
      end

      # MySQL sorts ENUM and SET by the position of the value, but compares them with a string by their text.
      # Single precision: the database compares the digits it printed as a double, and they are not equal.
      def self.inexact?(klass, column)
        INEXACT.include?(column.type) || column.try(:array) || column.sql_type.match?(/\A(enum|set)\(/i) ||
          (column.sql_type.match?(/\A(real|float)/i) && !klass.with_connection(&:adapter_name).match?(/sqlite/i))
      end
      private_class_method :inexact?

      def self.suggest(name, names)
        similar = DidYouMean::SpellChecker.new(dictionary: names).correct(name.to_s)
        ". Did you mean #{similar.join(" or ")}?" if similar.any?
      end

      def initialize(klass, order, order_name = nil)
        @klass = klass
        @order = order.map { |column, direction| [column, simplify(column, direction)] }
        @order_name = order_name
      end

      def sqlite? = adapter.match?(/sqlite/i)

      # An infinite number or NaN for a condition, or nil when the column cannot have it. Active Record would quote it
      # as a text on SQLite, where every number is less than a text.
      def float(value, type)
        return if value.nan? && type.type != :float
        return value if postgresql?

        Arel.sql(value.positive? ? "9e999" : "-9e999") if sqlite? && value.infinite?
      end

      def nullable?(column) = klass.columns_hash[column].null

      # Whether NULL comes after every value. By itself PostgreSQL takes it for the largest value, the others for the
      # smallest.
      def nulls_last?(column, direction)
        return false if !nullable?(column) || direction.end_with?("nulls_first")

        direction.end_with?("nulls_last") || (direction == :asc) == postgresql?
      end

      # Whether to read the rows after a cursor in parts. Not on MySQL, whose range scan takes "or NULL", and which
      # sorts all NULLs of a parent in a query of their own. Not without an index either, since the database would then
      # read and sort all rows for every part.
      def split? = (postgresql? || sqlite?) && ordered_index?
      def postgresql? = adapter.match?(/postg/i)

      private

      # Whether an index has the order. It may have other columns before, for the conditions of the query. The primary
      # key only orders rows that are equal in the rest.
      def ordered_index?
        return @ordered_index if defined?(@ordered_index)

        key = Array(klass.primary_key).to_h { |column| [column, :asc] }
        wanted = order.reject { |column, _| key.key?(column) }.presence || order
        @ordered_index = [key.to_a, *child_indexes].any? do |columns|
          columns.each_cons(wanted.size).to_a.intersect?([wanted, Query.reverse(wanted)])
        end
      end

      # From the schema cache, because a KeysetConnection asks in every request. Partial ones may fit its conditions.
      def child_indexes
        index_columns(klass.with_connection { |connection| connection.schema_cache.indexes(klass.table_name) })
      end

      # [[column, direction], ...] of each index.
      def index_columns(indexes)
        indexes.map do |index|
          Array(index.columns).map do |column|
            direction = (index.orders.is_a?(Hash) ? index.orders[column] : index.orders).to_s.downcase.tr(" ", "_")
            [column, (direction.match?(/\A(asc|desc)/) ? direction : "asc_#{direction}".chomp("_")).to_sym]
          end
        end
      end

      # Without the place of NULL where that is the database's own, or the column has none.
      def simplify(column, direction)
        plain = Query.descending?(direction) ? :desc : :asc
        nulls_last?(column, direction) == nulls_last?(column, plain) ? plain : direction
      end

      def adapter = klass.with_connection(&:adapter_name)
    end
  end
end
