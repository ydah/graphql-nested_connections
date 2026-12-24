# frozen_string_literal: true

module GraphQL
  module NestedConnections
    # The legacy runtime calls fields one parent at a time; this gathers them into the same batch Loader takes.
    # Parents batch together only when the field config and the plan (first, after, totalCount, filter) match.
    class Source < GraphQL::Dataloader::Source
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
