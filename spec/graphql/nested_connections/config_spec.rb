# frozen_string_literal: true

RSpec.describe GraphQL::NestedConnections::Config do
  let(:error) { GraphQL::NestedConnections::ConfigurationError }

  def verify(*, **)
    GraphQL::NestedConnections.verify!(schema_with(*, **))
  end

  it "accepts the application schema" do
    expect { GraphQL::NestedConnections.verify!(AppSchema) }.not_to raise_error
  end

  it "rejects a missing association" do
    expect { verify(association: :nope) }.to raise_error(error, /Post.comments: Post has no association :nope\z/)
    expect { verify(association: :coments) }.to raise_error(error, /no association :coments\. Did you mean comments\?/)
  end

  it "rejects an association that is not has_many" do
    expect { verify(association: :pinned_comment) }.to raise_error(error, /must be has_many, got has_one/)
  end

  it "rejects having in the scope of an association that goes through several" do
    Post.has_many :shared_notes, -> { group(:id).having("COUNT(*) > 1") }, through: :tags, source: :notes
    schema = schema_with(:notes, Types::RecordConnection, association: :shared_notes, order: { rank: :asc })
    Post.create!(title: "post")
    expect { schema.execute_next("{ posts { notes { nodes { id } } } }") }.to raise_error(error, /scope with having/)
  end

  it "rejects disable_joins on the way" do
    Post.has_many :apart_tags, through: :taggings, source: :tag, disable_joins: true
    Post.has_many :apart_notes, through: :apart_tags, source: :notes
    expect { verify(association: :apart_notes, order: { rank: :asc }) }
      .to raise_error(error, /apart_tags has disable_joins/)
  end

  it "reports what Rails finds wrong with the association" do
    Post.has_many :broken, through: :nowhere
    expect { verify(association: :broken) }.to raise_error(error, /Could not find the association :nowhere/)
  end

  it "rejects a scope that depends on the parent" do
    expect { verify(association: :titled_comments) }.to raise_error(error, /depends on the parent record/)
  end

  it "rejects an unknown order column" do
    expect { verify(order: { nope: :desc }) }.to raise_error(error, /comments.nope does not exist\z/)
    expect { verify(order: { created: :desc }) }.to raise_error(error, /does not exist\. Did you mean created_at\?/)
  end

  it "rejects an unknown order direction" do
    expect { verify(order: { created_at: :sideways }) }.to raise_error(error, /must be :asc or :desc.*got :sideways/)
  end

  it "rejects an order that is not a Hash" do
    expect { schema_with(order: :created_at) }.to raise_error(error, /order must be a Hash.*got :created_at/)
  end

  it "rejects values that would only fail in a query" do
    { filter: [:rank], max_parents_per_query: [0, "9"], max_count: [0, "9"], limit: ["3"] }.each do |name, values|
      values.each do |value|
        expect { schema_with(name => value) }
          .to raise_error(error, /Post.comments: #{name} must be .*got #{value.inspect}/)
      end
    end
    [-1, 1.5, nil].each { |limit| expect { schema_with(limit: limit) }.to raise_error(error, /limit must be/) }
    expect { schema_with(limit: 0) }.not_to raise_error
    expect { schema_with(order: {}, orders: {}) }.to raise_error(error, /orders: has no order/)
  end

  it "rejects an unknown cursor_scope" do
    expect { verify(cursor_scope: :everywhere) }.to raise_error(error, /cursor_scope must be one of/)
  end

  it "rejects an unknown strategy, and one the database or association cannot use" do
    expect { verify(strategy: :fastest) }.to raise_error(error, /strategy must be one of/)
    (%i[lateral union] - STRATEGIES).each do |strategy|
      expect { verify(strategy: strategy) }.to raise_error(error, /strategy: :#{strategy} needs PostgreSQL/)
    end
    STRATEGIES.each { |strategy| expect { verify(strategy: strategy) }.not_to raise_error }
    next unless STRATEGIES.include?(:lateral)

    expect { verify(association: :tags, order: { name: :asc }, strategy: :lateral) }
      .to raise_error(error, /cannot go through another association/)
  end

  it "uses a partial index only for an association with its condition" do
    partial = ActiveRecord::Base.connection.supports_partial_index?
    warning = output(/index on alerts \(post_id, level, id\)/).to_stderr
    { alerts: partial, open_alerts: false }.each do |association, unusable|
      schema = schema_with(:alerts, Types::RecordConnection, association: association, order: { level: :asc })
      config = schema.query.fields["posts"].type.unwrap.nested_connection_configs[:alerts][nil]
      expect(config.strategy(config.target(Post))).to eq(unusable ? :window : STRATEGIES.last)
      expect { GraphQL::NestedConnections.verify!(schema) }.public_send(unusable ? :to : :not_to, warning)
    end
  end

  it "asks for an index with the directions of the order, forwards or backwards" do
    expect { verify(order: { created_at: :desc, id: :asc }) }
      .to output(/index on comments \(post_id, created_at DESC, id\)/).to_stderr
    expect { verify(order: { created_at: :asc, id: :desc }) }
      .to output(/index on comments \(post_id, created_at, id DESC\)/).to_stderr
    expect { verify(order: { created_at: :asc }) }.not_to output.to_stderr
  end

  it "asks for an index with NULL where the order has it, if the database has such indexes" do
    postgresql = STRATEGIES.include?(:lateral)
    default, other = %i[asc_nulls_last asc_nulls_first].rotate(postgresql ? 0 : 1)
    expect { verify(order: { edited_at: default, id: :desc }) }
      .to output(/index on comments \(post_id, edited_at, id DESC\)/).to_stderr
    expectation = output(/index on comments \(post_id, edited_at ASC NULLS FIRST, id DESC\)/).to_stderr
    expect { verify(order: { edited_at: other, id: :desc }) }
      .public_send(*(postgresql ? [:to, expectation] : [:not_to, output.to_stderr]))
    next unless postgresql

    ActiveRecord::Base.transaction do
      orders = { edited_at: "DESC NULLS LAST" }
      ActiveRecord::Base.connection.add_index(:comments, %i[post_id edited_at id], name: "nulls", order: orders)
      expect { verify(order: { edited_at: :asc_nulls_first, id: :desc }) }.not_to output.to_stderr
      raise ActiveRecord::Rollback
    end
  end

  it "picks :window when no index leads to a parent's children" do
    post_type = schema_with(association: :unindexed).query.fields["posts"].type.unwrap
    config = post_type.nested_connection_configs[:comments][nil]
    Post.has_many :unindexed, class_name: "Comment", foreign_key: :reviewed_post_id
    expect(config.strategy(config.target(Post))).to eq(:window)
  end

  it "rejects a connection with no page size anywhere" do
    expect { verify(max_page_size: nil) }.to raise_error(error, /set max_page_size or default_page_size/)
  end

  it "accepts a field-level page size when the schema has none" do
    expect { verify(max_page_size: nil, default_page_size: 3) }.not_to raise_error
  end

  it "does not ask top_n for a page size" do
    expect { verify(:latest, [Types::CommentType], association: :comments, limit: 2, max_page_size: nil) }
      .not_to raise_error
  end

  def verify_type(macro, type, **)
    owner = Class.new(Types::BaseObject) { graphql_name "Post" }
    owner.public_send(macro, :latest, type, association: :comments, **)
    owner.nested_connection_configs[:latest][nil].verify!(AppSchema)
  end

  it "rejects a list or a connection type for top_one" do
    expect { verify_type(:top_one, [Types::CommentType]) }
      .to raise_error(error, /top_one returns one object, use top_n for a list/)
    expect { verify_type(:top_one, Types::CommentType.connection_type) }
      .to raise_error(error, /top_one returns one object, use nested_connection for a connection type/)
  end

  it "rejects a method that replaces the one of the field, but not one that the field replaces" do
    left_over = proc { def latest = object.comments.limit(2) }
    order = [left_over, proc { top_n :latest, [Types::CommentType], association: :comments, limit: 2 }]
    before, after = [order, order.reverse].map do |steps|
      type = Class.new(Types::BaseObject) { graphql_name "Post" }
      steps.each { |step| type.class_exec(&step) }
      type.nested_connection_configs[:latest][nil]
    end
    expect { before.verify!(AppSchema) }.not_to raise_error
    expect { after.verify!(AppSchema) }.to raise_error(error, /remove the method latest at .*config_spec\.rb:\d+/)
  end

  it "rejects the name of a model" do
    expect { verify(model: "Post") }.to raise_error(error, /model must be an ActiveRecord class, got "Post"/)
  end

  it "rejects the type of a child for nested_connection" do
    expect { verify_type(:nested_connection, Types::CommentType) }
      .to raise_error(error, /returns a connection type, such as Types::CommentType\.connection_type/)
  end

  it "accepts a connection type that does not inherit from graphql-ruby's" do
    page = Class.new(Types::BaseObject) do
      graphql_name "CommentPage"
      field :nodes, [Types::CommentType], null: false
    end
    expect { verify_type(:nested_connection, page, max_page_size: 5) }.not_to raise_error
  end

  it "rejects a type whose model it cannot find" do
    schema = schema_with
    schema.query.fields["posts"].type.unwrap.graphql_name("Nothing")
    expect { GraphQL::NestedConnections.verify!(schema) }.to raise_error(error, /cannot find the ActiveRecord model/)
  end

  it "uses model: when the type name does not match the model" do
    schema = schema_with(model: Post)
    schema.query.fields["posts"].type.unwrap.graphql_name("Article")
    expect { GraphQL::NestedConnections.verify!(schema) }.not_to raise_error
  end

  it "appends the primary key to the order, in the direction of the last column" do
    config = Types::PostType.nested_connection_configs[:clean_comments][nil]
    expect(config.target(Post).order).to eq([%w[created_at desc], %w[id desc]].map { |c, d| [c, d.to_sym] })
  end

  it "warns when the child table has no index for the order" do
    expect { verify(order: { spam: :asc }) }.to output(/index on comments \(post_id, spam, id\)/).to_stderr
  end

  it "asks for an index on the through table's key and on a polymorphic key" do
    expect { verify(association: :linked_posts, order: {}) }.to output(/index on links \(post_id\)/).to_stderr
    expect { verify(association: :notes, order: { rank: :asc }) }
      .to output(/index on notes \(owner_type, owner_id, rank, id\)/).to_stderr
    expect { verify(association: :tags, order: { name: :asc }) }.not_to output.to_stderr
  end

  it "does not warn when the index matches" do
    expect { verify(order: { created_at: :desc, id: :desc }) }.not_to output.to_stderr
  end

  context "when the problem only shows on the first resolution" do
    before { Post.create!(title: "a") }

    it "raises ConfigurationError from the query" do
      schema = schema_with(association: :pinned_comment)
      expect { schema.execute_next("{ posts { comments { edges { cursor } } } }") }.to raise_error(error)
      expect { schema.execute("{ posts { comments { edges { cursor } } } }") }.to raise_error(error)
    end

    it "rejects parents that are not ActiveRecord records" do
      config = Types::PostType.nested_connection_configs[:comments][nil]
      plan = GraphQL::NestedConnections::Planner::Plan.new(first: 1)
      expect { GraphQL::NestedConnections::Loader.call(config, [Struct.new(:id).new(1)], nil, plan) }
        .to raise_error(error, /parents must be ActiveRecord records/)
    end

    it "rejects scope_items that does not return a relation" do
      node_type = Class.new(Types::CommentType) do
        graphql_name "ArrayComment"
        def self.scope_items(items, _context) = items.to_a
      end
      connection = Class.new(GraphQL::Types::Relay::BaseConnection) do
        graphql_name "ArrayCommentConnection"
        edge_type(node_type.edge_type)
      end
      schema = schema_with(:comments, connection)
      expect { schema.execute_next("{ posts { comments { edges { cursor } } } }") }
        .to raise_error(error, /ArrayComment.scope_items must return an ActiveRecord::Relation/)
    end
  end

  it "finds a schema that cannot batch in the legacy runtime" do
    query_type = AppSchema.query
    bare = Class.new(GraphQL::Schema) { query query_type }
    expect { GraphQL::NestedConnections.verify!(bare) }.to raise_error(error, /needs `use GraphQL::Dataloader`/)
    [GraphQL::Dataloader, GraphQL::Execution::Next].each do |plugin|
      schema = Class.new(GraphQL::Schema) do
        query query_type
        use plugin
      end
      expect { GraphQL::NestedConnections.verify!(schema) }.not_to raise_error
    end
  end
end
