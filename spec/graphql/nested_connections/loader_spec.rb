# frozen_string_literal: true

RSpec.describe GraphQL::NestedConnections::Loader do
  let(:config) { Types::PostType.nested_connection_configs[:comments][nil] }
  let(:context) { GraphQL::Query.new(AppSchema, "{ __typename }").context }
  let!(:posts) { [3, 0, 1].map { |n| create_post(n, title: "p#{n}") } }

  def plan(first: 2, **)
    GraphQL::NestedConnections::Planner::Plan.new(first: first, **)
  end

  def load(parents, config: self.config, **)
    described_class.call(config, parents, context, plan(**))
  end

  it "returns one connection per parent, in the parents' order, repeating duplicates" do
    parents = [posts[2], posts[0], posts[1], posts[0]]
    connections = load(parents)
    expect(connections.map { |c| c.nodes.map(&:body) }).to eq([%w[p1-c0], %w[p3-c2 p3-c1], [], %w[p3-c2 p3-c1]])
    expect(connections.map(&:has_next_page)).to eq([false, true, false, true])
  end

  it "keeps the ranking column out of the records" do
    record = load(posts).first.nodes.first
    expect(record.attributes.keys).to match_array(Comment.column_names)
    expect(record).not_to be_new_record
  end

  it "puts an error at each parent the cursor does not belong to" do
    cursor = load(posts).first.end_cursor
    result = load(posts, after: cursor)
    expect(result[1]).to be_a(GraphQL::ExecutionError).and(have_attributes(message: "Cursor belongs to another parent"))
    expect(result[2]).to be_a(GraphQL::ExecutionError)
    expect(result[0].nodes.map(&:body)).to eq(%w[p3-c0])
    expect(result[0].has_previous_page).to be(true)
  end

  it "refuses a parent loaded without its key, and finds nothing for one that is not saved" do
    expect { load(Post.select(:title).to_a) }
      .to raise_error(GraphQL::NestedConnections::ConfigurationError, /a Post was loaded without id/)
    expect(load([Post.new]).first.nodes).to eq([])
  end

  it "splits the parents into max_parents_per_query per query" do
    small = GraphQL::NestedConnections::Config.new(
      field: config.field, association: :comments, order: config.order, model: nil, cursor_scope: :parent,
      max_parents_per_query: 2
    )
    parents = Array.new(5) { |i| create_post(i % 3) }
    connections = nil
    expect { connections = load(parents, config: small, page: false, total_count: true) }.to make_sql_queries(3)
    expect { connections.each(&:nodes) }.to make_sql_queries(3)
    expect(connections.map(&:total_count)).to eq([0, 1, 2, 0, 1])
  end

  it "loads more parents than SQLite takes SELECTs in a UNION ALL" do
    Post.insert_all(Array.new(501) { { title: "many" } })
    parents = Post.where(title: "many").order(:id).to_a
    { parents.first => "a", parents.last => "b" }.each do |post, body|
      Comment.create!(post: post, body: body, created_at: Time.at(0))
    end
    bodies = load(parents).map { |connection| connection.nodes.map(&:body) }
    expect(bodies).to eq([["a"], *([[]] * 499), ["b"]])
    expect { load(parents.first(500)) }.to make_sql_queries(1)
    counted = { page: false, total_count: true }
    expect { load(parents, **counted) }.to make_sql_queries(1) # in no UNION ALL
    capped = schema_with(max_count: 3).query.fields["posts"].type.unwrap.nested_connection_configs[:comments][nil]
    expect(load(parents, config: capped, **counted).map(&:total_count)).to eq([1, *([0] * 499), 1])
  end

  it "counts lazily, once for the whole batch, when totalCount was not selected" do
    connections = load(posts)
    expect { connections.each(&:total_count) }.to make_sql_queries(1)
    expect(connections.map(&:total_count)).to eq([3, 0, 1])
  end

  it "takes the count of a parent whose children all fit on the page from the page" do
    connections = nil
    sqls = capture_sql { connections = load(posts, total_count: true) }
    expect(connections.map(&:total_count)).to eq([3, 0, 1])
    # p3 has 3 comments and a page of 2; the page itself counts the others.
    expect(sqls.size).to eq(2)
    expect { load(posts, first: 3, total_count: true) }.to make_sql_queries(1)
    expect { load(posts, first: nil, last: 3, total_count: true) }.to make_sql_queries(1)
  end

  it "counts all children, not the ones on this side of a cursor" do
    cursor = load(posts).first.end_cursor
    expect(load(posts.first(1), after: cursor, total_count: true).first.total_count).to eq(3)
  end

  it "loads no page when only the count is wanted, until something asks for it" do
    connections = nil
    expect { connections = load(posts, page: false, total_count: true) }.to make_sql_queries(1)
    expect(connections.map(&:total_count)).to eq([3, 0, 1])
    expect { expect(connections.map { |c| c.nodes.size }).to eq([2, 0, 1]) }.to make_sql_queries(1)
  end

  it "links each child to the parent object it was loaded for" do
    comment = load(posts).first.nodes.first
    expect { expect(comment.post).to equal(posts.first) }.to make_sql_queries(0)
  end

  it "leaves the children as Active Record does after post.comments" do
    Note.create!(owner: posts.first, rank: 1)
    state = lambda do |record|
      record.class.reflect_on_all_associations(:belongs_to).map do |reflection|
        association = record.association(reflection.name)
        [reflection.name, association.loaded?, association.stale_target?, association.target, record.changes]
      end
    end
    { comments: 3, clean_comments: 3, notes: 1 }.each do |name, size|
      type = schema_with(name, Types::RecordType.connection_type, order: { id: :asc }).query.fields["posts"].type.unwrap
      children = load(posts, config: type.nested_connection_configs[name][nil], first: 9).first.nodes
      expect(children.size).to eq(size)
      expect(children.map(&state)).to eq(Post.find(posts.first.id).public_send(name).sort_by(&:id).map(&state))
    end
  end

  it "reports each batch through ActiveSupport::Notifications" do
    events = []
    callback = ->(*, payload) { events << payload }
    ActiveSupport::Notifications.subscribed(callback, GraphQL::NestedConnections::EVENT) do
      load(posts, total_count: true)
      load(posts, page: false, total_count: true)
    end
    event = { field: "Post.comments", parents: 3, strategy: STRATEGIES.last, count_query: true }
    expect(events).to eq([{ **event, rows: 4 }, { **event, rows: 0 }])
  end

  it "names its queries in the log as Active Record does" do
    names = []
    callback = ->(*, payload) { names << payload[:name] unless %w[SCHEMA TRANSACTION].include?(payload[:name]) }
    ActiveSupport::Notifications.subscribed(callback, "sql.active_record") { load(posts, total_count: true) }
    expect(names).to eq(["Comment Load", "Comment Count"])
  end

  it "asks the database for the indexes once" do
    config = schema_with.query.fields["posts"].type.unwrap.nested_connection_configs[:comments][nil]
    asked = 0
    callback = ->(*, payload) { asked += 1 if payload[:name] == "SCHEMA" }
    after = load(posts.first(1), config: config).first.end_cursor
    load(posts.first(1), config: config, after: after)
    ActiveSupport::Notifications.subscribed(callback, "sql.active_record") do
      load(posts.first(1), config: config, after: after)
    end
    expect(asked).to eq(0)
  end
end
