# frozen_string_literal: true

RSpec.describe "filter: of a nested connection" do
  let(:error) { GraphQL::NestedConnections::ConfigurationError }
  let(:by_spam) { ->(comments, _context, spam: nil) { spam.nil? ? comments : comments.where(spam: spam) } }

  def run(schema, field, posts: "posts", **)
    query = "{ #{posts} { comments#{field} } }"
    results = [schema.execute(query, **), schema.execute_next(query, **)].map(&:to_h)
    expect(results.first).to eq(results.last)
    results.last["data"]["posts"].map { |post| post["comments"] }
  end

  def expect_one_query_per_level(schema, field)
    query = "{ posts { comments#{field} } }"
    expect { schema.execute(query) }.to make_sql_queries(2)
    expect { schema.execute_next(query) }.to make_sql_queries(2)
  end

  def bodies(connections) = connections.map { |connection| connection["nodes"].map { |node| node["body"] } }

  before do
    %w[a b].each do |title|
      create_post(4, title: title).comments.order(:id).first(2).each { |comment| comment.update!(spam: true) }
    end
  end

  it "applies the client's arguments to the page, the count and the pages after a cursor" do
    schema = schema_with(filter: by_spam) { argument :spam, GraphQL::Types::Boolean, required: false }
    selection = "{ totalCount pageInfo { endCursor hasNextPage } nodes { body } }"
    connections = run(schema, "(spam: true, first: 1) #{selection}")
    expect(bodies(connections)).to eq([%w[a-c1], %w[b-c1]])
    expect(connections.map { |c| [c["totalCount"], c["pageInfo"]["hasNextPage"]] }).to eq([[2, true]] * 2)
    expect(run(schema, "{ totalCount }")).to eq([{ "totalCount" => 4 }] * 2)

    arguments = "(spam: true, after: #{connections.first["pageInfo"]["endCursor"].inspect})"
    after = run(schema, "#{arguments} #{selection}", posts: "posts(id: #{Post.first.id})")
    expect(bodies(after)).to eq([%w[a-c0]])
    expect_one_query_per_level(schema, "(spam: true) { nodes { body } }")
  end

  it "loads all parents together with an input object too" do
    input = Class.new(GraphQL::Schema::InputObject) do
      graphql_name "CommentFilter"
      argument :spam, GraphQL::Types::Boolean, required: false
      argument :any, [self], required: false
    end
    filter = ->(comments, _context, where:) { comments.where(where.any.first.to_h) }
    schema = schema_with(filter: filter) { argument :where, input }
    field = "(where: { any: [{ spam: false }] }) { nodes { body } }"
    expect(bodies(run(schema, field))).to eq([%w[a-c3 a-c2], %w[b-c3 b-c2]])
    expect_one_query_per_level(schema, field)
  end

  it "passes the context, and applies scope_items to what the filter returns" do
    filter = ->(comments, context) { comments.where(body: context[:bodies]) }
    schema = schema_with(filter: filter)
    context = { bodies: %w[a-c0 a-c3 b-c2], hide_spam: true }
    expect(bodies(run(schema, "{ nodes { body } }", context: context))).to eq([%w[a-c3], %w[b-c2]])
  end

  it "works with orders: and top_n" do
    orders = { newest: { created_at: :desc }, oldest: { created_at: :asc } }
    schema = schema_with(order: {}, orders: orders, filter: by_spam) do
      argument :spam, GraphQL::Types::Boolean, required: false
    end
    expect(bodies(run(schema, "(spam: false, orderBy: OLDEST) { nodes { body } }")))
      .to eq([%w[a-c2 a-c3], %w[b-c2 b-c3]])

    top = schema_with(:comments, [Types::CommentType], limit: 1, filter: by_spam) do
      argument :spam, GraphQL::Types::Boolean, required: false
    end
    expect(run(top, "(spam: true) { body }")).to eq([[{ "body" => "a-c1" }], [{ "body" => "b-c1" }]])
    expect_one_query_per_level(top, "(spam: true) { body }")
  end

  it "takes an argument that is named like one of the gem's where the gem adds none" do
    sort = Class.new(GraphQL::Schema::Enum) do
      graphql_name "Sort"
      value "X"
    end
    seen = []
    filter = lambda do |comments, _context, **arguments|
      seen << arguments
      comments
    end
    run(schema_with(filter: filter) { argument :order_by, sort }, "(orderBy: X) { totalCount }")
    top = schema_with(:comments, [Types::CommentType], limit: 1, filter: filter) { argument :first, Integer }
    run(top, "(first: 3) { body }")
    expect(seen.uniq).to eq([{ order_by: "X" }, { first: 3 }])
  end

  it "rejects arguments without a filter, and a filter that returns no relation" do
    ignored = schema_with { argument :spam, GraphQL::Types::Boolean, required: false }
    expect { GraphQL::NestedConnections.verify!(ignored) }.to raise_error(error, /arguments \[:spam\] need a filter:/)
    expect { ignored.execute_next("{ posts { comments { totalCount } } }") }.to raise_error(error, /need a filter:/)
    empty = schema_with(filter: ->(_comments, _context) {})
    expect { empty.execute_next("{ posts { comments { totalCount } } }") }
      .to raise_error(error, /filter: must return an ActiveRecord::Relation/)
  end

  it "rejects a filter that does not take the children and the context" do
    one = Class.new { def call(comments, spam: nil) = comments.where(spam: spam) }.new
    [->(comments) { comments }, ->(comments, spam: nil) { comments.where(spam: spam) }, -> {}, one,
     ->(comments, _context, _hash, _other) { comments }, one.method(:call),
     ->(comments, _context, _hash, spam: nil) { comments.where(spam: spam) },
     ->(comments = nil) { comments }].each do |filter|
      expect { schema_with(filter: filter) }.to raise_error(error, /filter must take the children and the context/)
    end
    [proc { |comments| comments }, ->(*all) { all.first }, ->(comments, _context, _hash) { comments },
     ->(comments = nil, _context = nil) { comments }].each do |filter|
      expect { schema_with(filter: filter) }.not_to raise_error
    end
  end

  it "gives the arguments to whatever has a call, as a Hash if it takes three parameters" do
    keywords = ->(comments, _context, **arguments) { comments.where(arguments) }
    object = Class.new { def call(comments, _context, spam: [true, false]) = comments.where(spam: spam) }.new
    [keywords, keywords.method(:call), object, object.method(:call),
     ->(comments, _context, arguments) { comments.where(arguments) },
     proc { |comments, _context, arguments| comments.where(arguments) }].each do |filter|
      schema = schema_with(filter: filter) { argument :spam, GraphQL::Types::Boolean, required: false }
      counts = ["", "(spam: true)"].map { |given| run(schema, "#{given} { totalCount }").first["totalCount"] }
      expect(counts).to eq([4, 2])
    end
  end

  describe "verify!" do
    def verify(filter, **argument)
      options = { required: false, **argument }
      schema = schema_with(filter: filter) { argument(:spam, GraphQL::Types::Boolean, **options) }
      GraphQL::NestedConnections.verify!(schema)
    end

    it "finds a filter that does not take the arguments of the field" do
      none = Class.new { def call(comments, _context) = comments }.new
      typo = ->(comments, _context, spma: nil) { spma ? nil : comments }
      # Ruby does not turn keywords into a Hash for a method that has keywords of its own.
      both = [->(comments, _context, _hash = {}, spma: nil) { spma ? nil : comments },
              ->(comments, _context, _hash = {}, spma:) { spma ? nil : comments }]
      [->(comments, _context) { comments }, typo, none, *both]
        .each { |filter| expect { verify(filter) }.to raise_error(error, /does not take the arguments \[:spam\]/) }

      one = Class.new { def call(comments, _context, spam: nil) = comments.where(spam: spam) }.new
      hash = ->(comments, _context, _arguments = {}) { comments }
      [by_spam, ->(comments, _context, **) { comments }, ->(*all) { all.first }, hash, one]
        .each { |filter| expect { verify(filter) }.not_to raise_error }
    end

    it "finds a filter that fails when the query leaves out an argument" do
      filter = ->(comments, _context, spam:) { comments.where(spam: spam) }
      expect { verify(filter) }.to raise_error(error, /needs a default for \[:spam\]/)
      [{ required: true }, { required: :nullable }, { default_value: false }].each do |argument|
        expect { verify(filter, **argument) }.not_to raise_error
      end
    end

    it "finds a type that does not suit the field" do
      list = schema_with(:comments, [Types::CommentType])
      expect { GraphQL::NestedConnections.verify!(list) }.to raise_error(error, /use top_n for a list/)
      connection = schema_with(limit: 1)
      expect { GraphQL::NestedConnections.verify!(connection) }.to raise_error(error, /use nested_connection for a/)
      expect { connection.execute_next("{ posts { comments { totalCount } } }") }
        .to raise_error(error, /use nested_connection for a/)
    end
  end
end
