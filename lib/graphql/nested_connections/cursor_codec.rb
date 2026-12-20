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
          # JSON (and ActiveSupport's Time#as_json) would drop the microseconds.
          value.is_a?(Time) ? value.utc.iso8601(6) : value
        end
        context.schema.cursor_encoder.encode(JSON.dump([VERSION, parent_key, *values]), nonce: true)
      end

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
