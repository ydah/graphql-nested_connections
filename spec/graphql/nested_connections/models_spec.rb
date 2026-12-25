# frozen_string_literal: true

# What the models themselves define: attribute types, single-table inheritance, table names and key types.
RSpec.describe "models" do
  query = <<~GRAPHQL
    query($after: String) {
      posts { records(first: 2, after: $after) { nodes { id } pageInfo { endCursor hasNextPage } } }
    }
  GRAPHQL
  let(:context) { GraphQL::Query.new(AppSchema, "{ __typename }").context }

  def config(association, strategy, parent: Animal, **)
    schema = schema_with(:records, Types::RecordConnection, association: association, strategy: strategy,
                                                            parent: parent, **)
    schema.query.fields["posts"].type.unwrap.nested_connection_configs[:records][nil]
  end

  def load(association, parents, strategy, **)
    plan = GraphQL::NestedConnections::Planner::Plan.new(first: 10, total_count: true)
    config = config(association, strategy, order: { id: :asc }, **)
    GraphQL::NestedConnections::Loader.call(config, parents, context, plan)
  end

  def all_pages(schema, query)
    ids = []
    after = nil
    loop do
      page = schema.execute(query, variables: { after: after }).to_h.dig("data", "posts", 0, "records")
      ids.concat(page["nodes"].map { |node| node["id"].to_i })
      return ids if !page["pageInfo"]["hasNextPage"] || ids.size > 20

      after = page["pageInfo"]["endCursor"]
    end
  end

  STRATEGIES.each do |strategy|
    context "with #{strategy}" do
      it "reads attributes through the model's types" do
        dog = Dog.create!
        Toy.create!(animal_id: dog.id, status: :sold, price: 12.5, settings: { "a" => 1 }, secret: "s3cret")
        toy = load(:toys, [dog], strategy).first.nodes.first
        expect(toy).to have_attributes(status: "sold", price: 12.5, settings: { "a" => 1 }, secret: "s3cret")
        expect(toy.attributes).to eq(dog.toys.first.attributes)
      end

      it "loads the parents of STI classes together, except where a class has an association of its own" do
        parents = [Dog.create!, Cat.create!, Animal.create!, Cat.create!]
        parents.each { |parent| [false, true].each { |hidden| Toy.create!(animal_id: parent.id, hidden: hidden) } }
        connections = nil
        expect { connections = load(:toys, parents, strategy) }.to make_sql_queries(2)
        expect(connections.map(&:nodes)).to eq(parents.map { |parent| parent.toys.order(:id).to_a })
        expect(connections.map(&:total_count)).to eq([2, 1, 2, 1])
      end

      it "loads children of an STI subclass" do
        dog = Dog.create!
        Toy.create!(animal_id: dog.id)
        ball = Ball.create!(animal_id: dog.id)
        expect(load(:balls, [dog], strategy).first).to have_attributes(nodes: [ball], total_count: 1)
      end

      it "loads the children of each model when one GraphQL type stands for several" do
        post = create_post(2)
        tag = Tag.create!(name: "a")
        records = [post, tag].map { |owner| Note.create!(owner: owner, rank: 1) }
        connections = load(:notes, [post, tag], strategy, parent: Post)
        expect(connections.map(&:nodes)).to eq(records.map { |note| [note] })
      end

      it "pages by columns whose stored value differs from the attribute" do
        dog = Dog.create!
        [1.5, 0.25, 1.5, 3, 0.5].each_with_index do |n, i|
          Toy.create!(animal_id: dog.id, price: n, status: i.even? ? :sold : :draft, opens_at: "10:00:0#{n}")
        end
        %i[price status].product(%i[asc desc]).each do |column, direction|
          schema = schema_with(:records, Types::RecordConnection, association: :toys, parent: Animal,
                                                                  strategy: strategy, order: { column => direction })
          expected = Toy.order(column => direction, id: direction).ids
          expect(all_pages(schema, query)).to eq(expected), "#{column} #{direction}"
        end
      end
    end
  end

  (STRATEGIES - %i[lateral]).each do |strategy|
    it "matches a foreign key of another type, in a table named like a keyword, with #{strategy}" do
      dogs = Array.new(2) { Dog.create! }
      lines = dogs.map { |dog| OrderLine.create!(record: dog) }
      connections = load(:order_lines, dogs, strategy)
      expect(connections.map(&:nodes)).to eq(lines.map { |line| [line] })
      expect(connections.map(&:total_count)).to eq([1, 1])
    end
  end

  it "does not pick a strategy that compares keys of different types" do
    dog = Dog.create!
    line = OrderLine.create!(record: dog)
    expect(load(:order_lines, [dog], :auto).first.nodes).to eq([line])
    next unless STRATEGIES.include?(:lateral)

    expect { load(:order_lines, [dog], :lateral) }
      .to raise_error(GraphQL::NestedConnections::ConfigurationError, /the parent's key to have the same type/)
  end

  it "keeps the fraction of a time in a cursor" do
    toy = Toy.create!(animal_id: Dog.create!.id, opens_at: "10:00:00.25").reload
    target = instance_double(GraphQL::NestedConnections::Target, klass: Toy, order: [%w[opens_at asc]],
                                                                 order_name: nil)
    codec = GraphQL::NestedConnections::CursorCodec
    expect(codec.decode(context, codec.encode(context, target, 1, toy), target).values).to eq([toy.opens_at])
  end

  it "pages by a normalized column that still holds other values" do
    dog = Dog.create!
    names = [" B", "a", "B ", "b", " a"].map { |name| { animal_id: dog.id, name: name } }
    names.each { |attributes| Toy.connection_pool.with_connection { |c| c.insert_fixture(attributes, "toys") } }
    expect(dog.toys.map(&:name)).to include(" B")
    %i[asc desc].each do |direction|
      schema = schema_with(:records, Types::RecordConnection, association: :toys, parent: Animal,
                                                              order: { name: direction })
      expect(all_pages(schema, query)).to eq(Toy.order(name: direction, id: direction).ids)
    end
  end

  it "pages past infinite times" do
    skip "only PostgreSQL has them" unless STRATEGIES.include?(:lateral)
    post = create_post(2)
    ends = [Float::INFINITY, Float::INFINITY, -Float::INFINITY, -Float::INFINITY, Float::INFINITY]
    ends.each { |time| Comment.create!(post: post, created_at: time) }
    %i[asc desc].each do |direction|
      schema = schema_with(:records, Types::RecordConnection, association: :comments, order: { created_at: direction })
      expect(all_pages(schema, query)).to eq(Comment.order(created_at: direction, id: direction).ids)
    end
  end

  it "pages past infinite numbers, and past NaN on PostgreSQL" do
    literals = { "sqlite3" => %w[9e999 -9e999], "postgresql" => ["'Infinity'", "'-Infinity'", "'NaN'"] }
    literals = literals[ENV.fetch("DB", "sqlite3")]
    skip "MySQL has neither" unless literals
    dog = Dog.create!
    # Active Record would write the text 'Infinity' on SQLite.
    (["1.5", "NULL", "0.1"] + (literals * 3)).each do |weight|
      Toy.where(id: Toy.create!(animal_id: dog.id)).update_all("weight = #{weight}")
    end
    %i[asc desc].product(STRATEGIES).each do |direction, strategy|
      schema = schema_with(:records, Types::RecordConnection, association: :toys, parent: Animal, strategy: strategy,
                                                              order: { weight: direction })
      expect(all_pages(schema, query)).to eq(Toy.order(weight: direction, id: direction).ids)
    end
  end

  it "refuses to order by a column whose value a cursor cannot hold" do
    (%w[digest parts sizes] & Toy.column_names).each do |column|
      expect { config(:toys, :auto, order: { column => :asc }).target(Animal) }
        .to raise_error(GraphQL::NestedConnections::ConfigurationError, /cannot hold the exact value of toys.#{column}/)
    end
  end

  it "resolves a field that an interface defines" do
    interface = Module.new do
      include GraphQL::Schema::Interface
      extend GraphQL::NestedConnections::DSL

      graphql_name "HasNotes"
      nested_connection :notes, Types::RecordConnection, null: false, model: Post, max_page_size: 5
    end
    type = Class.new(Types::BaseObject) { graphql_name("Post").then { implements interface } }
    note = Note.create!(owner: create_post(0), rank: 1)
    root = Class.new(Types::BaseObject) do
      graphql_name "Query"
      field :post, type, resolve_static: true
      define_singleton_method(:post) { |_context| note.owner }
      define_method(:post) { note.owner }
    end
    schema = Class.new(GraphQL::Schema) do
      query root
      use GraphQL::Dataloader
      use GraphQL::Execution::Next
    end
    results = %i[execute execute_next].map { |run| schema.public_send(run, "{ post { notes { nodes { id } } } }").to_h }
    expect(results).to all(eq({ "data" => { "post" => { "notes" => { "nodes" => [{ "id" => note.id.to_s }] } } } }))
  end
end
