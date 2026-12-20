# frozen_string_literal: true

RSpec.describe GraphQL::NestedConnections::Loader do
  let(:config) { Types::PostType.nested_connection_configs[:comments] }
  let(:context) { GraphQL::Query.new(AppSchema, "{ __typename }").context }
  let(:posts) { [3, 0, 1].map { |n| create_post(n, title: "p#{n}") } }

  def plan(first: 2, after: nil, total_count: false)
    GraphQL::NestedConnections::Planner::Plan.new(first: first, after: after, total_count: total_count)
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

  it "splits the parents into max_parents_per_query per query" do
    small = GraphQL::NestedConnections::Config.new(
      field: config.field, association: :comments, order: config.order, model: nil, cursor_scope: :parent,
      max_parents_per_query: 2
    )
    parents = Array.new(5) { |i| create_post(i % 3) }
    connections = nil
    expect { connections = load(parents, config: small, total_count: true) }.to make_sql_queries(6)
    expect(connections.map(&:total_count)).to eq([0, 1, 2, 0, 1])
  end

  it "counts lazily, once for the whole batch, when totalCount was not selected" do
    connections = load(posts)
    expect { connections.each(&:total_count) }.to make_sql_queries(1)
    expect(connections.map(&:total_count)).to eq([3, 0, 1])
  end

  it "reports each batch through ActiveSupport::Notifications" do
    events = []
    callback = ->(*, payload) { events << payload }
    ActiveSupport::Notifications.subscribed(callback, GraphQL::NestedConnections::EVENT) do
      load(posts, total_count: true)
    end
    expect(events).to eq([{ field: "Post.comments", parents: 3, rows: 4, strategy: :window, count_query: true }])
  end
end
