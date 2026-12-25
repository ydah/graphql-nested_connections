# frozen_string_literal: true

module GraphQL
  module NestedConnections
    # Loads one field for a batch of parents and returns one PreloadedConnection (or ExecutionError) per parent,
    # in the parents' order.
    module Loader
      def self.call(config, parents, context, plan)
        unless parents.all?(ActiveRecord::Base)
          raise ConfigurationError, "#{config.field.path}: parents must be ActiveRecord records"
        end

        # One GraphQL type may stand for several models, each with an association of its own.
        connections = Array.new(parents.size)
        parents.each_index.group_by { |i| config.target(parents[i].class) }.each do |target, indexes|
          loaded = load_target(config, target, parents.values_at(*indexes), context, plan)
          indexes.zip(loaded) { |i, connection| connections[i] = connection }
        end
        connections
      end

      def self.load_target(config, target, parents, context, plan)
        cursors = [plan.after, plan.before].map { |cursor| cursor && CursorCodec.decode(context, cursor, target) }
        owners = config.cursor_scope == :parent ? cursors.compact.map(&:parent_key) : []
        keys = parents.map { |parent| target.parent_key(parent) }
        loadable = keys.zip(parents).to_h.reject { |key, _| key.nil? || foreign_cursor?(owners, key) }
        batch = Batch.new(config, target, plan, cursors, loadable, context)
        load(batch, plan, field: config.field.path, parents: parents.size, strategy: batch.strategy)

        keys.map do |key|
          next GraphQL::ExecutionError.new("Cursor belongs to another parent") if foreign_cursor?(owners, key)

          PreloadedConnection.new(batch, key, context)
        end
      end

      def self.foreign_cursor?(owners, key) = owners.any? { |owner| owner != CursorCodec.portable(key) }

      def self.load(batch, plan, **payload)
        ActiveSupport::Notifications.instrument(EVENT, payload) do
          payload[:rows] = plan.page ? batch.rows.sum { |_, rows| rows.size } : 0
          batch.counts if plan.total_count
          payload[:count_query] = batch.count_query?
        end
      end
    end
  end
end
