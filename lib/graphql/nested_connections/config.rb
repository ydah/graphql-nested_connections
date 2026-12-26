# frozen_string_literal: true

module GraphQL
  module NestedConnections
    # What one generated field loads. Everything that depends on the models is resolved by #target on first use,
    # because Zeitwerk may load the GraphQL types before the models they point at.
    class Config
      CURSOR_SCOPES = %i[parent global].freeze
      DIRECTIONS = Query::REVERSE.keys.freeze
      STRATEGIES = %i[auto window lateral union].freeze

      PAGE_ARGUMENTS = %i[first last after before].freeze
      NO_ARGUMENTS = {}.freeze
      KEYWORDS = %i[key keyreq keyrest].freeze

      attr_reader :field, :association, :order, :model, :cursor_scope, :max_parents_per_query, :limit,
                  :max_count

      def initialize(field:, association:, order:, model:, cursor_scope:, max_parents_per_query:, strategy: :auto,
                     limit: nil, single: false, order_name: nil, filter: nil, counter_cache: false, max_count: nil)
        @field = field
        error!("strategy must be one of #{STRATEGIES}") unless STRATEGIES.include?(strategy)
        error!("cursor_scope must be one of #{CURSOR_SCOPES}") unless CURSOR_SCOPES.include?(cursor_scope)
        error!("order must be a Hash, such as { created_at: :desc }, got #{order.inspect}") unless order.is_a?(Hash)
        error!("filter must be callable, got #{filter.inspect}") unless filter.nil? || filter.respond_to?(:call)
        unless filter.nil? || takes_children_and_context?(filter)
          error!("filter must take the children and the context, as ->(children, context, **arguments) does")
        end
        unless max_parents_per_query.is_a?(Integer) && max_parents_per_query.positive?
          error!("max_parents_per_query must be a positive Integer, got #{max_parents_per_query.inspect}")
        end
        unless max_count.nil? || (max_count.is_a?(Integer) && max_count.positive?)
          error!("max_count must be a positive Integer, got #{max_count.inspect}")
        end
        @association = association
        @order = order.to_h { |column, direction| [column.to_s, normalize_direction(direction)] }
        @model = model
        @cursor_scope = cursor_scope
        @max_parents_per_query = max_parents_per_query
        @strategy = strategy
        @limit = limit
        @single = single
        @order_name = order_name
        @filter = filter
        @counter_cache = counter_cache
        @max_count = max_count
        @targets = {}
      end

      def target(parent_class)
        @targets[parent_class] ||= begin
          base = parent_class.base_class
          inherited = base != parent_class && [base, parent_class].map { |c| c.reflect_on_association(association) }
          # Parents of several STI classes load together, unless a class has an association of its own.
          inherited && inherited.first.equal?(inherited.last) ? target(base) : build_target(parent_class)
        end
      end

      def counter_cache? = @counter_cache

      # graphql-ruby does not hand it on to a connection type that inherits from another.
      def node_type
        type = field.type.unwrap
        return type unless type.respond_to?(:node_type)

        type.ancestors.lazy.filter_map { |ancestor| ancestor.try(:node_type) }.first
      end

      # Whether every operation gets the same children, because neither filter: nor scope_items sees its context.
      def context_free?
        return @context_free if defined?(@context_free)

        @context_free = @filter.nil? && node_type.method(:scope_items).owner == GraphQL::Schema::Member::Scoped
      end

      # :window, :lateral or :union.
      def strategy(target) = @strategy == :auto ? target.best_strategy : @strategy

      # The arguments among those of the field's method, which also gets extras, that filter: takes.
      def filter_arguments(given)
        return NO_ARGUMENTS if filter_argument_names.empty?

        verify_filter!
        given.slice(*filter_argument_names)
      end

      def filter(relation, arguments, context)
        return relation unless @filter

        filtered = if hash_argument?
                     @filter.call(relation, context, arguments)
                   else
                     @filter.call(relation, context, **arguments)
                   end
        return filtered if filtered.is_a?(ActiveRecord::Relation)

        error!("filter: must return an ActiveRecord::Relation, got #{filtered.class}")
      end

      def verify!(schema)
        verify_resolver!
        verify_filter!
        verify_filter_keywords! if @filter
        target = target(model_class)
        Planner.page_size(field, nil, schema) unless limit
        warn_missing_index(target)
      end

      private

      # Every argument that the gem did not add itself.
      def filter_argument_names
        @filter_argument_names ||= begin
          verify_type!
          own = limit ? [] : PAGE_ARGUMENTS
          own += [:order_by] if @order_name
          field.all_argument_definitions.map(&:keyword) - own
        end
      end

      # A method that was there before the field used this gem, and is defined after it, would run a query per parent.
      def verify_resolver!
        file, line = field.owner.instance_method(field.method_sym).source_location
        return if file == DSL.instance_method(:nested_connection).source_location.first

        error!("remove the method #{field.method_sym} at #{file}:#{line}, which replaces the one that loads the field")
      end

      def verify_filter!
        return if @filter || filter_argument_names.empty?

        error!("the arguments #{filter_argument_names} need a filter:")
      end

      def verify_type!
        list = field.type.list?
        if @single
          error!("top_one returns one object, use top_n for a list") if list
          error!("top_one returns one object, use nested_connection for a connection type") if field.connection?
        elsif limit
          error!("top_n returns a list, use nested_connection for a connection type") unless list
        else
          error!("nested_connection returns a connection type, use top_n for a list") if list
          type = field.type.unwrap
          error!("nested_connection returns a connection type, such as #{type}.connection_type") unless pages?(type)
        end
      end

      # Also a type that does not inherit from graphql-ruby's.
      def pages?(type)
        type.respond_to?(:node_type) || type.graphql_name.end_with?("Connection") ||
          (type.kind.fields? && type.fields.keys.intersect?(%w[nodes edges]))
      end

      # A third one gets the arguments as a Hash, see hash_argument?.
      def takes_children_and_context?(filter)
        return true if filter.is_a?(Proc) && !filter.lambda? # takes any number

        kinds = parameters_of(filter).map(&:first).tally
        required = kinds.fetch(:req, 0)
        required <= (kinds.keys.intersect?(KEYWORDS) ? 2 : 3) &&
          (kinds.key?(:rest) || required + kinds.fetch(:opt, 0) >= 2)
      end

      # Of a Proc or a Method itself, whose call takes anything.
      def parameters_of(filter) = (filter.respond_to?(:parameters) ? filter : filter.method(:call)).parameters

      # Without this, a filter that requires an optional argument fails only when a client leaves the argument out.
      def verify_filter_keywords!
        parameters = parameters_of(@filter).group_by(&:first).transform_values { |pairs| pairs.map(&:last) }
        required, optional = parameters.values_at(:keyreq, :key).map(&:to_a)
        unknown = filter_argument_names - required - optional
        if unknown.any? && (parameters.keys.intersect?(%i[key keyreq]) || !parameters.key?(:rest)) &&
           !parameters.key?(:keyrest) && !hash_argument?
          error!("filter: does not take the arguments #{unknown}")
        end
        missing = required - given_argument_names
        error!("filter: needs a default for #{missing}, which a query may leave out") if missing.any?
      end

      # A filter without keywords gets the arguments as a Hash, also when a query leaves them all out.
      def hash_argument?
        return @hash_argument if defined?(@hash_argument)

        kinds = parameters_of(@filter).map(&:first)
        @hash_argument = !kinds.intersect?(KEYWORDS) && kinds.count { |kind| %i[req opt].include?(kind) } > 2
      end

      # A validator of the field can require arguments that are optional in the schema.
      def given_argument_names
        arguments = field.all_argument_definitions
        arguments = arguments.select { |arg| arg.type.non_null? || arg.default_value? } if field.validators.empty?
        arguments.map(&:keyword)
      end

      def normalize_direction(direction)
        normalized = direction.to_s.downcase.tr(" ", "_").to_sym
        return normalized if DIRECTIONS.include?(normalized)

        error!("order direction must be :asc or :desc, or one of these with _nulls_first or _nulls_last, " \
               "got #{direction.inspect}")
      end

      def model_class
        klass = model || field.owner.graphql_name.safe_constantize
        return klass if klass.is_a?(Class) && klass < ActiveRecord::Base

        error!("model must be an ActiveRecord class, got #{model.inspect}") if model
        error!("cannot find the ActiveRecord model of #{field.owner.graphql_name}; pass model:")
      end

      def build_target(parent_class)
        reflection = parent_class.reflect_on_association(association)
        # Active Record loads a has_and_belongs_to_many through a has_many that it defines along with it.
        reflection = parent_class._reflect_on_association(association) if habtm?(reflection)
        unless reflection
          error!("#{parent_class.name} has no association #{association.inspect}" \
                 "#{suggest(association, parent_class.reflections.keys)}")
        end
        verify_reflection!(reflection)
        target = Target.new(parent_class, reflection, full_order(reflection.klass), @order_name)
        if counter_cache? && !target.counter_cache_column
          error!("counter_cache: #{association} has no active counter cache in #{parent_class.name}")
        end
        obstacle = target.obstacle(@strategy)
        error!("strategy: #{@strategy.inspect} #{obstacle}") if obstacle
        target
      end

      def verify_reflection!(reflection)
        error!("#{association} must be has_many, got #{reflection.macro}") unless reflection.macro == :has_many
        begin
          reflection.check_validity!
        rescue ActiveRecord::ActiveRecordError => e
          error!(e.message)
        end
        steps(reflection).each do |step|
          error!("#{step.name} has disable_joins, but it needs a join") if step.options[:disable_joins]
          verify_scope!(step)
        end
      end

      def habtm?(reflection) = reflection&.macro == :has_and_belongs_to_many

      # The association and all those it goes through.
      def steps(reflection)
        return [reflection] unless reflection.through_reflection?

        [reflection, *steps(reflection.through_reflection), *steps(reflection.source_reflection)]
      end

      def verify_scope!(step)
        return unless step.scope&.arity.to_i.positive?

        error!("the scope of #{step.name} depends on the parent record, so it cannot be loaded in one query")
      end

      def full_order(klass)
        error!("#{klass.name} has no primary key") unless klass.primary_key
        direction = Query.descending?(order.values.last || :asc) ? :desc : :asc
        columns = Array(klass.primary_key).to_h { |column| [column, direction] }
        columns = order.merge(columns) { |_, given, _| given }
        columns.each_key do |column|
          definition = klass.columns_hash[column]
          error!("#{klass.table_name}.#{column} does not exist#{suggest(column, klass.column_names)}") unless definition
          if definition.null && Array(klass.primary_key).include?(column)
            error!("primary key column #{klass.table_name}.#{column} must be NOT NULL")
          end
          if inexact?(klass, definition)
            error!("a cursor cannot hold the exact value of #{klass.table_name}.#{column} (#{definition.sql_type})")
          end
        end
        columns.to_a
      end

      # Active Record reads a JSON null and an empty range as nil, and quotes the others in a way that PostgreSQL does
      # not compare with the column.
      INEXACT = %i[binary json jsonb hstore money int4range int8range numrange daterange tsrange tstzrange].freeze
      private_constant :INEXACT

      # MySQL sorts ENUM and SET by the position of the value, but compares them with a string by their text.
      # Single precision: the database compares the digits it printed as a double, and they are not equal.
      def inexact?(klass, column)
        INEXACT.include?(column.type) || column.try(:array) || column.sql_type.match?(/\A(enum|set)\(/i) ||
          (column.sql_type.match?(/\A(real|float)/i) && !klass.with_connection(&:adapter_name).match?(/sqlite/i))
      end

      def warn_missing_index(target)
        model, keys, order = target.wanted_index
        return if model.nil? || target.indexes.any? { |columns| covers?(columns, keys, order) }

        mixed = order.map(&:last).uniq.size > 1
        columns = order.map { |column, by| mixed && by != :asc ? "#{column} #{by.to_s.upcase.tr("_", " ")}" : column }
        warn "graphql-nested_connections: #{field.path} would page faster with an index on " \
             "#{model.table_name} (#{[*keys, *columns].join(", ")})"
      end

      # The keys are compared for equality, so their order does not matter. An index can be read backwards.
      def covers?(columns, keys, order)
        columns.first(keys.size).map(&:first).sort == keys.sort &&
          [order, Query.reverse(order)].include?(columns.drop(keys.size).first(order.size))
      end

      def suggest(name, names)
        similar = DidYouMean::SpellChecker.new(dictionary: names).correct(name.to_s)
        ". Did you mean #{similar.join(" or ")}?" if similar.any?
      end

      def error!(message)
        raise ConfigurationError, "#{field.path}: #{message}"
      end
    end
  end
end
