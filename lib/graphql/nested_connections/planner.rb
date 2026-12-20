# frozen_string_literal: true

module GraphQL
  module NestedConnections
    # Turns the field's arguments into what to load, following graphql-ruby's own connection rules for page size.
    module Planner
      Plan = Data.define(:first, :after, :total_count)

      def self.plan(lookahead, context)
        arguments = lookahead.arguments
        raise GraphQL::ExecutionError, "last/before are not supported yet" if arguments[:last] || arguments[:before]

        Plan.new(
          first: page_size(lookahead.field, arguments[:first], context.schema),
          after: arguments[:after],
          total_count: lookahead.selects?(:total_count)
        )
      end

      def self.page_size(field, first, schema)
        max = field.has_max_page_size? ? field.max_page_size : schema.default_max_page_size
        default = field.has_default_page_size? ? field.default_page_size : schema.default_page_size
        if max.nil? && default.nil?
          raise ConfigurationError, "#{field.path}: set max_page_size or default_page_size on the field or the schema"
        end

        return [default, max].compact.min if first.nil?

        [first.clamp(0..), max].compact.min
      end
    end
  end
end
