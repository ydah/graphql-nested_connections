# frozen_string_literal: true

module GraphQL
  module NestedConnections
    # The legacy runtime calls fields one parent at a time; this gathers them into the same batch Loader takes.
    # Parents batch together only when the field config and the plan (first, after, totalCount, filter) match.
    class Source < GraphQL::Dataloader::Source
      # graphql-ruby builds an input object for every parent, and two of them are never equal.
      def self.batch_key_for(config, plan, context) = [config, plan.with(filter: comparable(plan.filter)), context]

      def self.comparable(value)
        case value
        when GraphQL::Schema::InputObject then comparable(value.to_h)
        when Hash then value.transform_values { |v| comparable(v) }
        when Array then value.map { |v| comparable(v) }
        else value
        end
      end
      private_class_method :comparable

      def initialize(config, plan, context)
        super()
        @config = config
        @plan = plan
        @context = context
      end

      def fetch(parents) = Loader.call(@config, parents, @context, @plan)
    end
  end
end
