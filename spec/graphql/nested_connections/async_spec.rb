# frozen_string_literal: true

require "async"

RSpec.describe "GraphQL::Dataloader::AsyncDataloader", :committed,
               skip: ("every connection has an empty database of its own" if ENV.fetch("DB", "sqlite3") == "sqlite3") do
  around do |example|
    level = ActiveSupport::IsolatedExecutionState.isolation_level
    ActiveSupport::IsolatedExecutionState.isolation_level = :fiber
    example.run
  ensure
    [Comment, Post].each(&:delete_all)
    ActiveRecord::Base.connection_handler.clear_active_connections!
    ActiveSupport::IsolatedExecutionState.isolation_level = level
  end

  before { [3, 0, 1, 2].each { |size| create_post(size) } }

  let(:pause) { ActiveRecord::Base.connection.adapter_name == "Mysql2" ? "SLEEP(0.05)" : "length(pg_sleep(0.05)::text)" }
  let(:connection) do
    slow_id = Arel.sql("comments.id + 0 * #{pause}")
    Class.new(GraphQL::Types::Relay::BaseConnection) do
      graphql_name "AsyncConnection"
      edge_type(Types::CommentType.edge_type)
      field :total_count, Integer, null: false
      field :last_id, Integer, resolve_legacy_instance_method: true
      define_method(:last_id) { object.items.maximum(slow_id) }
    end
  end

  def run(schema, execute, query) = Sync { schema.public_send(execute, query).to_h }

  %i[execute execute_next].each do |execute|
    it "gives the results of GraphQL::Dataloader with as many queries on #{execute}" do
      query = "{ posts { comments(first: 1) { totalCount lastId nodes { body } pageInfo { hasNextPage } } } }"
      expected = schema_with(:comments, connection).public_send(execute, query).to_h
      expect(expected["data"]["posts"].map { |post| post["comments"]["totalCount"] }).to eq([3, 0, 1, 2])
      schema = schema_with(:comments, connection)
      schema.use(GraphQL::Dataloader::AsyncDataloader)
      result = nil
      expect { result = run(schema, execute, query) }.to make_sql_queries(4)
      expect(result).to eq(expected)
    end

    it "loads different fields at the same time on #{execute}" do
      sleeping = pause
      running = most = 0
      schema = schema_with(:comments, connection, filter: lambda { |comments, _context, nr:|
        comments.where("#{nr} + 0 * #{sleeping} > 0")
      }) { argument :nr, Integer }
      schema.use(GraphQL::Dataloader::AsyncDataloader)
      count = Class.new do
        define_method(:start) { |*| most = [most, running += 1].max }
        define_method(:finish) { |*| running -= 1 }
      end.new
      ActiveSupport::Notifications.subscribed(count, "load.graphql_nested_connections") do
        run(schema, execute, "{ posts { a: comments(nr: 1) { totalCount } b: comments(nr: 2) { totalCount } } }")
      end
      expect(most).to eq(2)
    end
  end
end
