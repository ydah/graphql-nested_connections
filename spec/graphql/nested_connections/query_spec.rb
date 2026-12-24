# frozen_string_literal: true

# The expected SQL differs per database only in quoting and bind markers. Regenerate with UPDATE_SQL_FIXTURES=1.
RSpec.describe GraphQL::NestedConnections::Query do
  let(:context) { GraphQL::Query.new(AppSchema, "{ __typename }").context }
  let(:parents) { [1, 2, 3].map { |id| Post.new(id: id) } }
  let(:cursor) do
    AppSchema.cursor_encoder.encode(JSON.dump(["nc1", 2, "2026-01-01T00:02:00.123456Z", 8]), nonce: true)
  end

  def load(strategy, **)
    config = schema_with(strategy: strategy).query.fields["posts"].type.unwrap.nested_connection_configs[:comments][nil]
    plan = GraphQL::NestedConnections::Planner::Plan.new(first: 2, **)
    GraphQL::NestedConnections::Loader.call(config, parents, context, plan)
  end

  it "builds the page and count queries" do
    sqls = capture_sql do
      load(:window)
      load(:window, page: false, total_count: true)
      load(:window, after: cursor)
      STRATEGIES.drop(1).each { |strategy| load(strategy, after: cursor) }
    end
    # activerecord 8.1 writes the derived table alias as "AS __nc_page" on SQLite; older versions omit AS.
    sqls = sqls.map { |sql| sql.gsub(") AS __nc_page ", ") __nc_page ") }
    path = File.join(__dir__, "../../fixtures/sql/#{ENV.fetch("DB", "sqlite3")}.sql")
    File.write(path, "#{sqls.join("\n")}\n") if ENV["UPDATE_SQL_FIXTURES"]
    skip "no recorded SQL for this database; record it with UPDATE_SQL_FIXTURES=1" unless File.exist?(path)
    expect(sqls).to eq(File.readlines(path, chomp: true))
  end
end
