# frozen_string_literal: true

RSpec.describe "orders: of a nested connection" do
  let(:orders) { { newest: { created_at: :desc }, by_spam: { spam: :asc, created_at: :asc } } }
  let(:schema) { schema_with(order: {}, orders: orders) }

  def pages(schema, arguments = "", posts: "posts")
    query = "{ #{posts} { comments#{arguments} { pageInfo { endCursor } nodes { body } } } }"
    results = [schema.execute(query), schema.execute_next(query)].map(&:to_h)
    expect(results.first).to eq(results.last)
    results.last
  end

  def bodies(result) = result["data"]["posts"].map { |post| post["comments"]["nodes"].map { |node| node["body"] } }

  before do
    create_post(3, title: "a").comments.order(:id).first.update!(spam: true)
    create_post(2, title: "b")
  end

  it "sorts by the order the client names, and by the first one otherwise" do
    newest = [%w[a-c2 a-c1 a-c0], %w[b-c1 b-c0]]
    expect(bodies(pages(schema))).to eq(newest)
    expect(bodies(pages(schema, "(orderBy: null)"))).to eq(newest)
    expect(bodies(pages(schema, "(orderBy: NEWEST)"))).to eq(newest)
    expect(bodies(pages(schema, "(orderBy: BY_SPAM)"))).to eq([%w[a-c1 a-c2 a-c0], %w[b-c0 b-c1]])
  end

  it "describes the orders in the schema" do
    expect(schema.to_definition).to include("enum PostCommentsOrder {\n  BY_SPAM\n  NEWEST\n}")
      .and match(/orderBy: PostCommentsOrder = NEWEST/)
  end

  it "takes a cursor only in the order it was made for" do
    posts = "posts(id: #{Post.first.id})"
    first = pages(schema, "(first: 2, orderBy: BY_SPAM)", posts: posts)["data"]["posts"].first["comments"]
    after = "after: #{first["pageInfo"]["endCursor"].inspect}"
    expect(bodies(pages(schema, "(orderBy: BY_SPAM, #{after})", posts: posts))).to eq([%w[a-c0]])

    [schema, schema_with(order: { spam: :asc, created_at: :asc })].each do |other|
      messages = pages(other, "(#{after})", posts: posts)["errors"].map { |error| error["message"] }
      expect(messages).to eq(["Invalid cursor"])
    end
  end

  it "loads each order in one query, however many parents there are" do
    query = "{ posts { a: comments { nodes { body } } b: comments(orderBy: BY_SPAM) { nodes { body } } } }"
    expect { schema.execute(query) }.to make_sql_queries(3)
    expect { schema.execute_next(query) }.to make_sql_queries(3)
  end

  it "checks every order" do
    broken = schema_with(order: {}, orders: orders.merge(edited: { edited_at: :desc }))
    expect { GraphQL::NestedConnections.verify!(broken) }
      .to raise_error(GraphQL::NestedConnections::ConfigurationError, /edited_at must be NOT NULL/)
  end

  it "rejects order: next to orders:" do
    expect { schema_with(orders: orders) }
      .to raise_error(GraphQL::NestedConnections::ConfigurationError, "Post.comments: pass order: or orders:, not both")
  end
end
