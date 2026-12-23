# frozen_string_literal: true

module GraphQL
  module NestedConnections
    # How one parent model reaches the children of one field. `holder` is the reflection whose table holds the parent's
    # key: the association itself, or the association it goes through.
    class Target
      OWNER = "__nc_owner"
      LINK = "__nc_link"
      PAIRS = "__nc_pairs"

      attr_reader :klass, :order, :parent_key

      def initialize(parent_class, reflection, order)
        @parent_class = parent_class
        @reflection = reflection
        @through = reflection.through_reflection
        @source = reflection.source_reflection if @through
        @holder = @through || reflection
        @klass = reflection.klass
        @order = order
        @parent_key = @holder.join_foreign_key.to_s
        @owner_key = @holder.join_primary_key.to_s
      end

      def through? = !@through.nil?

      # The column of the page and count queries that tells which parent a row belongs to.
      def owner = through? ? Arel::Table.new(PAIRS)[OWNER] : klass.arel_table[@owner_key]
      def owner_name = owner.name.to_s
      def owner_type = @holder.klass.type_for_attribute(@owner_key)

      # The children with the association's conditions, before they are limited to some parents.
      def relation
        relation = apply_scope(@reflection, @through ? apply_scope(@source, klass.all) : klass.all)
        as = @source || @reflection
        return relation unless as.type

        relation.where(as.type => (@through ? @through.klass : @parent_class).polymorphic_name)
      end

      def for_parents(relation, keys)
        return relation.where(@owner_key => keys) unless through?

        pairs = pairs(keys).arel.as(PAIRS)
        on = klass.arel_table[@source.join_primary_key(klass)].eq(pairs[LINK])
        relation.joins(klass.arel_table.join(pairs).on(on).join_sources)
      end

      # What parent.comments would do, so that comment.post does not query for the parent again.
      def link(parent, child)
        parent.association(@reflection.name).set_inverse_instance(child) unless through?
      end

      # The parents' keys as a query, for LATERAL to join the children to.
      def parents(keys)
        @parent_class.unscoped.where(@parent_key => keys)
                     .select(@parent_class.arel_table[@parent_key].as(OWNER)).distinct
      end

      # A LIMIT per parent where it can stop early, that is, where an index leads to a parent's children. Without one it
      # would scan the whole child table once per parent. Through a join it has to read all of a parent's children
      # anyway.
      def best_strategy
        @best_strategy ||= begin
          indexed = !through? && indexes.any? { |columns| holder_keys.include?(columns.first) }
          (%i[lateral union].find { |strategy| obstacle(strategy).nil? } if indexed) || :window
        end
      end

      # Why the strategy cannot work here, or nil.
      def obstacle(strategy)
        adapter = klass.with_connection(&:adapter_name)
        case strategy
        when :union then "needs PostgreSQL or MySQL" unless adapter.match?(/postg|mysql|trilogy/i)
        when :lateral
          if !adapter.match?(/postg/i) then "needs PostgreSQL"
          elsif through? then "cannot go through another association"
          elsif @parent_class.connection_specification_name != klass.connection_specification_name
            "needs the parents and the children in one database"
          end
        end
      end

      def indexes
        model = @holder.klass
        model.with_connection { |connection| connection.indexes(model.table_name) }.map { |i| Array(i.columns) }
      end

      # [model, columns] of the index the queries want.
      def wanted_index
        return if @owner_key == @holder.klass.primary_key

        [@holder.klass, holder_keys, through? ? [] : order.map(&:first)]
      end

      private

      def holder_keys = [@holder.type, @owner_key].compact

      # DISTINCT, because two rows of the through table may link the same parent and child, and a page (and its
      # cursors) must hold a child once.
      def pairs(keys)
        table = @through.klass.arel_table
        relation = apply_scope(@through, @through.klass.all).unscope(:order, :select).where(@owner_key => keys)
        relation = relation.where(@through.type => @parent_class.polymorphic_name) if @through.type
        source_type = @reflection.options[:source_type]
        relation = relation.where(@source.foreign_type => source_type) if source_type
        relation.select(table[@owner_key].as(OWNER), table[@source.join_foreign_key].as(LINK)).distinct
      end

      def apply_scope(reflection, relation) = reflection.scope ? reflection.scope_for(relation) : relation
    end
  end
end
