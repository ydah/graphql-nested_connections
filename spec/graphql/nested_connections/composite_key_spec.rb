# frozen_string_literal: true

# Sales belong to a shop by two columns, and their own primary key has two columns.
RSpec.describe "composite keys" do
  seed = Integer(ENV.fetch("SEED", Random.new_seed))
  query = "query($first: Int, $last: Int, $after: String, $before: String) { posts { " \
          "comments(first: $first, last: $last, after: $after, before: $before) { " \
          "totalCount pageInfo { hasNextPage hasPreviousPage } edges { cursor node { id } } } } }"

  def create_data(random)
    [Sale, Shop].each(&:delete_all)
    shops = %w[eu us].product([1, 2, 3])
    Shop.insert_all(shops.map { |region, number| { region: region, number: number } })
    # Sales without a shop, and numbers that repeat across regions.
    Sale.insert_all(%w[eu us].product((1..40).to_a).map do |region, number|
      { region: region, number: number, shop_number: [nil, 1, 2, 3].sample(random: random),
        amount: random.rand(0..4) }
    end)
  end

  def position(sale) = [-sale.amount, sale.region, sale.number]
  def sales(shop) = Sale.where(region: shop.region, shop_number: shop.number).sort_by { |sale| position(sale) }

  # The ids of the shop's page. The cursors point at sales of any shop.
  def page(shop, first, last, after, before)
    rows = sales(shop)
    rows = rows.select { |sale| (position(sale) <=> position(after)).positive? } if after
    rows = rows.select { |sale| (position(sale) <=> position(before)).negative? } if before
    rows = rows.first(first) if first
    rows = rows.last(last) if last
    rows.map { |sale| sale.id.to_s }
  end

  def connections(schema, query, variables = {})
    results = [schema.execute(query, variables: variables), schema.execute_next(query, variables: variables)]
    expect(results.first.to_h).to eq(results.last.to_h)
    results.first["data"]["posts"].map { |shop| shop["comments"] }
  end

  STRATEGIES.each do |strategy|
    it "pages by a composite foreign and primary key with #{strategy} (seed #{seed})" do
      order = { amount: :desc, region: :asc, number: :asc }
      schema = schema_with(:comments, Types::RecordConnection, association: :sales, max_page_size: 50, order: order,
                                                               parent: Shop, strategy: strategy, cursor_scope: :global)
      random = Random.new(seed)
      10.times do
        create_data(random)
        shops = Shop.order(:region, :number).to_a
        whole = connections(schema, query)
        expect(whole.map { |c| c["totalCount"] }).to eq(shops.map { |shop| sales(shop).size })
        cursors = whole.flat_map { |c| c["edges"] }.to_h { |edge| [edge["node"]["id"], edge["cursor"]] }
        10.times do
          first, last = Array.new(2) { random.rand(0..6) if random.rand < 0.5 }
          after, before = Array.new(2) { shops.flat_map { |s| sales(s) }.sample(random: random) if random.rand < 0.5 }
          pages = connections(schema, query, "first" => first, "last" => last,
                                             "after" => after && cursors.fetch(after.id.to_s),
                                             "before" => before && cursors.fetch(before.id.to_s))
          expect(pages.map { |c| c["edges"].map { |edge| edge["node"]["id"] } })
            .to eq(shops.map { |shop| page(shop, first, last, after, before) })
        end
      end
    end
  end

  it "resumes at a cursor, which belongs to its own parent only" do
    create_data(Random.new(1))
    schema = schema_with(:comments, Types::RecordConnection, association: :sales, max_page_size: 50, parent: Shop,
                                                             order: { amount: :desc })
    all = connections(schema, query).first["edges"]
    variables = { "first" => 2, "after" => all[1]["cursor"] }
    messages = schema.execute_next(query, variables: variables)["errors"].map { |error| error["message"] }
    expect(messages).to eq(["Cursor belongs to another parent"] * (Shop.count - 1))

    Shop.where.not(region: "eu").or(Shop.where.not(number: 1)).delete_all
    page = connections(schema, query, variables).first
    expect(page["edges"]).to eq(all[2, 2])
    expect(page["pageInfo"]).to eq({ "hasNextPage" => all.size > 4, "hasPreviousPage" => true })
  end

  it "returns each child once from a distinct relation" do
    create_data(Random.new(1))
    schemas = %i[sales distinct_sales].map do |association|
      schema_with(:comments, Types::RecordConnection, association: association, max_page_size: 50, parent: Shop,
                                                      order: { amount: :desc })
    end
    plain, distinct = schemas.map { |schema| connections(schema, query) }
    expect(distinct).to eq(plain)
  end

  it "pages children with a composite primary key under a parent with a single one" do
    post = create_post(0)
    create_data(Random.new(1))
    Post.has_many :sales
    Sale.where(shop_number: 1).update_all(post_id: post.id)
    schema = schema_with(:comments, Types::RecordConnection, association: :sales, max_page_size: 50, order: {})
    ids = connections(schema, query).last["edges"].map { |edge| edge["node"]["id"] }
    expect(ids).to eq(Sale.where(shop_number: 1).order(:region, :number).map { |sale| sale.id.to_s })
  end

  it "gives a parent whose key is partly nil an empty connection" do
    config = schema_with(:comments, Types::RecordConnection, association: :sales, parent: Shop, order: {})
             .query.fields["posts"].type.unwrap.nested_connection_configs[:comments]
    plan = GraphQL::NestedConnections::Planner::Plan.new(first: 2, total_count: true)
    context = GraphQL::Query.new(AppSchema, "{ __typename }").context
    connection = GraphQL::NestedConnections::Loader.call(config, [Shop.new(region: "eu")], context, plan).first
    expect([connection.nodes, connection.total_count]).to eq([[], 0])
  end

  it "asks for an index on all the key's columns" do
    schema = schema_with(:comments, Types::RecordConnection, association: :sales, parent: Shop,
                                                             order: { post_id: :asc })
    expect { GraphQL::NestedConnections.verify!(schema) }
      .to raise_error(GraphQL::NestedConnections::ConfigurationError, /post_id must be NOT NULL/)
    schema = schema_with(:comments, Types::RecordConnection, association: :sales, parent: Shop, order: { number: :asc })
    expect { GraphQL::NestedConnections.verify!(schema) }
      .to output(/index on sales \(region, shop_number, number\)/).to_stderr
    schema = schema_with(:comments, Types::RecordConnection, association: :sales, parent: Shop, order: { amount: :asc })
    expect { GraphQL::NestedConnections.verify!(schema) }.not_to output.to_stderr
  end

  it "rejects going through an association with a composite key" do
    schema = schema_with(:comments, Types::RecordConnection, association: :posts, parent: Shop, order: {})
    expect { GraphQL::NestedConnections.verify!(schema) }
      .to raise_error(GraphQL::NestedConnections::ConfigurationError, /goes through sales, which has a composite key/)
  end
end
