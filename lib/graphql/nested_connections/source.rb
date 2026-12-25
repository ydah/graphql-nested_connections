# frozen_string_literal: true

module GraphQL
  module NestedConnections
    # The legacy runtime calls fields one parent at a time; this gathers them into the same batch Loader takes.
    # Parents batch together only when the field config and the plan (first, after, totalCount, filter) match.
    # Operations that share a dataloader, such as those of a multiplex, load together when the children do not depend on
    # the context.
    class Source < GraphQL::Dataloader::Source
      # Loading at once would block one fiber per parent. The runtime resolves a lazy value after the sources have run.
      def self.load_later(config, parent, context, plan, &)
        request = context.dataloader.with(self, config, plan, context).request(parent)
        lazy = GraphQL::Execution::Lazy.new { request.load.for(context) }
        block_given? ? lazy.then(&) : lazy
      end

      def self.batch_key_for(config, plan, context)
        # A mutation has to see what it changed, and not what another operation loaded before.
        [config, plan, config.context_free? && !context.query.mutation? ? context.schema : context]
      end

      def initialize(config, plan, context)
        super()
        @config = config
        @plan = plan
        @context = context
      end

      def fetch(parents) = Loader.call(@config, parents, @context, @plan)
    end

    # Execution::Next calls a field with all its parents. Through the dataloader, the same field in several places of
    # the query loads at once, and AsyncDataloader runs the queries of different fields at the same time. A key is an
    # array of parents, because a dataloader raises an error that is a result by itself, and one parent's must not fail
    # them all.
    class BatchSource < Source
      def self.load(config, parents, context, plan)
        dataloader = context.dataloader
        return Loader.call(config, parents, context, plan) if dataloader.is_a?(GraphQL::Dataloader::NullDataloader)

        # The runtime notes in an error where it happened, so every place in the query needs its own.
        dataloader.with(self, config, plan, context).load(parents).map do |result|
          result.is_a?(GraphQL::ExecutionError) ? result.dup : result.for(context)
        end
      end

      def fetch(batches)
        connections = super(batches.flatten(1))
        batches.map { |parents| connections.shift(parents.size) }
      end
    end
  end
end
