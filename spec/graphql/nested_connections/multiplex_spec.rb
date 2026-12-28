# frozen_string_literal: true

# Operations of a multiplex share a dataloader.
RSpec.describe "nested connections of several operations" do
  query = "{ posts { comments(first: 2) { totalCount nodes { body } } } }"

  def multiplex(schema, runtime, *queries)
    queries = queries.map { |text, context| { query: text, context: context || {} } }
    schema.public_send(runtime, queries).map(&:to_h)
  end

  # Without the scope_items of Types::CommentType, unless the block defines one.
  def connection(&)
    comment_type = Class.new(GraphQL::Schema::Object) do
      graphql_name "Comment"
      field :body, String
      class_eval(&) if block_given?
    end
    Class.new(GraphQL::Types::Relay::BaseConnection) do
      graphql_name "CommentConnection"
      edge_type comment_type.edge_type
      field :total_count, Integer, null: false
      field :viewer, String, resolve_legacy_instance_method: true
      def viewer = object.context[:viewer]
    end
  end

  before { 2.times { create_post(3) } }

  %i[multiplex multiplex_next].each do |runtime|
    describe "##{runtime}" do
      it "loads the same field together" do
        schema = schema_with(:comments, connection)
        alone = schema.execute(query).to_h
        results = nil
        expect { results = multiplex(schema, runtime, query, query, query) }.to make_sql_queries(3 + 2)
        expect(results).to eq([alone] * 3)
      end

      it "loads apart what may depend on the context" do
        scoped = connection { def self.scope_items(items, context) = items.where(body: context[:body]) }
        bodies = Post.first.comments.pluck(:body).first(2)
        filter = ->(items, context) { items.where(body: context[:body]) }
        [schema_with(:comments, connection, filter: filter), schema_with(:comments, scoped)].each do |schema|
          text = "{ posts(id: #{Post.first.id}) { comments { nodes { body } } } }"
          results = multiplex(schema, runtime, *bodies.map { |body| [text, { body: body }] })
          expect(results.map { |result| result.dig("data", "posts", 0, "comments", "nodes") })
            .to eq(bodies.map { |body| [{ "body" => body }] })
        end
      end

      it "loads together what filter: and scope_items make the same for several contexts" do
        hide = ->(items, context) { context[:admin] ? items : items.where.not(body: Comment.minimum(:body)) }
        scoped = connection { define_singleton_method(:scope_items) { |items, context| hide.call(items, context) } }
        admins = [true, false, true, false, false]
        [schema_with(:comments, connection, filter: hide), schema_with(:comments, scoped)].each do |schema|
          alone = [true, false].to_h { |admin| [admin, schema.execute(query, context: { admin: admin }).to_h] }
          results = nil
          loads = []
          count = ->(event) { loads << event.payload[:field] }
          ActiveSupport::Notifications.subscribed(count, "load.graphql_nested_connections") do
            results = multiplex(schema, runtime, *admins.map { |admin| [query, { admin: admin }] })
          end
          expect(alone[true]).not_to eq(alone[false])
          expect(results).to eq(alone.values_at(*admins))
          expect(loads.size).to eq(2)
        end
      end

      it "loads apart what a filter: only preloads, or makes read-only, for one of the operations" do
        loaded = connection do
          field :changed, "Boolean", resolve_legacy_instance_method: true
          define_method(:changed) { object.association(:notes).loaded? || object.readonly? }
        end
        text = "{ posts { comments { nodes { changed } } } }"
        [->(items) { items.preload(:notes) }, ->(items) { items.includes(:notes) }, lambda(&:readonly)].each do |change|
          filter = ->(items, context) { context[:change] ? change.call(items) : items }
          results = multiplex(schema_with(:comments, loaded, filter: filter), runtime,
                              *[true, false].map { |change| [text, { change: change }] })
          expect(results.map { |result| result["data"]["posts"].flat_map { |post| post["comments"]["nodes"] }.uniq })
            .to eq([[{ "changed" => true }], [{ "changed" => false }]])
        end
      end

      it "gives each operation a connection with its own context" do
        text = "{ posts { comments { viewer nodes { body } } } }"
        results = multiplex(schema_with(:comments, connection), runtime,
                            *%w[ann bob].map { |viewer| [text, { viewer: viewer }] })
        expect(results.map { |result| result["data"]["posts"].map { |post| post["comments"]["viewer"] }.uniq })
          .to eq([["ann"], ["bob"]])
      end

      [{}, { filter: ->(comments, _context) { comments } }].each_with_index do |options, i|
        it "shows a mutation what it changed#{", also with a filter" if i == 1}" do
          schema = schema_with(:comments, connection, **options)
          post_type = schema.query.fields["posts"].type.unwrap
          schema.mutation(Class.new(GraphQL::Schema::Object) do
            graphql_name "Mutation"
            field :add, post_type, resolve_static: true
            define_singleton_method(:add) { |_context| Post.first.tap { |post| post.comments.create!(body: "new") } }
            define_method(:add) { self.class.add(context) }
          end)
          text = "mutation { add { comments { totalCount } } }"
          expect(multiplex(schema, runtime, text, text).map { |result| result.dig("data", "add", "comments") })
            .to eq([{ "totalCount" => 4 }, { "totalCount" => 5 }])
        end
      end

      it "reports an error at each place it happens" do
        schema = schema_with(:comments, connection, null: true)
        cursor = schema.execute("{ posts { comments(first: 1) { pageInfo { endCursor } } } }")
                       .to_h.dig("data", "posts", 0, "comments", "pageInfo", "endCursor")
        field = "comments(first: 1, after: \"#{cursor}\") { nodes { body } }"
        results = multiplex(schema, runtime, "{ posts { #{field} } }", "{ posts {\n a: #{field}\n b: #{field} } }")
        places = results.map { |r| r["errors"].map { |e| [e["path"].last, e["locations"].first["line"]] } }
        expect(places).to eq([[["comments", 1]], [["a", 2], ["b", 3]]])
      end
    end
  end
end
