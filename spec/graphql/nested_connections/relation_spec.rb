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

  it "marks the records as the scope says" do
    Post.has_many :frozen_comments, -> { readonly.strict_loading }, class_name: "Comment"
    Post.has_many :distinct_frozen_comments, -> { distinct.readonly.strict_loading }, class_name: "Comment"
    context = GraphQL::Query.new(AppSchema, "{ __typename }").context
    %i[frozen_comments distinct_frozen_comments].each do |association|
      post_type = schema_with(association: association).query.fields["posts"].type.unwrap
      config = post_type.nested_connection_configs[:comments]
      plan = GraphQL::NestedConnections::Planner::Plan.new(first: 1)
      comment = GraphQL::NestedConnections::Loader.call(config, [Post.first], context, plan).first.nodes.first
      expect([comment.readonly?, comment.strict_loading?]).to eq([true, true])
    end
  end

  it "ignores a limit of the association it goes through, as Active Record does" do
    Post.has_many :first_taggings, -> { order(:id).limit(1) }, class_name: "Tagging"
    Post.has_many :first_tags, through: :first_taggings, source: :tag
    tags = %w[x y].map { |name| Tag.create!(name: name) }
    Post.order(:id).each { |post| tags.each { |tag| Tagging.create!(post: post, tag: tag) } }
    schema = schema_with(:tags, Types::RecordConnection, association: :first_tags, order: { id: :asc })
    result = schema.execute("{ posts { tags { nodes { id } } } }").to_h["data"]["posts"]
    expect(result.map { |post| post["tags"]["nodes"].map { |tag| tag["id"].to_i } }).to eq([tags.map(&:id)] * 2)
  end

  it "applies conditions that need both tables of a through association" do
    Post.has_many :shown_tags, -> { where(taggings: { hidden: false }) }, through: :taggings, source: :tag
    Post.has_many :early_tags, -> { where("taggings.tag_id < tags.id + 1 AND tags.name < 'c'").references(:taggings) },
                  through: :taggings, source: :tag
    Post.has_many :a_taggings, -> { includes(:tag).where(tags: { name: "a" }) }, class_name: "Tagging"
    Post.has_many :a_tags, through: :a_taggings, source: :tag
    tags = %w[a b c].map { |name| Tag.create!(name: name) }
    Post.order(:id).each_with_index do |post, i|
      tags.each_with_index { |tag, n| Tagging.create!(post: post, tag: tag, hidden: n == i) }
      Tagging.create!(post: post, tag: tags.last)
    end
    %i[shown_tags early_tags a_tags].each do |association|
      schema = schema_with(:tags, Types::RecordConnection, association: association, order: { id: :asc })
      result = schema.execute("{ posts { tags { totalCount nodes { id } } } }").to_h["data"]["posts"]
      result = result.map { |post| post["tags"] }
      expected = Post.order(:id).map { |post| post.public_send(association).distinct.map(&:id).sort }
      expect(result.map { |page| page["nodes"].map { |tag| tag["id"].to_i } }).to eq(expected), association.to_s
      expect(result.map { |page| page["totalCount"] }).to eq(expected.map(&:size))
    end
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
