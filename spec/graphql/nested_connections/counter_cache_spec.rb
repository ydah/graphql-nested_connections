# frozen_string_literal: true

RSpec.describe "counter_cache:" do
  # The columns differ from the real numbers of comments, which tells where a count came from.
  before do
    { "a" => 70, "b" => 80, "c" => nil }.each do |title, count|
      create_post(3, title: title).update!(counted_comments_count: count)
    end
  end

  def counts(schema, selection, sql_queries:)
    results = %i[execute execute_next].map do |execute|
      result = nil
      expect { result = schema.public_send(execute, "{ posts { comments#{selection} } }").to_h }
        .to make_sql_queries(sql_queries)
      result
    end
    expect(results.first).to eq(results.last)
    results.last["data"]["posts"].map { |post| post["comments"]["totalCount"] }
  end

  def counted(**, &) = schema_with(association: :counted_comments, counter_cache: true, **, &)

  it "takes totalCount from the parent's column, and counts the children where that is NULL" do
    expect(counts(counted, "(first: 1) { totalCount nodes { body } }", sql_queries: 3)).to eq([70, 80, 3])
    Post.where(title: "c").update_all(counted_comments_count: 90)
    expect(counts(counted, "(first: 1) { totalCount nodes { body } }", sql_queries: 2)).to eq([70, 80, 90])
    expect(counts(counted, "{ totalCount }", sql_queries: 1)).to eq([70, 80, 90])
  end

  it "counts the children unless the field asks for the column" do
    expect(counts(schema_with(association: :counted_comments), "{ totalCount }", sql_queries: 2)).to eq([3, 3, 3])
  end

  it "trusts a page with all children more than the column" do
    expect(counts(counted, "{ totalCount nodes { body } }", sql_queries: 2)).to eq([3, 3, 3])
  end

  it "counts the children that filter: leaves" do
    filter = ->(comments, _context, body: nil) { body ? comments.where(body: body) : comments }
    schema = counted(filter: filter) { argument :body, String, required: false }
    expect(counts(schema, "(body: \"a-c1\") { totalCount }", sql_queries: 2)).to eq([1, 0, 0])
    expect(counts(schema, "{ totalCount }", sql_queries: 2)).to eq([70, 80, 3])
  end

  it "counts the children that scope_items leaves" do
    schema = counted
    count = lambda do |context|
      schema.execute("{ posts { comments { totalCount } } }", context: context).to_h["data"]["posts"]
            .map { |post| post["comments"]["totalCount"] }
    end
    Comment.where(body: "a-c0").update_all(spam: true)
    expect([count.call({ hide_spam: true }), count.call({})]).to eq([[2, 3, 3], [70, 80, 3]])
  end

  it "counts the children of parents that were loaded without the column" do
    config = counted.query.fields["posts"].type.unwrap.nested_connection_configs[:comments][nil]
    plan = GraphQL::NestedConnections::Planner::Plan.new(first: 1, total_count: true, page: false)
    context = GraphQL::Query.new(AppSchema, "{ __typename }").context
    connections = GraphQL::NestedConnections::Loader.call(config, Post.select(:id).to_a, context, plan)
    expect(connections.map(&:total_count)).to eq([3, 3, 3])
  end

  it "refuses an association without a counter cache" do
    expect { schema_with(counter_cache: true).execute("{ posts { comments { totalCount } } }") }
      .to raise_error(GraphQL::NestedConnections::ConfigurationError, /comments has no active counter cache in Post/)
  end
end
