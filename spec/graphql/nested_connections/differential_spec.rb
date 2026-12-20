# frozen_string_literal: true

RSpec.describe "differential test against one query per parent" do
  seed = Integer(ENV.fetch("SEED", Random.new_seed))

  let(:schema) { schema_with(max_page_size: 20, cursor_scope: :global) }
  let(:target) { schema.query.fields["posts"].type.unwrap.nested_connection_configs[:comments].target(Post) }
  let(:context) { GraphQL::Query.new(schema, "{ __typename }").context }
  let(:query) do
    "query($first: Int, $after: String) { posts { comments(first: $first, after: $after) { " \
      "totalCount pageInfo { hasNextPage } nodes { id: postId body } } } }"
  end

  def create_data(random)
    Comment.delete_all
    Post.delete_all
    Post.insert_all(Array.new(random.rand(1..30)) { |i| { title: "p#{i}" } })
    rows = Post.order(:id).pluck(:id).flat_map do |post_id|
      Array.new(random.rand(0..50)) do |i|
        { post_id: post_id, body: "#{post_id}-#{i}",
          created_at: TestData::BASE_TIME + random.rand(0..10) + Rational(random.rand(0..2), 1_000_000) }
      end
    end
    Comment.insert_all(rows) if rows.any?
  end

  def expected(first, after)
    Post.order(:id).map do |post|
      relation = post.comments.order(created_at: :desc, id: :desc)
      if after
        relation = relation.where("comments.created_at < ? OR (comments.created_at = ? AND comments.id < ?)",
                                  after.created_at, after.created_at, after.id)
      end
      page = relation.limit(first + 1).to_a
      { "totalCount" => post.comments.count, "pageInfo" => { "hasNextPage" => page.size > first },
        "nodes" => page.first(first).map { |c| { "id" => c.post_id, "body" => c.body } } }
    end
  end

  it "matches per-parent queries in 200 random cases (seed #{seed})" do
    random = Random.new(seed)
    20.times do
      create_data(random)
      comments = Comment.all.to_a
      10.times do
        first = random.rand(0..20)
        after = comments.sample(random: random) if comments.any? && random.rand < 0.5
        cursor = after && GraphQL::NestedConnections::CursorCodec.encode(context, target, after.post_id, after)
        variables = { "first" => first, "after" => cursor }
        legacy = schema.execute(query, variables: variables).to_h
        nxt = schema.execute_next(query, variables: variables).to_h

        message = "seed #{seed}, first #{first}, after #{after&.id.inspect}"
        expect(nxt).to eq(legacy), message
        expect(nxt["data"]["posts"].map { |p| p["comments"] }).to eq(expected(first, after)), message
      end
    end
  end
end
