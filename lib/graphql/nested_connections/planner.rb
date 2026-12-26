# frozen_string_literal: true

module GraphQL
  module NestedConnections
    # Turns the field's arguments into what to load, following graphql-ruby's own connection rules for page size.
    module Planner
      PAGE_FIELDS = %i[edges nodes page_info].freeze

      # At least one of first and last is set. With both, last cuts the page that first took. page is false when the
      # query selects nothing of the page. A field of the application that reads it anyway loads it then.
      # filter holds the arguments for filter:.
      Plan = Data.define(:first, :last, :after, :before, :page, :total_count, :filter) do
        def initialize(first: nil, last: nil, after: nil, before: nil, page: true, total_count: false, filter: {})
          super
        end

        # Only last: rank from the end, so the database can stop after the last rows.
        def backward? = first.nil?
        def size = first || last

        # [nodes, whether there is a next page, a previous page] of rows that were read up to one past the page. On the
        # other side of a cursor there is always at least the row the cursor points at.
        def cut(rows, after, before)
          nodes = rows.first(size)
          more = rows.size > nodes.size
          return [nodes.reverse, !before.nil?, !after.nil? || more] if backward?

          page = last ? nodes.last(last) : nodes
          [page, !before.nil? || more, !after.nil? || page.size < nodes.size]
        end
      end

      # Keeps the arguments that a connection extension takes away from the field's method. lookahead.arguments has them
      # too, but coerces all arguments again, for which it runs the dataloader within the dataloader.
      module PageArguments
        def resolve(arguments:, **)
          page = arguments.slice(*Config::PAGE_ARGUMENTS)
          super { |objects, others, memo| yield(objects, others.merge(page_arguments: page), memo) }
        end
      end

      def self.plan(lookahead, arguments, context, filter = {})
        first, last = arguments.values_at(:first, :last)
        size = ->(value) { page_size(lookahead.field, value, context.schema) }

        Plan.new(
          first: (size.call(first) if first || last.nil?),
          last: (size.call(last) if last),
          after: arguments[:after].presence,
          before: arguments[:before].presence,
          page: lookahead.selections.any? { |selection| PAGE_FIELDS.include?(selection.name) },
          total_count: lookahead.selects?(:total_count),
          filter: filter
        )
      end

      def self.page_size(field, requested, schema)
        max = field.has_max_page_size? ? field.max_page_size : schema.default_max_page_size
        default = field.has_default_page_size? ? field.default_page_size : schema.default_page_size
        if max.nil? && default.nil?
          raise ConfigurationError, "#{field.path}: set max_page_size or default_page_size on the field or the schema"
        end

        return [default, max].compact.min if requested.nil?

        [requested.clamp(0..), max].compact.min
      end
    end
  end
end
