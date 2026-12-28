# frozen_string_literal: true

RSpec.describe "nested connections on both runtimes" do
  def bodies(connection) = connection["edges"].map { |edge| edge["node"]["body"] }

  def expect_sql_on_both(count, query, **)
    expect { AppSchema.execute(query, **) }.to make_sql_queries(count)
    expect { AppSchema.execute_next(query, **) }.to make_sql_queries(count)
  end

  page_query = <<~GRAPHQL
    query($first: Int, $after: String) {
      posts {
        title
        comments(first: $first, after: $after) {
          totalCount
          pageInfo { hasNextPage hasPreviousPage startCursor endCursor }
          edges { cursor node { body } }
          nodes { body }
        }
      }
    }
  GRAPHQL

  post_query = <<~GRAPHQL
    query($id: ID!, $first: Int, $after: String) {
      post(id: $id) {
        comments(first: $first, after: $after) {
          totalCount
          pageInfo { hasNextPage hasPreviousPage }
          edges { node { body } }
        }
      }
    }
  GRAPHQL

  # The example in the README.
  it "loads an association of the nodes in one query" do
    post_type = Class.new(GraphQL::Schema::Object) do
      graphql_name "CommentPost"
      field :title, String
    end
    comment_type = Class.new(GraphQL::Schema::Object) do
      graphql_name "Comment"
      field :notes, [Types::RecordType], null: false, dataload: { association: true }
      field :post, post_type, dataload: { association: true }

      def notes = dataload_association(:notes)
      def post = dataload_association(:post)
    end
    3.times { |i| create_post(2, title: "p#{i}").comments.each { |comment| Note.create!(owner: comment, rank: i) } }
    schema = schema_with(:comments, comment_type.connection_type)
    query = "{ posts { comments(first: 2) { nodes { notes { id } post { title } } } } }"
    %i[execute execute_next].each do |execute|
      result = nil
      expect { result = schema.public_send(execute, query).to_h }.to make_sql_queries(3)
      nodes = result["data"]["posts"].flat_map { |post| post["comments"]["nodes"] }
      expect(nodes.map { |node| [node["notes"].size, node["post"]["title"]] })
        .to eq([[1, "p0"], [1, "p0"], [1, "p1"], [1, "p1"], [1, "p2"], [1, "p2"]])
    end
  end

  # The example in the README.
  it "loads values of the through table for the edges in one query" do
    tag_type = Class.new(GraphQL::Schema::Object) do
      graphql_name "Tag"
      field :name, String, null: false
    end
    edge = Class.new(GraphQL::Types::Relay::BaseEdge) do
      graphql_name "TaggingEdge"
      node_type tag_type
      field :hidden, "Boolean", null: false, resolve_batch: true
      define_singleton_method(:hidden) do |edges, context|
        keys = edges.map { |edge| [edge.parent.id, edge.node.id] }
        context.dataload_all_records(Tagging, keys, find_by: %i[post_id tag_id]).map(&:hidden)
      end
      define_method(:hidden) do
        dataload_record(Tagging, [object.parent.id, object.node.id], find_by: %i[post_id tag_id]).hidden
      end
    end
    connection = Class.new(GraphQL::Types::Relay::BaseConnection) do
      graphql_name "TaggingConnection"
      edge_type edge
    end
    tags = %w[x y z].map { |name| Tag.create!(name: name) }
    [[true, false, true], [false, true, false]].each do |hidden|
      post = create_post(0)
      tags.zip(hidden) { |tag, value| Tagging.create!(post: post, tag: tag, hidden: value) }
    end
    schema = schema_with(:tags, connection, order: { name: :asc })
    %i[execute execute_next].each do |execute|
      result = nil
      expect { result = schema.public_send(execute, "{ posts { tags(first: 2) { edges { hidden node { name } } } } }") }
        .to make_sql_queries(3)
      pages = result.to_h["data"]["posts"].map { |post| post["tags"]["edges"] }
      expect(pages.map { |edges| edges.map { |e| [e["node"]["name"], e["hidden"]] } })
        .to eq([[["x", true], ["y", false]], [["x", false], ["y", true]]])
    end
  end

  it "returns each parent's page and count" do
    create_post(3, title: "a")
    create_post(0, title: "b")
    create_post(1, title: "c")
    posts = run_both(page_query, variables: { "first" => 2 })["data"]["posts"]

    expect(posts.map { |p| bodies(p["comments"]) }).to eq([%w[a-c2 a-c1], [], %w[c-c0]])
    expect(posts.map { |p| p["comments"]["nodes"].map { |n| n["body"] } }).to eq([%w[a-c2 a-c1], [], %w[c-c0]])
    expect(posts.map { |p| p["comments"]["totalCount"] }).to eq([3, 0, 1])
    expect(posts.map { |p| p["comments"]["pageInfo"]["hasNextPage"] }).to eq([true, false, false])
    expect(posts.map { |p| p["comments"]["pageInfo"]["hasPreviousPage"] }).to eq([false, false, false])
    first = posts.first["comments"]
    expect(first["pageInfo"].values_at("startCursor", "endCursor"))
      .to eq(first["edges"].map { |e| e["cursor"] }.values_at(0, -1))
  end

  it "uses one page query and one count query whatever the number of parents" do
    create_post(4)
    expect_sql_on_both(3, page_query, variables: { "first" => 2 })
    19.times { create_post(4) }
    expect_sql_on_both(3, page_query, variables: { "first" => 2 })
  end

  it "takes a connection type that counts the items of graphql-ruby's connections" do
    3.times { create_post(3) }
    query = "{ posts { comments(first: 1) { totalCount nodes { body } } } }"
    [:size.to_proc, :count.to_proc, ->(items) { items.count(:all) }].each do |count|
      type = Class.new(GraphQL::Types::Relay::BaseConnection) do
        graphql_name "CountingConnection"
        edge_type(Types::CommentType.edge_type)
        field :total_count, Integer, null: false, resolve_legacy_instance_method: true
        define_method(:total_count) { count.call(object.items) }
      end
      schema = schema_with(:comments, type)
      %i[execute execute_next].each do |execute|
        result = nil
        expect { result = schema.public_send(execute, query) }.to make_sql_queries(3)
        expect(result.to_h["data"]["posts"].map { |post| post["comments"]["totalCount"] }).to eq([3, 3, 3])
      end
    end
  end

  it "takes a connection type of any name" do
    create_post(2, title: "a")
    type = Class.new(GraphQL::Types::Relay::BaseConnection) do
      graphql_name "CommentPage"
      edge_type(Types::CommentType.edge_type)
    end
    query = "{ posts { comments(first: 1) { nodes { body } } } }"
    results = %i[execute execute_next].map { |execute| schema_with(:comments, type).public_send(execute, query).to_h }
    expect(results).to all(eq("data" => { "posts" => [{ "comments" => { "nodes" => [{ "body" => "a-c1" }] } }] }))
  end

  it "does not load a page for a query that selects only totalCount" do
    3.times { create_post(2) }
    expect_sql_on_both(2, "{ posts { comments { totalCount } } }")
  end

  it "skips the count query when totalCount is not selected" do
    3.times { create_post(2) }
    expect_sql_on_both(2, "{ posts { comments(first: 1) { edges { node { body } } } } }")
  end

  it "pages forward from a cursor within its parent" do
    post = create_post(5, title: "a")
    create_post(5, title: "b")
    first_page = run_both(page_query, variables: { "first" => 2 })["data"]["posts"].first["comments"]
    variables = { "id" => post.id, "first" => 2, "after" => first_page["pageInfo"]["endCursor"] }
    second_page = run_both(post_query, variables: variables)["data"]["post"]["comments"]

    expect(bodies(second_page)).to eq(%w[a-c2 a-c1])
    expect(second_page["pageInfo"]).to eq("hasNextPage" => true, "hasPreviousPage" => true)
    expect(second_page["totalCount"]).to eq(5)
  end

  it "pages through timestamps that differ only in microseconds" do
    post = Post.create!(title: "a")
    6.times { |i| Comment.create!(post: post, body: "c#{i}", created_at: TestData::BASE_TIME + (i * 0.000001r)) }
    seen = []
    after = nil
    loop do
      query = "query($id: ID!, $after: String) { post(id: $id) { comments(first: 4, after: $after) { " \
              "pageInfo { hasNextPage endCursor } edges { node { body } } } } }"
      page = run_both(query, variables: { "id" => post.id, "after" => after })["data"]["post"]["comments"]
      seen.concat(bodies(page))
      break unless page["pageInfo"]["hasNextPage"]

      after = page["pageInfo"]["endCursor"]
    end
    expect(seen).to eq(%w[c5 c4 c3 c2 c1 c0])
  end

  it "returns an empty page for first: 0, with hasNextPage telling whether any child exists" do
    create_post(2)
    create_post(0)
    posts = run_both(page_query, variables: { "first" => 0 })["data"]["posts"]
    expect(posts.map { |p| bodies(p["comments"]) }).to eq([[], []])
    expect(posts.map { |p| p["comments"]["pageInfo"]["hasNextPage"] }).to eq([true, false])
  end

  it "treats a negative first as 0" do
    create_post(2)
    posts = run_both(page_query, variables: { "first" => -3 })["data"]["posts"]
    expect(bodies(posts.first["comments"])).to eq([])
  end

  it "caps first at max_page_size and defaults to default_page_size" do
    create_post(9)
    posts = run_both(page_query, variables: { "first" => 99 })["data"]["posts"]
    expect(bodies(posts.first["comments"]).size).to eq(5)
    clean = run_both("{ posts { cleanComments { edges { node { body } } } } }")["data"]["posts"]
    expect(bodies(clean.first["cleanComments"]).size).to eq(2)
  end

  it "applies the association scope to the page and the count" do
    post = create_post(2, title: "ok")
    Comment.create!(post: post, body: "spam", spam: true, created_at: TestData::BASE_TIME + 60)
    query = "{ posts { cleanComments(first: 5) { totalCount edges { node { body } } } } }"
    clean = run_both(query)["data"]["posts"].first["cleanComments"]
    expect(bodies(clean)).to eq(%w[ok-c1 ok-c0])
    expect(clean["totalCount"]).to eq(2)
  end

  it "applies the node type's scope_items to the page and the count" do
    post = create_post(2, title: "ok")
    Comment.create!(post: post, body: "spam", spam: true, created_at: TestData::BASE_TIME + 60)
    query = "{ posts { comments(first: 5) { totalCount edges { node { body } } } } }"
    visible = run_both(query, context: { hide_spam: true })["data"]["posts"].first["comments"]
    expect(bodies(visible)).to eq(%w[ok-c1 ok-c0])
    expect(visible["totalCount"]).to eq(2)
    all = run_both(query)["data"]["posts"].first["comments"]
    expect(all["totalCount"]).to eq(3)
  end

  it "applies the node type's scope_items to the children of top_n and top_one" do
    post = create_post(2, title: "ok")
    Comment.create!(post: post, body: "spam", spam: true, created_at: TestData::BASE_TIME + 60)
    query = "{ posts { latestComments { body } latestComment { body } } }"
    expect([true, false].map { |hide| run_both(query, context: { hide_spam: hide })["data"]["posts"].first })
      .to eq([%w[ok-c1 ok-c0], %w[spam ok-c1]].map do |bodies|
        { "latestComments" => bodies.map { |body| { "body" => body } }, "latestComment" => { "body" => bodies.first } }
      end)
  end

  it "rejects a cursor at every other parent and pages the one it belongs to" do
    create_post(3, title: "a")
    create_post(3, title: "b")
    query = "query($after: String) { posts { cleanComments(first: 1, after: $after) { " \
            "pageInfo { endCursor } edges { node { body } } } } }"
    cursor = run_both(query)["data"]["posts"].last["cleanComments"]["pageInfo"]["endCursor"]
    result = run_both(query, variables: { "after" => cursor })

    expect(result["data"]["posts"].first["cleanComments"]).to be_nil
    expect(bodies(result["data"]["posts"].last["cleanComments"])).to eq(%w[b-c1])
    expect(result["errors"]).to contain_exactly(
      a_hash_including("message" => "Cursor belongs to another parent", "path" => ["posts", 0, "cleanComments"])
    )
  end

  it "reports a malformed cursor as Invalid cursor" do
    post = create_post(1)
    result = run_both(post_query, variables: { "id" => post.id, "after" => "nope" })
    expect(result["errors"].map { |e| e["message"] }).to eq(["Invalid cursor"])
  end

  it "pages backward with last and before" do
    post = create_post(5, title: "a")
    query = "query($id: ID!, $before: String) { post(id: $id) { comments(last: 2, before: $before) { " \
            "pageInfo { hasNextPage hasPreviousPage startCursor } edges { node { body } } } } }"
    page = lambda do |before|
      run_both(query, variables: { "id" => post.id, "before" => before })["data"]["post"]["comments"]
    end

    last = page.call(nil)
    expect(bodies(last)).to eq(%w[a-c1 a-c0])
    expect(last["pageInfo"]).to include("hasNextPage" => false, "hasPreviousPage" => true)
    middle = page.call(last["pageInfo"]["startCursor"])
    expect(bodies(middle)).to eq(%w[a-c3 a-c2])
    expect(middle["pageInfo"]).to include("hasNextPage" => true, "hasPreviousPage" => true)
    first = page.call(middle["pageInfo"]["startCursor"])
    expect(bodies(first)).to eq(%w[a-c4])
    expect(first["pageInfo"]).to include("hasNextPage" => true, "hasPreviousPage" => false)
  end

  it "applies a cursor to every parent with cursor_scope: :global" do
    create_post(3, title: "a")
    create_post(4, title: "b")
    query = "query($after: String) { posts { commentsAnyCursor(first: 5, after: $after) { " \
            "edges { cursor node { body } } } } }"
    page = run_both(query, variables: { "after" => nil })["data"]["posts"]
    cursor = page.first["commentsAnyCursor"]["edges"][1]["cursor"]
    posts = run_both(query, variables: { "after" => cursor })["data"]["posts"]
    expect(posts.map { |p| bodies(p["commentsAnyCursor"]) }).to eq([%w[a-c0], %w[b-c0]])
  end

  it "batches aliases with different arguments separately" do
    2.times { |i| create_post(3, title: "p#{i}") }
    query = "{ posts { one: comments(first: 1) { edges { node { body } } } " \
            "two: comments(first: 2) { edges { node { body } } } } }"
    posts = run_both(query)["data"]["posts"]
    expect(posts.map { |p| [bodies(p["one"]), bodies(p["two"])] })
      .to eq([[%w[p0-c2], %w[p0-c2 p0-c1]], [%w[p1-c2], %w[p1-c2 p1-c1]]])
    expect_sql_on_both(3, query)
  end

  it "returns one child, or null, per parent in one query with top_one" do
    create_post(3, title: "a")
    create_post(0, title: "b")
    query = "{ posts { latestComment { body } } }"
    expect(run_both(query)["data"]["posts"].map { |post| post["latestComment"] })
      .to eq([{ "body" => "a-c2" }, nil])
    expect_sql_on_both(2, query)
    rows = []
    record = ->(event) { rows << event.payload[:rows] }
    ActiveSupport::Notifications.subscribed(record, GraphQL::NestedConnections::EVENT) { AppSchema.execute(query) }
    expect(rows).to eq([1])
  end

  it "returns top_n children per parent in one query" do
    create_post(3, title: "a")
    create_post(1, title: "b")
    query = "{ posts { latestComments { body } } }"
    posts = run_both(query)["data"]["posts"]
    expect(posts.map { |p| p["latestComments"].map { |c| c["body"] } }).to eq([%w[a-c2 a-c1], %w[b-c0]])
    rows = []
    record = ->(event) { rows << event.payload[:rows] }
    ActiveSupport::Notifications.subscribed(record, GraphQL::NestedConnections::EVENT) { AppSchema.execute(query) }
    expect(rows).to eq([3])
    expect_sql_on_both(2, query)
  end
end
