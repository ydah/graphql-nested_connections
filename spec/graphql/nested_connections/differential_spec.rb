# frozen_string_literal: true

RSpec.describe "differential test against graphql-ruby's own connection, one query per parent" do
  seed = Integer(ENV.fetch("SEED", Random.new_seed))

  selections = "totalCount pageInfo { hasNextPage hasPreviousPage } nodes { id }"
  arguments = "(first: $first, last: $last, after: $after, before: $before, orderBy: $order, maxId: $maxId)"
  query = "query($id: ID, $first: Int, $last: Int, $after: String, $before: String, " \
          "$order: PostCommentsOrder, $maxId: Int) { " \
          "posts(id: $id) { comments#{arguments} { #{selections} } } }"

  count_query = "query($id: ID, $maxId: Int) { posts(id: $id) { comments(maxId: $maxId) { totalCount } } }"

  # Every association here reaches its children in a different way.
  orders = {
    comments: { created_at: :desc, id: :desc },
    clean_comments: { spam: :asc, created_at: :asc },
    notes: { rank: :desc },
    tags: { name: :asc },
    visible_a_tags: { name: :desc, id: :asc },
    shown_tags: { name: :asc },
    early_tags: { name: :desc },
    a_tags: { id: :desc },
    comment_notes: { rank: :asc },
    top_comment_notes: { rank: :desc },
    linked_posts: { id: :desc },
    linking_posts: { id: :asc },
    labels: { name: :desc },
    # Through more than one association.
    tag_notes: { rank: :asc },
    low_tag_notes: { rank: :desc },
    tag_posts: { id: :asc },
    tag_comments: { created_at: :asc },
    label_notes: { id: :desc }
  }

  nullable = { "Comment" => %i[edited_at reviewed_post_id], "Note" => [:score], "Tag" => [:weight], "Post" => [:title] }

  def sample(random, count, from) = Array.new(from.empty? ? 0 : random.rand(0..count)) { from.sample(random: random) }

  def insert(model, rows)
    model.delete_all
    model.insert_all(rows) if rows.any?
    model.order(:id).pluck(:id)
  end

  def create_data(random)
    posts = insert(Post, Array.new(random.rand(1..12)) { { title: ["p", "q", nil].sample(random: random) } })
    comments = insert(Comment, sample(random, 150, posts).map do |id|
      { post_id: id, spam: random.rand < 0.3,
        created_at: TestData::BASE_TIME + random.rand(0..5) + Rational(random.rand(0..2), 1_000_000),
        edited_at: (TestData::BASE_TIME + random.rand(0..2) if random.rand < 0.6),
        reviewed_post_id: (random.rand(0..2) if random.rand < 0.6) }
    end)
    tags = insert(Tag, Array.new(20) do
      { name: ("a".."z").to_a.sample(random: random), weight: [nil, 1, 2].sample(random: random) }
    end)
    insert(Tagging, sample(random, 150, posts).map do |id|
      { post_id: id, tag_id: tags.sample(random: random), hidden: random.rand < 0.3 }
    end)
    Labeling.delete_all
    labels = sample(random, 40, posts).map { |id| { post_id: id, tag_id: tags.sample(random: random) } }
    Labeling.insert_all(labels) if labels.any?
    owners = { "Post" => posts, "Comment" => comments, "Tag" => tags }
    insert(Note, sample(random, 200, owners.keys).flat_map do |type|
      sample(random, 1, owners[type]).map do |id|
        { owner_type: type, owner_id: id, rank: random.rand(0..5), score: [nil, 1, 2].sample(random: random) }
      end
    end)
    insert(Link, sample(random, 100, posts).map do |id|
      { post_id: id, subject_type: %w[Post Tag].sample(random: random), subject_id: posts.sample(random: random) }
    end)
    # Autovacuum may have found the tables empty after an earlier example, and PostgreSQL plans for that until told.
    tables = [Post, Comment, Tag, Tagging, Labeling, Note, Link].map(&:table_name).join(", ")
    Post.connection.execute("ANALYZE #{tables}") if STRATEGIES.include?(:lateral)
  end

  def in_order(relation, order, last)
    order.to_a.push(last).reduce(relation) do |ordered, (column, direction)|
      direction, nulls = direction.to_s.split("_", 2)
      node = relation.arel_table[column].public_send(direction)
      ordered.order(nulls ? node.public_send(nulls) : node)
    end
  end

  # graphql-ruby pages by offset, so the cursors are the 1-based positions of the rows.
  def expected(context, relation, first, last, after, before)
    ids = relation.map(&:id)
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
      "nodes" => connection.nodes.map { |record| { "id" => record.id.to_s } } }
  end

  cases = orders.keys.product(%i[window union])
  cases += %i[comments clean_comments notes].product(%i[lateral]) if STRATEGIES.include?(:lateral)

  cases.each_slice(PARTS).filter_map { |slice| slice[PART - 1] }.each do |association, strategy|
    it "matches for #{association} with #{strategy} in 200 random cases (seed #{seed})" do
      split_at_random(seed)
      filter = ->(children, _context, max_id: nil) { max_id ? children.where(id: ..max_id) : children }
      columns = nullable.fetch(Post.reflect_on_association(association).klass.name)
      named = { given: orders[association], by_id: { id: :asc }, nulls_asc: columns.to_h { |column| [column, :asc] },
                nulls_mixed: columns.zip(%i[desc asc]).to_h,
                nulls_inside: columns.zip(%i[desc_nulls_last asc_nulls_first]).to_h,
                nulls_outside: columns.zip(%i[asc_nulls_last desc_nulls_first]).to_h }
      schema, capped = [nil, 3].map do |max_count|
        schema_with(:comments, Types::RecordConnection,
                    association: association, max_page_size: 10, strategy: strategy,
                    order: {}, orders: named, filter: filter, max_count: max_count) do
          argument :max_id, Integer, required: false
        end
      end
      configs = schema.query.fields["posts"].type.unwrap.nested_connection_configs[:comments]
      context = GraphQL::Query.new(schema, "{ __typename }").context
      random = Random.new(seed)

      20.times do
        create_data(random)
        all = Post.order(:id).to_a
        10.times do
          first, last = Array.new(2) { random.rand(0..12) if random.rand < 0.5 }
          # A cursor belongs to one parent, so a case with cursors asks for that parent only.
          post = all.sample(random: random) if random.rand < 0.6
          order = configs.keys.sample(random: random)
          target = configs[order].target(Post)
          max_id = target.klass.ids.sample(random: random) if random.rand < 0.4
          relations = (post ? [post] : all).map do |parent|
            ids = parent.public_send(association).reorder(nil).distinct.ids
            relation = in_order(target.klass.where(id: ids), named[order], target.order.last)
            max_id ? relation.where(id: ..max_id) : relation
          end
          children = post ? relations.first.to_a : []
          after, before = Array.new(2) { children.sample(random: random) if random.rand < 0.6 }
          cursors = [after, before].map do |child|
            child && GraphQL::NestedConnections::CursorCodec.encode(context, target, post.id, child)
          end
          variables = { "id" => post&.id, "first" => first, "last" => last, "after" => cursors[0],
                        "before" => cursors[1], "order" => order.to_s.upcase, "maxId" => max_id }
          legacy = schema.execute(query, variables: variables).to_h
          nxt = schema.execute_next(query, variables: variables).to_h

          message = "seed #{seed}, #{variables}"
          expect(nxt).to eq(legacy), message
          expect(nxt["data"]["posts"].map { |p| p["comments"] }).to eq(
            relations.map { |relation| expected(context, relation, first, last, after, before) }
          ), message

          counts = %i[execute execute_next].map do |execute|
            result = capped.public_send(execute, count_query, variables: { "id" => post&.id, "maxId" => max_id }).to_h
            result["data"]["posts"].map { |p| p["comments"]["totalCount"] }
          end
          expect(counts).to eq([relations.map { |relation| [relation.count, 3].min }] * 2), message
        end
      end
    end
  end
end
