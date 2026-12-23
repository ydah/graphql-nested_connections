# frozen_string_literal: true

RSpec.describe "differential test against graphql-ruby's own connection, one query per parent" do
  seed = Integer(ENV.fetch("SEED", Random.new_seed))

  selections = "totalCount pageInfo { hasNextPage hasPreviousPage } nodes { id: postId body }"
  arguments = "(first: $first, last: $last, after: $after, before: $before)"
  query = "query($id: ID, $first: Int, $last: Int, $after: String, $before: String) { " \
          "posts(id: $id) { comments#{arguments} { #{selections} } } }"

  # [association, SQL order]; every association has its own way to reach the children.
  associations = { comments: { created_at: :desc, id: :desc }, clean_comments: { spam: :asc, created_at: :asc } }

  def create_data(random)
    Comment.delete_all
    Post.delete_all
    Post.insert_all(Array.new(random.rand(1..12)) { |i| { title: "p#{i}" } })
    rows = Post.order(:id).pluck(:id).flat_map do |post_id|
      Array.new(random.rand(0..30)) do |i|
        { post_id: post_id, body: "#{post_id}-#{i}", spam: random.rand < 0.3,
          created_at: TestData::BASE_TIME + random.rand(0..5) + Rational(random.rand(0..2), 1_000_000) }
      end
    end
    Comment.insert_all(rows) if rows.any?
  end

  # graphql-ruby pages by offset, so the cursors are the 1-based positions of the rows.
  def expected(context, relation, first, last, after, before)
    ids = relation.pluck(:id)
    position = ->(comment) { comment && (ids.index(comment.id) + 1) }
    offset = ->(comment) { comment && context.schema.cursor_encoder.encode(position.call(comment).to_s) }
    # With both first and last, graphql-ruby takes last from the end of `first` rows even when fewer exist.
    if first && last
      rows = (position.call(before) || (ids.size + 1)) - (position.call(after) || 0) - 1
      first = first.clamp(..[rows, 0].max)
    end
    connection = GraphQL::Pagination::ActiveRecordRelationConnection.new(
      relation, context: context, first: first, last: last, after: offset.call(after), before: offset.call(before),
                max_page_size: 10
    )
    { "totalCount" => ids.size,
      "pageInfo" => { "hasNextPage" => connection.has_next_page, "hasPreviousPage" => connection.has_previous_page },
      "nodes" => connection.nodes.map { |c| { "id" => c.post_id, "body" => c.body } } }
  end

  associations.each do |association, order|
    it "matches for #{association} in 200 random cases (seed #{seed})" do
      schema = schema_with(association: association, max_page_size: 10, order: order)
      target = schema.query.fields["posts"].type.unwrap.nested_connection_configs[:comments].target(Post)
      context = GraphQL::Query.new(schema, "{ __typename }").context
      sql_order = target.order.to_h
      cursor = ->(post, c) { c && GraphQL::NestedConnections::CursorCodec.encode(context, target, post.id, c) }
      random = Random.new(seed)

      20.times do
        create_data(random)
        all = Post.order(:id).to_a
        10.times do
          first, last = Array.new(2) { random.rand(0..12) if random.rand < 0.5 }
          # A cursor belongs to one parent, so a case with cursors asks for that parent only.
          post = all.sample(random: random) if random.rand < 0.6
          children = post ? post.public_send(association).to_a : []
          after, before = Array.new(2) { children.sample(random: random) if random.rand < 0.6 }
          variables = { "id" => post&.id, "first" => first, "last" => last,
                        "after" => cursor.call(post, after), "before" => cursor.call(post, before) }
          legacy = schema.execute(query, variables: variables).to_h
          nxt = schema.execute_next(query, variables: variables).to_h

          message = "seed #{seed}, #{variables}"
          expect(nxt).to eq(legacy), message
          expect(nxt["data"]["posts"].map { |p| p["comments"] }).to eq(
            (post ? [post] : all).map do |parent|
              expected(context, parent.public_send(association).reorder(sql_order), first, last, after, before)
            end
          ), message
        end
      end
    end
  end
end
