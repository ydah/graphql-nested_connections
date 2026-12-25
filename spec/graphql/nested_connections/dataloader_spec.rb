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
