# frozen_string_literal: true

require "json"
require "securerandom"
require "zlib"
require "active_record"
require "graphql"
require_relative "nested_connections/version"

module GraphQL
  module NestedConnections
    class Error < StandardError; end
    class ConfigurationError < Error; end

    EVENT = "load.graphql_nested_connections"

    autoload :Batch, "graphql/nested_connections/batch"
    autoload :BatchSource, "graphql/nested_connections/source"
    autoload :Config, "graphql/nested_connections/config"
    autoload :CursorCodec, "graphql/nested_connections/cursor_codec"
    autoload :DSL, "graphql/nested_connections/dsl"
    autoload :KeysetConnection, "graphql/nested_connections/keyset_connection"
    autoload :Loader, "graphql/nested_connections/loader"
    autoload :OrderedTable, "graphql/nested_connections/ordered_table"
    autoload :Planner, "graphql/nested_connections/planner"
    autoload :PreloadedConnection, "graphql/nested_connections/preloaded_connection"
    autoload :Query, "graphql/nested_connections/query"
    autoload :Scope, "graphql/nested_connections/scope"
    autoload :Source, "graphql/nested_connections/source"
    autoload :Target, "graphql/nested_connections/target"

    # Checks every nested_connection, top_n and top_one field reachable from the schema, so a misconfiguration fails at
    # boot or in a test instead of on the first request.
    def self.verify!(schema)
      fields = schema.types.each_value.flat_map { |type| type.kind.fields? ? type.fields.values : [] }
      configs = fields.flat_map do |field|
        owner = field.owner
        next [] unless owner.respond_to?(:nested_connection_configs)

        owner.nested_connection_configs.fetch(field.original_name, {}).values
      end
      verify_dataloader!(schema) if configs.any?
      configs.uniq.each { |config| config.verify!(schema) }
      nil
    end

    # Without one, the legacy runtime fails at the first of these fields. Execution::Next does not need it.
    def self.verify_dataloader!(schema)
      return if schema.dataloader_class != GraphQL::Dataloader::NullDataloader || schema.respond_to?(:execute_next)

      raise ConfigurationError, "#{schema} needs `use GraphQL::Dataloader`"
    end
    private_class_method :verify_dataloader!
  end
end
