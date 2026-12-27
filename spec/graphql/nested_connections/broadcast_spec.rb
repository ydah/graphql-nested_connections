# frozen_string_literal: true

RSpec.describe "nested connections in a subscription that is broadcast" do
  def broadcastable?(options, selection = "comments { nodes { body } }", scoped: false)
    comment_type = Class.new(GraphQL::Schema::Object) do
      graphql_name "Comment"
      field :body, String
      define_singleton_method(:scope_items) { |items, context| items.where(body: context[:body]) } if scoped
    end
    post_type = Class.new(GraphQL::Schema::Object) do
      extend GraphQL::NestedConnections::DSL

      graphql_name "Post"
      nested_connection :comments, comment_type.connection_type, null: false, max_page_size: 5, **options
      top_n :latest, [comment_type], association: :comments, limit: 1, **options
    end
    schema = Class.new(GraphQL::Schema) do
      query(Class.new(GraphQL::Schema::Object) { graphql_name("Query") && field(:id, "ID") })
      subscription(Class.new(GraphQL::Schema::Object) { graphql_name("Subscription") && field(:post, post_type) })
      use GraphQL::Subscriptions, broadcast: true, default_broadcastable: true
    end
    schema.subscriptions.broadcastable?("subscription { post { #{selection} } }")
  end

  filter = ->(items, context) { items.where(body: context[:body]) }

  ["comments { nodes { body } }", "latest { body }"].each do |field|
    it "gives each subscriber a result of its own when the children depend on the viewer, in #{field}" do
      expect(broadcastable?({}, field)).to be(true)
      expect(broadcastable?({ filter: filter }, field)).to be(false)
      expect(broadcastable?({}, field, scoped: true)).to be(false)
    end

    it "shares one result if the field says so, in #{field}" do
      expect(broadcastable?({ filter: filter, broadcastable: true }, field)).to be(true)
      expect(broadcastable?({ broadcastable: false }, field)).to be(false)
    end
  end
end
