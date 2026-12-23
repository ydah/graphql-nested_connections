# frozen_string_literal: true

# What an association scope or scope_items may add to the relation before the page and count SQL is built from it.
RSpec.describe "relations with their own clauses" do
  query = "{ posts { comments(first: 2) { totalCount nodes { body } } } }"

  before(:all) do
    Post.has_many :ordered_comments, -> { order(:created_at) }, class_name: "Comment"
    Post.has_many :limited_comments, -> { limit(1) }, class_name: "Comment"
    Post.has_many :offset_comments, -> { offset(1) }, class_name: "Comment"
    Post.has_many :narrow_comments, -> { select(:id, :post_id) }, class_name: "Comment"
    Post.has_many :joined_comments, -> { joins(post: :comments).distinct }, class_name: "Comment"
    Post.has_many :eager_comments, -> { eager_load(:post).where(posts: { title: "a" }) }, class_name: "Comment"
    Post.has_many :preloaded_comments, -> { includes(:post) }, class_name: "Comment"
  end

  before do
    create_post(3, title: "a")
    create_post(3, title: "b")
  end

  def load(association, query)
    schema = schema_with(association: association)
    legacy = schema.execute(query).to_h
    expect(schema.execute_next(query).to_h).to eq(legacy)
    connections = legacy["data"]["posts"].map { |post| post["comments"] }
    connections.map { |c| [c["totalCount"], c["nodes"].map { |node| node["body"] }] }
  end

  both = [[3, %w[a-c2 a-c1]], [3, %w[b-c2 b-c1]]]

  it "ignores the scope's order in favor of the field's" do
    expect(load(:ordered_comments, query)).to eq(both)
  end

  it "loads full records whatever the scope selects" do
    expect(load(:narrow_comments, query)).to eq(both)
  end

  it "returns each child once when the scope joins a has_many and is distinct" do
    expect(load(:joined_comments, query)).to eq(both)
  end

  it "applies conditions on an eager-loaded table" do
    expect(load(:eager_comments, query)).to eq([[3, %w[a-c2 a-c1]], [0, []]])
  end

  it "preloads what the scope includes" do
    config = schema_with(association: :preloaded_comments).query.fields["posts"].type.unwrap
                                                          .nested_connection_configs[:comments]
    plan = GraphQL::NestedConnections::Planner::Plan.new(first: 2)
    context = GraphQL::Query.new(AppSchema, "{ __typename }").context
    connections = GraphQL::NestedConnections::Loader.call(config, Post.order(:id).to_a, context, plan)
    expect(connections.flat_map(&:nodes)).to all(satisfy { |comment| comment.association(:post).loaded? })
  end

  %i[limited_comments offset_comments].each do |association|
    it "rejects #{association}, whose limit or offset would span all parents" do
      schema = schema_with(association: association)
      expect { schema.execute_next(query) }
        .to raise_error(GraphQL::NestedConnections::ConfigurationError, /limit or offset/)
    end
  end

  it "goes through a belongs_to, with nothing for a parent whose key is nil" do
    schema = schema_with(association: :siblings, parent: Comment)
    config = schema.query.fields["posts"].type.unwrap.nested_connection_configs[:comments]
    plan = GraphQL::NestedConnections::Planner::Plan.new(first: 2, total_count: true)
    context = GraphQL::Query.new(schema, "{ __typename }").context
    parents = [Comment.find_by!(body: "b-c0"), Comment.new, Comment.find_by!(body: "b-c1")]
    connections = GraphQL::NestedConnections::Loader.call(config, parents, context, plan)
    expect(connections.map { |c| [c.total_count, c.nodes.map(&:body)] })
      .to eq([[3, %w[b-c2 b-c1]], [0, []], [3, %w[b-c2 b-c1]]])
  end
end
