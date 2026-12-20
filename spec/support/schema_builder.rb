# frozen_string_literal: true

module SchemaBuilder
  def schema_with(name = :comments, type = Types::CommentConnection, max_page_size: 10,
                  order: { created_at: :desc, id: :desc }, **options)
    options = options.merge(order: order)
    post_type = Class.new(Types::BaseObject) do
      graphql_name "Post"
      if options.key?(:limit)
        top_n(name, type, null: false, **options)
      else
        nested_connection(name, type, null: false, **options)
      end
    end
    query_type = Class.new(Types::BaseObject) do
      graphql_name "Query"
      field :posts, [post_type], null: false, resolve_static: true
      define_singleton_method(:posts) { |_context| Post.order(:id).to_a }
      define_method(:posts) { Post.order(:id).to_a }
    end
    Class.new(GraphQL::Schema) do
      query query_type
      use GraphQL::Dataloader
      use GraphQL::Execution::Next
      default_max_page_size max_page_size
    end
  end
end

RSpec.configure { |config| config.include SchemaBuilder }
