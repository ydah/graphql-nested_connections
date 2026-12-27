# frozen_string_literal: true

RSpec.describe "Aggregates over the items of a connection" do
  # Fields that call items.<operation>(column) for each { field name => [operation, column] }.
  def connection_type(fields)
    Class.new(GraphQL::Types::Relay::BaseConnection) do
      graphql_name "AggregatingConnection"
      edge_type(Types::RecordType.edge_type)
      field :total_count, Integer, null: false
      fields.each do |name, (operation, column)|
        field name, GraphQL::Types::JSON, resolve_each: true
        define_singleton_method(name) { |connection, _| connection.items.public_send(*[operation, column].compact) }
        define_method(name) { self.class.public_send(name, object, context) }
      end
    end
  end

  def values(schema, name, selection, queries: nil)
    results = %i[execute execute_next].map do |execute|
      result = nil
      run = -> { result = schema.public_send(execute, "{ posts { #{name} #{selection} } }").to_h }
      queries ? expect(&run).to(make_sql_queries(queries)) : run.call
      result.fetch("data")["posts"].map { |post| post[name].values }
    end
    expect(results.first).to eq(results.last)
    results.last
  end

  def create_notes(owner, *scores)
    scores.each_with_index { |score, rank| owner.notes.create!(rank: rank, score: score) }
  end

  let(:all) do
    { sum: %i[sum score], average: %i[average score], minimum: %i[minimum score], maximum: %i[maximum score] }
  end
  let(:notes) { schema_with(:notes, connection_type(all), order: { rank: :asc }) }

  it "runs one query for each, over all children of every parent, and none for a page" do
    [[1, 2, 6], [], [nil], [4]].each { |scores| create_notes(create_post(0), *scores) }
    expect(values(notes, "notes", "{ sum average minimum maximum }", queries: 5).map { |v| v.map { |x| x&.to_f } })
      .to eq([[9, 3, 1, 6], [0, nil, nil, nil], [0, nil, nil, nil], [4, 4, 4, 4]])
    expect(values(notes, "notes", "(first: 1) { sum again: sum nodes { id } }", queries: 3).map(&:first))
      .to eq([9, 0, 0, 4])
  end

  it "refuses to count with a block, for which it would have to load every child" do
    type = connection_type({})
    type.field :good, Integer, resolve_legacy_instance_method: true
    type.define_method(:good) { object.items.count { |note| note.score > 1 } }
    create_notes(create_post(0), 1, 2)
    expect { schema_with(:notes, type, order: { rank: :asc }).execute("{ posts { notes { good } } }") }
      .to raise_error(ArgumentError, /count takes a column and no block/)
  end

  it "counts the values of a column, and tells whether there are children" do
    posts = [[1, nil, 1], [], [nil]].map { |scores| create_post(0).tap { |post| create_notes(post, *scores) } }
    { count: %i[count score], all: %i[count all], distinct: [:count, Arel.sql("DISTINCT score")],
      empty: [:empty?], exists: [:exists?], blank: [:blank?] }.each do |name, call|
      schema = schema_with(:notes, connection_type(name => call), order: { rank: :asc })
      expected = posts.map { |post| [post.notes.public_send(*call)] }
      expect(values(schema, "notes", "{ #{name} }", queries: 2)).to eq(expected)
      expect(values(schema, "notes", "(first: 1) { nodes { id } #{name} }").map(&:last)).to eq(expected.flatten)
    end
    schema = schema_with(:notes, connection_type(empty: [:empty?]), order: { rank: :asc })
    found = values(schema, "notes", "(first: 1) { nodes { id } empty }", queries: 2)
    expect(found.map(&:last)).to eq([false, true, false])
  end

  it "tells whether there are children also after the last of them" do
    create_notes(create_post(0), 1)
    schema = schema_with(:notes, connection_type(empty: [:empty?]), order: { rank: :asc })
    page = "notes(first: 1) { pageInfo { endCursor } }"
    cursor = schema.execute("{ posts { #{page} } }").to_h.dig("data", "posts", 0, "notes", "pageInfo", "endCursor")
    id = Post.sole.id
    result = schema.execute(%({ posts(id: #{id}) { notes(first: 1, after: "#{cursor}") { nodes { id } empty } } })).to_h
    expect(result.dig("data", "posts", 0, "notes")).to eq("nodes" => [], "empty" => false)
  end

  it "agrees with Active Record for every kind of association" do
    posts = Array.new(3) { create_post(2) }
    tags = %w[a b z].map { |name| Tag.create!(name: name, weight: name.ord) }
    posts.each_with_index do |post, i|
      post.tags = tags.first(i) + tags.first(i) # some twice
      post.labels = tags.last(i)
      post.comments.each { |comment| create_notes(comment, i, 5) }
    end
    { tags: :weight, visible_a_tags: :weight, shown_tags: :weight, labels: :weight, comment_notes: :score }
      .each do |name, column|
        type = connection_type(sum: [:sum, column], maximum: [:maximum, column])
        schema = schema_with(name, type, order: { id: :asc })
        expected = posts.map do |post|
          children = post.public_send(name).to_a.uniq.map { |child| child[column] }
          [children.sum, children.max]
        end
        expect(values(schema, name.to_s.camelize(:lower), "{ sum maximum }", queries: 3)).to eq(expected)
      end
  end

  it "takes the types of the model" do
    [1.5, 3.0].each { |price| Dog.first_or_create!.toys.create!(price: price) }
    schema = schema_with(:toys, connection_type(price: %i[maximum price]), order: { id: :asc }, parent: Animal)
    expect(values(schema, "toys", "{ price }")).to eq([[3.0]])
  end

  it "gives the sum of no children the type that Active Record gives it" do
    animal = Animal.create!
    columns = [:price, "price", "toys.price", :status, :id, Arel.sql("price + 1")]
    columns.each do |column|
      type = connection_type({})
      sums = []
      type.field :total, Integer, resolve_legacy_instance_method: true
      type.define_method(:total) { sums << object.items.sum(column) and 0 }
      values(schema_with(:toys, type, order: { id: :asc }, parent: Animal), "toys", "{ total }")
      expect(sums.map { |sum| [sum.class, sum] }.uniq).to eq([animal.toys.sum(column)].map { |sum| [sum.class, sum] })
    end
  end

  describe "with a time or a binary key" do
    before(:context) do
      ActiveRecord::Base.lease_connection.create_table(:keyed, force: true) do |t|
        t.datetime :time_key, precision: 6
        t.binary :binary_key, limit: 20
        t.integer :score
      end
    end

    after(:context) { ActiveRecord::Base.lease_connection.drop_table(:keyed) }

    it "finds the parents" do
      keyed = stub_const("Keyed", Class.new(ActiveRecord::Base) { self.table_name = "keyed" })
      %i[time_key binary_key].each do |key|
        keyed.has_many :"by_#{key}", class_name: "Keyed", foreign_key: key, primary_key: key
      end
      2.times do |i|
        keyed.create!(time_key: Time.utc(2024, 1, 1 + i), binary_key: "k\x00\xff\\1#{i}".b, score: i + 1)
      end
      %i[by_time_key by_binary_key].each do |name|
        schema = schema_with(name, connection_type(sum: %i[sum score]), order: { id: :asc }, parent: keyed)
        expect(values(schema, name.to_s.camelize(:lower), "{ sum }")).to eq([[1], [2]])
      end
    end
  end

  it "does not repeat a failed query for every parent" do
    Array.new(3) { create_post(1) }
    schema = schema_with(:comments, connection_type(sum: [:sum, Arel.sql("missing")]))
    schema.rescue_from(ActiveRecord::StatementInvalid) { raise GraphQL::ExecutionError, "failed" }
    %i[execute execute_next].each do |execute|
      failed = 0
      count = ->(event) { failed += 1 if event.payload[:exception] }
      result = ActiveSupport::Notifications.subscribed(count, "sql.active_record") do
        Post.transaction(requires_new: true) do
          @result = schema.public_send(execute, "{ posts { comments { sum } } }").to_h
          raise ActiveRecord::Rollback
        end
        @result
      end
      expect([failed, result["errors"].map { |error| error["message"] }.uniq]).to eq([1, ["failed"]])
    end
  end

  it "finds the parents by keys of several columns, and in slices" do
    shops = [["eu", 1], ["eu", 2], ["us", 1]].map { |region, number| Shop.create!(region: region, number: number) }
    shops.each_with_index { |shop, i| 2.times { |n| shop.sales.create!(number: (i * 10) + n, amount: i + n) } }
    type = connection_type(sum: %i[sum amount])
    schema = schema_with(:sales, type, order: { amount: :asc }, parent: Shop, max_parents_per_query: 2)
    expect(values(schema, "sales", "{ sum }", queries: 3)).to eq([[1], [3], [5]])
  end

  it "covers what filter: leaves, also when that is a join, or distinct, or has includes" do
    create_notes(create_post(0), 1, 2, 6)
    [->(notes, _) { notes.where(rank: 1..) }, ->(notes, _) { notes.where(rank: 1..).includes(:owner) },
     ->(notes, _) { notes.where(rank: 1..).distinct.order(:id) }].each do |filter|
      schema = schema_with(:notes, connection_type(all), order: { rank: :asc }, filter: filter)
      expect(values(schema, "notes", "{ sum maximum }")).to eq([[8, 6]])
    end
  end

  it "runs one query although several parents ask at the same time, as with AsyncDataloader" do
    config = Types::PostType.nested_connection_configs.fetch(:comments).fetch(nil)
    plan = GraphQL::NestedConnections::Planner::Plan.new(first: 1)
    scope = GraphQL::NestedConnections::Scope.of(config, config.target(Post), plan, {})
    batch = GraphQL::NestedConnections::Batch.new(config, scope, plan, [], {})
    allow(batch).to receive(:slices) { sleep(0.01) && [] }
    Array.new(3) { Thread.new { batch.aggregates(:sum, :post_id) } }.each(&:join)
    expect(batch).to have_received(:slices).once
  end

  it "loads the page for a field that reads it, also in a type that inherits from another connection type" do
    create_post(2)
    Comment.create!(post: Post.first, body: "spam", spam: true, created_at: Time.now)
    type = Class.new(Types::CommentConnection) do
      graphql_name "NewestConnection"
      field :newest, String, resolve_legacy_instance_method: true
      def newest = object.nodes.first&.body
    end
    schema = schema_with(:comments, type)
    expect(values(schema, "comments", "{ newest }", queries: 2)).to eq([["spam"]])
    result = schema.execute("{ posts { comments { newest totalCount } } }", context: { hide_spam: true })
    expect(result.to_h["data"]["posts"].sole["comments"].values).to eq(["post-c1", 2])
  end
end
