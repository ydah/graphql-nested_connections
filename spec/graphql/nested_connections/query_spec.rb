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

  it "does not read the rows before a cursor when NULLs follow the values" do
    skip "only PostgreSQL needs a query of its own for the NULLs" unless STRATEGIES.include?(:lateral)
    Comment.connection.add_index(:comments, %i[post_id edited_at id])
    post = Post.create!
    Comment.insert_all(Array.new(2000) do |i|
      { post_id: post.id, body: i.to_s, created_at: TestData::BASE_TIME,
        edited_at: (TestData::BASE_TIME + i if i < 1500) }
    end)
    Comment.connection.execute("ANALYZE comments")
    schema = schema_with(max_page_size: 3, order: { edited_at: :asc })
    config = schema.query.fields["posts"].type.unwrap.nested_connection_configs[:comments][nil]
    cursor = GraphQL::NestedConnections::CursorCodec
             .encode(context, config.target(Post), post.id, Comment.order(:edited_at, :id).offset(1497).first)
    query = "query($after: String) { posts { comments(after: $after) { nodes { body } } } }"
    page = nil
    sql = capture_sql { page = schema.execute(query, variables: { "after" => cursor }).to_h }.last
    plan = Comment.connection.select_values("EXPLAIN (ANALYZE) #{sql}").join("\n")

    expect(page["data"]["posts"].last["comments"]["nodes"].map { |node| node["body"] }).to eq(%w[1498 1499 1500])
    expect(plan.scan(/Rows Removed by Filter: (\d+)/).flatten.sum(&:to_i)).to be < 10
  end
end
