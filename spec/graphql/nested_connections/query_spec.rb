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

  it "does not read the rows before a cursor that have its value in the first column" do
    mysql = ENV["DB"] == "mysql"
    Tag.connection.add_index(:tags, %i[weight id])
    Tag.connection.add_index(:tags, %i[weight id], order: { id: :desc }, name: "mixed")
    Tag.connection.schema_cache.clear_data_source_cache!("tags")
    Tag.insert_all(Array.new(2000) { |i| { name: "t", weight: i % 4 } })
    Tag.connection.execute("ANALYZE #{"TABLE " if mysql}tags")
    reads = -> { Tag.connection.select_rows("SHOW SESSION STATUS LIKE 'Handler_read%'").sum { |row| row.last.to_i } }
    context = GraphQL::Query.new(schema_with, "{ __typename }").context
    %i[asc desc].each do |direction|
      order = Tag.order(weight: :asc, id: direction)
      rows = order.offset(1700).first(4)
      connect = ->(**page) { GraphQL::NestedConnections::KeysetConnection.new(order, context: context, **page) }
      page = connect.call(first: 3, after: connect.call.cursor_for(rows.first))
      before = reads.call if mysql
      sql = capture_sql { expect(page.nodes).to eq(rows.drop(1)) }.first.sub(/\$1|\?/, "4")
      if mysql
        expect(reads.call - before).to be < 50
      elsif STRATEGIES.include?(:lateral)
        plan = Tag.connection.select_values("EXPLAIN (ANALYZE) #{sql}").join("\n")
        expect(plan).to include("Index")
        expect(plan.scan(/Rows Removed by Filter: (\d+)/).flatten.sum(&:to_i)).to be < 50 # of other weights
      else
        plan = Tag.connection.select_all("EXPLAIN QUERY PLAN #{sql}").pluck("detail")
        expect(plan).to contain_exactly(/\ASEARCH tags USING .*INDEX \w+ \(weight=\? AND id[<>]\?\)\z/)
      end
    end
  end

  it "reads a page with several values of the first column in one query on PostgreSQL" do
    skip "the others do not find (a, b) > (x, y) in an index" unless STRATEGIES.include?(:lateral)
    Tag.connection.add_index(:tags, %i[weight id])
    Tag.connection.schema_cache.clear_data_source_cache!("tags")
    tags = [1, 1, 2, 2].map { |weight| Tag.create!(name: "t", weight: weight) }
    connect = lambda do |**page|
      GraphQL::NestedConnections::KeysetConnection.new(Tag.order(:weight), context: context, max_page_size: 5, **page)
    end
    after = connect.call.cursor_for(tags.first)
    expect { expect(connect.call(first: 2, after: after).nodes).to eq(tags[1, 2]) }.to make_sql_queries(1)
  end

  it "stops reading the children of a parent after the page, also through another table, on PostgreSQL" do
    skip "SQLite and MySQL choose another plan for few children" unless STRATEGIES.include?(:lateral)
    Tag.connection.add_index(:tags, %i[weight id])
    Tag.connection.schema_cache.clear_data_source_cache!("tags")
    Tag.insert_all(Array.new(2000) { |i| { name: "t", weight: i % 40 } })
    post = Post.create!
    Tagging.insert_all(Tag.order(:weight, :id).ids.map { |id| { post_id: post.id, tag_id: id } })
    %w[tags taggings].each { |table| Tag.connection.execute("ANALYZE #{table}") }
    schema = schema_with(:tags, Types::RecordConnection, order: { weight: :asc }, strategy: :union, max_page_size: 3)
    sql = capture_sql { schema.execute("{ posts { tags { nodes { id } } } }") }.last
    plan = Tag.connection.select_values("EXPLAIN (ANALYZE) #{sql}").join("\n")
    expect(plan.scan(/actual.* rows=(\d+)/).flatten.map(&:to_i).max).to be < 100
  end

  it "sorts the children once for a page after a cursor when no index has the order" do
    order = { rank: :asc, score: :desc }
    post = Post.create!
    Note.insert_all(Array.new(6) { |i| { owner_type: "Post", owner_id: post.id, rank: i / 4, score: i % 2 } })
    page = "query($id: ID, $after: String) { posts(id: $id) { notes(first: 2, after: $after) { " \
           "nodes { id } pageInfo { endCursor } } } }"
    STRATEGIES.each do |strategy|
      schema = schema_with(:notes, Types::RecordConnection, order: order, strategy: strategy)
      notes = lambda do |after = nil|
        schema.execute(page, variables: { id: post.id, after: after }).to_h.dig("data", "posts", 0, "notes")
      end
      cursor = notes.call["pageInfo"]["endCursor"]
      sql = capture_sql { expect(notes.call(cursor)["nodes"].size).to eq(2) }.last
      expect(sql.scan(/FROM .notes./).size).to eq(1)
    end
  end

  it "reads the rows of the through table once for a page after a cursor on SQLite" do
    skip "the other databases look them up child by child" unless Tag.connection.adapter_name == "SQLite"
    schema = schema_with(:tags, Types::RecordConnection, order: { weight: :asc }, strategy: :union)
    post = Post.create!(tags: Array.new(6) { |i| Tag.new(name: "t", weight: i / 3) })
    page = "query($id: ID, $after: String) { posts(id: $id) { tags(first: 2, after: $after) { " \
           "nodes { id } pageInfo { endCursor } } } }"
    tags = lambda { |**variables|
      schema.execute(page, variables: { id: post.id, **variables }).to_h.dig("data", "posts", 0, "tags")
    }
    first = tags.call
    sql = capture_sql { expect(tags.call(after: first["pageInfo"]["endCursor"])["nodes"].size).to eq(2) }.last
    plan = Tag.connection.select_all("EXPLAIN QUERY PLAN #{sql}").pluck("detail")
    expect(plan.grep(/(SEARCH|SCAN) taggings/).size).to eq(1)
    expect(plan.grep(/DISTINCT/)).to be_empty # which IN does not need
  end
end
