# frozen_string_literal: true

RSpec.describe GraphQL::NestedConnections::KeysetConnection do
  let(:relation) { { value: Comment.order(created_at: :desc) } }
  let(:schema) { schema_for(relation) }

  before { create_post(7) }

  def schema_for(relation, type = Types::CommentConnection, **options)
    query_type = Class.new(Types::BaseObject) do
      graphql_name "Query"
      field :items, type, null: false, resolve_static: true, **options
      define_singleton_method(:items) { |_context| relation[:value] }
      define_method(:items) { relation[:value] }
    end
    Class.new(GraphQL::Schema) do
      query query_type
      use GraphQL::Dataloader
      use GraphQL::Execution::Next
      default_max_page_size 3
      connections.add(ActiveRecord::Relation, GraphQL::NestedConnections::KeysetConnection)
    end
  end

  def execute(arguments = "first: 3", select = "edges { cursor node { body } } pageInfo { hasNextPage }")
    query = "{ items(#{arguments}) { #{select} } }"
    results = %i[execute execute_next].map { |runtime| schema.public_send(runtime, query).to_h }
    expect(results.first).to eq(results.last)
    results.first
  end

  def bodies(result) = result.dig("data", "items", "edges").map { |edge| edge.dig("node", "body") }

  it "neither repeats nor skips rows that others add or delete between the pages" do
    first = execute
    expect(bodies(first)).to eq(%w[post-c6 post-c5 post-c4])
    create_post(2, title: "new", created_at: Time.utc(2027))
    Comment.where(body: "post-c5").delete_all
    cursor = first.dig("data", "items", "edges", 2, "cursor")
    expect(bodies(execute("first: 3, after: #{cursor.inspect}"))).to eq(%w[post-c3 post-c2 post-c1])
  end

  # Every page of every size from every cursor, compared with the same page cut from all rows.
  def expect_pages_of(relation)
    all = relation.to_a
    context = GraphQL::Query.new(schema, "{ __typename }").context
    connect = ->(**page) { described_class.new(relation, context: context, max_page_size: 50, **page) }
    more = ->(page) { [page.has_previous_page, page.has_next_page] }
    cursors = all.map { |row| connect.call.cursor_for(row) }
    [nil, *all.each_index].product([nil, *all.each_index], [1, 2, 20]) do |after, before, size|
      range = all[(after ? after + 1 : 0)...(before || all.size)] || []
      cut = { after: after && cursors[after], before: before && cursors[before] }
      left_out = range.size > size
      first = connect.call(first: size, **cut)
      last = connect.call(last: size, **cut)
      expect([first, last].map(&:nodes)).to eq([range.first(size), range.last(size)])
      expect(more.call(first)).to eq([!after.nil?, !before.nil? || left_out])
      expect(more.call(last)).to eq([!after.nil? || left_out, !before.nil?])
    end
  end

  it "pages like the whole list, with ties and NULLs at either end" do
    split_at_random(1)
    [2, nil, 1, 2, nil, 1].each { |weight| Tag.create!(name: "t", weight: weight) }
    expect_pages_of(Tag.order(:name, :id))
    expect_pages_of(Post.last.comments.order(:created_at))
    %i[asc desc].each do |direction|
      weight = Tag.arel_table[:weight].public_send(direction)
      [weight, weight.nulls_first, weight.nulls_last].each { |order| expect_pages_of(Tag.order(order, :id)) }
      expect_pages_of(Tag.order(name: direction, weight: direction, id: direction))
    end
    texts = ENV["DB"] == "mysql" ? [] : ["weight ASC NULLS FIRST, id", "weight desc nulls last, id"]
    texts.each { |text| expect_pages_of(Tag.order(Arel.sql(text))) }
  end

  it "reads one row more than the page, however many queries the page takes" do
    split_at_random(1)
    weights = [1, 1, 1, 2, 2, 2, nil, nil, nil]
    weights.each { |weight| Tag.create!(name: "t", weight: weight) }
    context = GraphQL::Query.new(schema, "{ __typename }").context
    order = Tag.order(weight: :asc, id: :desc)
    connect = ->(**page) { described_class.new(order, context: context, max_page_size: 50, **page) }
    order.first(4).each do |tag|
      loaded = 0
      count = ->(*, payload) { loaded += payload[:record_count] }
      ActiveSupport::Notifications.subscribed(count, "instantiation.active_record") do
        connect.call(first: 4, after: connect.call.cursor_for(tag)).nodes
      end
      expect(loaded).to eq(5)
    end
  end

  it "does not look for NULL in a column that cannot have it" do
    context = GraphQL::Query.new(schema, "{ __typename }").context
    %i[asc desc].each do |direction|
      order = Comment.order(id: direction)
      connect = ->(**page) { described_class.new(order, context: context, max_page_size: 3, **page) }
      after = connect.call.cursor_for(order.last(2).first)
      sql = capture_sql { expect(connect.call(after: after).nodes.size).to eq(1) }
      expect(sql).to contain_exactly(match(/\A(?!.*NULL)/))
    end
  end

  it "keeps joins, distinct, eager loading and the conditions of the relation" do
    create_post(2, title: "other")
    joined = Comment.joins(:post).where(posts: { title: "post" })
    [joined, joined.distinct, joined.eager_load(:post)].each { |rows| expect_pages_of(rows.order(:body, :id)) }
    relation[:value] = Comment.includes(:post).order(:id)
    expect { execute("first: 1", "nodes { body }") }.to make_sql_queries(4) # two in each runtime
  end

  it "takes an order as Active Record keeps it" do
    orders = ["created_at DESC", "comments.created_at desc, comments.id DESC", { created_at: :desc },
              Comment.arel_table[:created_at].desc, Arel.sql("created_at DESC")]
    pages = orders.map do |order|
      relation[:value] = Comment.order(order)
      execute
    end
    expect(pages.uniq.size).to eq(1)
    relation[:value] = Comment.order(created_at: :asc).reverse_order
    expect(execute).to eq(pages.first)
    relation[:value] = Comment.all
    expect(bodies(execute("first: 1"))).to eq(%w[post-c0])
  end

  it "counts all rows, and runs no page query for the count alone" do
    expect { expect(execute("first: 3", "totalCount").dig("data", "items", "totalCount")).to eq(7) }
      .to make_sql_queries(2) # one in each runtime
  end

  it "does not count when the page has all rows" do
    relation[:value] = Comment.where(body: %w[post-c0 post-c1])
    expect { expect(execute("first: 3", "nodes { body } totalCount").dig("data", "items", "totalCount")).to eq(2) }
      .to make_sql_queries(2) # one in each runtime
    ["first: 1", "last: 1", "first: 2, last: 1"].each do |page|
      expect(execute(page, "nodes { body } totalCount").dig("data", "items", "totalCount")).to eq(2)
    end
  end

  it "takes the first page of a preloaded association from its rows" do
    [3, nil, 3, 1, nil].each { |score| Note.create!(owner: Post.last, rank: 1, score: score) }
    context = GraphQL::Query.new(schema, "{ __typename }").context
    orders = [{ score: :asc }, { score: :desc }, { rank: :asc, id: :desc }, { score: :desc, id: :asc }, nil]
    orders.product([{ first: 2 }, { last: 2 }, { first: 9 }, { first: 4, last: 2 }]) do |order, page|
      notes = Post.last.notes.order(order)
      loaded, queried = [notes.load, notes.spawn.reset].map do |rows|
        described_class.new(rows, context: context, max_page_size: 50, **page)
      end
      rows = nil
      expect { rows = [loaded.nodes, loaded.has_next_page, loaded.has_previous_page, loaded.total_count] }
        .to make_sql_queries(0)
      expect(rows).to eq([queried.nodes, queried.has_next_page, queried.has_previous_page, queried.total_count])
    end
  end

  it "queries a loaded association whose order Ruby may not know, or that has an unsaved record" do
    texts = Comment.order(:body).load
    unsaved = Post.last.notes.load
    unsaved.build(rank: 1)
    context = GraphQL::Query.new(schema, "{ __typename }").context
    [texts, unsaved].each do |rows|
      connection = described_class.new(rows, context: context, max_page_size: 50)
      expect { connection.nodes }.to make_sql_queries(1)
      expect(connection.nodes).to all(be_persisted)
    end
  end

  it "counts the groups of a grouped relation" do
    create_post(1)
    relation[:value] = Post.joins(:comments).group(:id)
    schema = schema_for(relation, Class.new(GraphQL::Types::Relay::BaseConnection) do
      graphql_name "PostConnection"
      edge_type(Class.new(Types::BaseObject) { graphql_name "Post" and field(:id, GraphQL::Types::ID) }.edge_type)
      field :total_count, Integer
    end)
    expect(schema.execute("{ items { totalCount } }").dig("data", "items", "totalCount")).to eq(2)
  end

  it "pages a single field that returns it" do
    expected = execute
    schema.connections.add(ActiveRecord::Relation, GraphQL::Pagination::ActiveRecordRelationConnection)
    expect(execute).not_to eq(expected)
    rows = relation[:value]
    allow(relation).to receive(:[]) { described_class.new(rows) }
    expect(execute).to eq(expected)
  end

  it "answers a cursor that is not one of this order with an error" do
    cursor = execute.dig("data", "items", "edges", 0, "cursor")
    relation[:value] = Comment.order(:created_at)
    [cursor, "nonsense"].each do |given|
      result = execute("first: 3, after: #{given.inspect}", "nodes { body }")
      expect(result["errors"].map { |error| error["message"] }).to eq(["Invalid cursor"])
    end
  end

  it "says why it cannot page a relation" do
    {
      Comment.order("LOWER(body)") => /Query.items: can only order by columns of comments, got "LOWER\(body\)"/,
      Comment.joins(:post).order("posts.title") => /columns of comments, got "posts.title"/,
      Comment.joins(:post).order(Post.arel_table[:title].asc) => /columns of comments, got .*title/,
      Comment.order("bodi") => /comments.bodi does not exist. Did you mean body\?/,
      Comment.limit(5) => /cannot page a relation with a limit or offset/
    }.each do |rows, message|
      relation[:value] = rows
      expect { schema.execute("{ items { nodes { body } } }") }
        .to raise_error(GraphQL::NestedConnections::ConfigurationError, message)
    end
    unlimited = schema_for({ value: Comment.all }, max_page_size: nil)
    expect { unlimited.execute("{ items { nodes { body } } }") }.to raise_error(/Query.items: set max_page_size/)
  end
end
