# frozen_string_literal: true

module GraphQL
  module NestedConnections
    # A cursor is ["nc1", parent key, order values..., primary key], encoded with the schema's cursor_encoder.
    module CursorCodec
      VERSION = "nc1"

      Cursor = Data.define(:parent_key, :values)

      def self.encode(context, target, parent_key, record)
        values = target.order.map do |column, _direction|
          value = target.klass.type_for_attribute(column).serialize(record[column])
          value.is_a?(Time) ? time(value) : value
        end
        context.schema.cursor_encoder.encode(JSON.dump([VERSION, portable(parent_key), *values]), nonce: true)
      end

      # A parent's key the way a decoded cursor holds it.
      def self.portable(key)
        case key
        when Array then key.map { |value| portable(value) }
        when Integer, String then key
        when Time, ActiveSupport::TimeWithZone then time(key)
        else key.to_s
        end
      end

      # JSON (and ActiveSupport's Time#as_json) would drop the microseconds.
      def self.time(value) = value.utc.iso8601(6)
      private_class_method :time

      def self.decode(context, cursor, target)
        version, parent_key, *values = JSON.parse(context.schema.cursor_encoder.decode(cursor, nonce: true))
        raise invalid unless version == VERSION && values.size == target.order.size

        values = target.order.zip(values).map do |(column, _), value|
          target.klass.type_for_attribute(column).cast(value)
        end
        raise invalid if values.any?(nil)

        Cursor.new(parent_key: parent_key, values: values)
      rescue StandardError
        # The cursor comes from the client, so any decoding failure is the client's error, not ours.
        raise invalid
      end

      def self.invalid = GraphQL::ExecutionError.new("Invalid cursor")
    end
  end
end
