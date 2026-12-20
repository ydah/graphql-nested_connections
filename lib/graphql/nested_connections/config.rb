# frozen_string_literal: true

module GraphQL
  module NestedConnections
    # What one generated field loads. Everything that depends on the models is resolved by #target on first use,
    # because Zeitwerk may load the GraphQL types before the models they point at.
    class Config
      CURSOR_SCOPES = %i[parent global].freeze
      DIRECTIONS = %i[asc desc].freeze

      Target = Data.define(:reflection, :order) do
        def klass = reflection.klass
        def foreign_key = reflection.foreign_key.to_s
        def parent_key = reflection.active_record_primary_key.to_s
      end

      attr_reader :field, :association, :order, :model, :cursor_scope, :max_parents_per_query, :limit

      def initialize(field:, association:, order:, model:, cursor_scope:, max_parents_per_query:, limit: nil)
        @field = field
        error!("cursor_scope must be one of #{CURSOR_SCOPES}") unless CURSOR_SCOPES.include?(cursor_scope)
        @association = association
        @order = order.to_h { |column, direction| [column.to_s, normalize_direction(direction)] }
        @model = model
        @cursor_scope = cursor_scope
        @max_parents_per_query = max_parents_per_query
        @limit = limit
        @targets = {}
      end

      def strategy = :window

      def target(parent_class)
        @targets[parent_class] ||= build_target(parent_class)
      end

      def verify!(schema)
        target = target(model_class)
        verify_page_size!(schema) unless limit
        warn_missing_index(target)
      end

      private

      def normalize_direction(direction)
        normalized = direction.to_s.downcase.to_sym
        return normalized if DIRECTIONS.include?(normalized)

        error!("order direction must be :asc or :desc, got #{direction.inspect}")
      end

      def model_class
        klass = model || field.owner.graphql_name.safe_constantize
        return klass if klass.is_a?(Class) && klass < ActiveRecord::Base

        error!("cannot find the ActiveRecord model of #{field.owner.graphql_name}; pass model:")
      end

      def build_target(parent_class)
        reflection = parent_class.reflect_on_association(association)
        error!("#{parent_class.name} has no association #{association.inspect}") unless reflection
        verify_reflection!(reflection)
        Target.new(reflection: reflection, order: full_order(reflection.klass))
      end

      def verify_reflection!(reflection)
        error!("#{association} must be has_many, got #{reflection.macro}") unless reflection.macro == :has_many
        error!("#{association} is has_many :through, which v0.1 does not support") if reflection.through_reflection?
        error!("#{association} is polymorphic (as:), which v0.1 does not support") if reflection.options[:as]
        return unless reflection.scope&.arity.to_i.positive?

        error!("the scope of #{association} depends on the parent record, so it cannot be loaded in one query")
      end

      def full_order(klass)
        primary_key = klass.primary_key
        error!("#{klass.name} must have a single-column primary key") unless primary_key.is_a?(String)
        columns = order.key?(primary_key) ? order : order.merge(primary_key => order.values.last || :asc)
        columns.each_key do |column|
          definition = klass.columns_hash[column]
          error!("#{klass.table_name}.#{column} does not exist") unless definition
          error!("order column #{klass.table_name}.#{column} must be NOT NULL") if definition.null
        end
        columns.to_a
      end

      def verify_page_size!(schema)
        max = field.has_max_page_size? ? field.max_page_size : schema.default_max_page_size
        default = field.has_default_page_size? ? field.default_page_size : schema.default_page_size
        error!("set max_page_size or default_page_size on the field or the schema") if max.nil? && default.nil?
      end

      def warn_missing_index(target)
        columns = [target.foreign_key, *target.order.map(&:first)]
        indexes = target.klass.with_connection { |connection| connection.indexes(target.klass.table_name) }
        return if indexes.any? { |index| Array(index.columns).first(columns.size) == columns }

        warn "graphql-nested_connections: #{field.path} would page faster with an index on " \
             "#{target.klass.table_name} (#{columns.join(", ")})"
      end

      def error!(message)
        raise ConfigurationError, "#{field.path}: #{message}"
      end
    end
  end
end
