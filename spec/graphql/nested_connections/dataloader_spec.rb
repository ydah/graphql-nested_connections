# frozen_string_literal: true

RSpec.describe GraphQL::NestedConnections::BatchSource do
  let(:posts) { Array.new(3) { |i| Post.create!(title: "p#{i}") } }

  before do
    posts.product([0, 1]) { |post, i| post.comments.create!(body: "#{post.title}-#{i}", created_at: Time.at(i)) }
  end

  def bodies(result)
    result["data"].transform_values { |posts| posts.map { |post| post["comments"]["nodes"].map(&:values) } }
  end

  it "loads a field in several places of the query with one query" do
    query = "{ all: posts { ...F } one: posts(id: #{posts[1].id}) { ...F } } " \
            "fragment F on Post { comments(first: 1) { nodes { body } } }"
    schema = schema_with
    expect { schema.execute_next(query) }.to make_sql_queries(3)
    results = %i[execute execute_next].map { |run| bodies(schema.public_send(run, query).to_h) }
    expect(results).to all(eq("all" => [[["p0-1"]], [["p1-1"]], [["p2-1"]]], "one" => [[["p1-1"]]]))
  end

  it "adds two queries for each level of connections in connections, however many parents the level has" do
    connection = lambda do |node_type|
      Class.new(GraphQL::Types::Relay::BaseConnection) do
        graphql_name "#{node_type.graphql_name}Connection"
        edge_type node_type.edge_type
        field :total_count, Integer, null: false
      end
    end
    note_type = Class.new(Types::BaseObject) do
      graphql_name "Note"
      field :rank, Integer, null: false
    end
    tag_type = Class.new(Types::BaseObject) do
      graphql_name "Tag"
      field :name, String, null: false
      nested_connection :notes, connection.call(note_type), null: false, order: { rank: :asc }
    end
    tags = %w[x y z].map { |name| Tag.create!(name: name) }
    tags.each_with_index { |tag, i| (i + 2).times { |rank| tag.notes.create!(rank: rank) } }
    posts.each_with_index { |post, i| post.tags = tags.rotate(i) }
    schema = schema_with(:tags, connection.call(tag_type), order: { name: :asc })
    query = "{ posts { tags(first: 2) { totalCount nodes { name notes(last: 1) { totalCount nodes { rank } } } } } }"
    page = { "totalCount" => 3, "nodes" => [["x", 2, 1], ["y", 3, 2]].map do |name, count, last|
      { "name" => name, "notes" => { "totalCount" => count, "nodes" => [{ "rank" => last }] } }
    end }
    %i[execute execute_next].each do |run|
      result = nil
      expect { result = schema.public_send(run, query).to_h }.to make_sql_queries(5)
      expect(result).to eq("data" => { "posts" => [{ "tags" => page }] * 3 })
    end
  end

  it "loads more parents at once than the dataloader may have fibers" do
    12.times { |i| Post.create!(title: "more#{i}") }
    schema = schema_with
    schema.use(GraphQL::Dataloader, fiber_limit: 4)
    query = "{ posts { comments(first: 1) { nodes { body } } } }"
    %i[execute execute_next].each do |run|
      expect { schema.public_send(run, query) }.to make_sql_queries(2)
    end
  end

  it "loads without a dataloader" do
    with_dataloader = schema_with
    schema = Class.new(GraphQL::Schema) do
      query with_dataloader.query
      use GraphQL::Execution::Next
      default_max_page_size 10
    end
    result = bodies(schema.execute_next("{ posts { comments(first: 1) { nodes { body } } } }").to_h)
    expect(result).to eq("posts" => [[["p0-1"]], [["p1-1"]], [["p2-1"]]])
  end

  it "prepares each argument once, and keeps the connection extension of the field" do
    prepared = []
    extension = Class.new(GraphQL::Schema::Field::ConnectionExtension) do
      def apply = super.tap { field.description("extended") }
    end
    filter = ->(relation, _, body:) { relation.where(body: body) }
    schema = schema_with(connection_extension: extension, filter: filter) do
      argument :body, String, prepare: ->(value, _) { value.tap { prepared << value } }
    end
    result = bodies(schema.execute_next('{ posts { comments(first: 1, body: "p1-0") { nodes { body } } } }').to_h)
    expect(result).to eq("posts" => [[], [["p1-0"]], []])
    expect(prepared).to eq(["p1-0"])
    expect(schema.query.fields["posts"].type.unwrap.fields["comments"].description).to eq("extended")
  end
end
