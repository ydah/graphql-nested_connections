# frozen_string_literal: true

module GraphQL
  module NestedConnections
    # A cursor is ["nc1", parent key, order values..., primary key], encoded with the schema's cursor_encoder. A field
    # with orders: has "nc1:name of the order" in front, because the values mean nothing in another order.
    module CursorCodec
      VERSION = "nc1"
      INFINITY = "infinity" # JSON has no infinite numbers, but PostgreSQL has, also as times

      Cursor = Data.define(:parent_key, :values)

      def self.encode(context, target, parent_key, record)
        values = target.order.map do |column, _direction|
          value = stored_type(target, column).serialize(record[column])
          next { INFINITY => value <=> 0 } if value.is_a?(Float) && value.infinite?

          value.acts_like?(:time) ? time(value) : value # the value of a time column is not a Time
        end
        context.schema.cursor_encoder.encode(JSON.dump([version(target), portable(parent_key), *values]), nonce: true)
      end

      def self.version(target) = [VERSION, target.order_name].compact.join(":")
      private_class_method :version

      # A parent's key the way a decoded cursor holds it.
      def self.portable(key)
        case key
        when Array then key.map { |value| portable(value) }
        when Integer then key
        when String then key.encoding == Encoding::BINARY ? key.unpack1("H*") : key
        when Time, ActiveSupport::TimeWithZone then time(key)
        else key.to_s
        end
      end

      # JSON (and ActiveSupport's Time#as_json) would drop the microseconds.
      def self.time(value) = value.utc.iso8601(6)
      private_class_method :time

      def self.decode(context, cursor, target)
        version, parent_key, *values = JSON.parse(context.schema.cursor_encoder.decode(cursor, nonce: true))
        raise invalid unless version == version(target) && values.size == target.order.size

        # PostgreSQL takes no string with a NUL character.
        raise invalid if values.any? { |value| value.is_a?(String) && value.include?("\0") }

        values = target.order.zip(values).map do |(column, _), value|
          next if value.nil? && target.nullable?(column)
          next Float::INFINITY * value.fetch(INFINITY) if value.is_a?(Hash) && target.infinity?

          type = stored_type(target, column)
          decoded = type.deserialize(value)
          stored = type.serialize(decoded) # raises for a number the column cannot hold
          raise invalid if decoded.nil?
          next decoded if type.equal?(target.klass.type_for_attribute(column))

          Arel::Nodes::Quoted.new(stored) # a condition would normalize the value
        end
        Cursor.new(parent_key: parent_key, values: values)
      rescue StandardError
        # The cursor comes from the client, so any decoding failure is the client's error, not ours.
        raise invalid
      end

      # The type without what `normalizes` adds. Rows from before it was declared hold other values than it makes.
      def self.stored_type(target, column)
        type = target.klass.type_for_attribute(column)
        type.respond_to?(:normalizer) ? type.cast_type : type
      end
      private_class_method :stored_type

      def self.invalid = GraphQL::ExecutionError.new("Invalid cursor")
    end
  end
end
