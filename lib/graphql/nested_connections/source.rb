# frozen_string_literal: true

module GraphQL
  module NestedConnections
    # The legacy runtime calls fields one parent at a time; this gathers them into the same batch Loader takes.
    # Parents batch together only when the field config and the plan (first, after, totalCount, filter) match.
    # Operations that share a dataloader, such as those of a multiplex, load together when they get the same children.
    class Source < GraphQL::Dataloader::Source
      # Loading at once would block one fiber per parent. The runtime resolves a lazy value after the sources have run.
      def self.load_later(config, parent, context, plan, &)
        request = context.dataloader.with(self, config, plan, context).request(parent)
        lazy = GraphQL::Execution::Lazy.new { request.load.for(context) }
        block_given? ? lazy.then(&) : lazy
      end

      def self.batch_key_for(config, plan, context)
        [config, plan, config.context_free? && shared?(context) ? context.schema : context]
      end

      # A mutation has to see what it changed, and not what another operation loaded before.
      def self.shared?(context) = !context.query.mutation?

      def initialize(config, plan, context)
        super()
        @config = config
        @plan = plan
        @context = context
      end

      def fetch(parents)
        return Loader.call(@config, parents, @context, @plan) if @config.context_free? || !Source.shared?(@context)

        Loader.call(@config, parents, @context, @plan) do |scope, group|
          dataloader.with(ScopedSource, @config, @plan, scope, @context).load(group)
        end
      end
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

    # Loads together what several operations get, each with its own context, when filter: and scope_items left them the
    # same children. A key is an array of parents, as in BatchSource.
    class ScopedSource < GraphQL::Dataloader::Source
      def self.batch_key_for(config, plan, scope, context) = [config, plan, scope.key, context.schema]

      def initialize(config, plan, scope, context)
        super()
        @config = config
        @plan = plan
        @scope = scope
        @context = context
      end

      def fetch(batches)
        connections = Loader.load_target(@config, @scope, batches.flatten(1), @context, @plan)
        batches.map { |parents| connections.shift(parents.size) }
      end
    end
  end
end
