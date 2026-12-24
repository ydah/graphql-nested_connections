# frozen_string_literal: true

module SchemaBuilder
  def schema_with(name = :comments, type = Types::CommentConnection, max_page_size: 10,
                  order: { created_at: :desc, id: :desc }, parent: Post, **options, &block)
    options = options.merge(order: order)
    post_type = Class.new(Types::BaseObject) do
      graphql_name parent.name
      if options.key?(:limit)
        top_n(name, type, null: false, **options, &block)
      else
        nested_connection(name, type, null: false, **options, &block)
      end
    end
    query_type = Class.new(Types::BaseObject) do
      graphql_name "Query"
      field :posts, [post_type], null: false, resolve_static: true do
        argument :id, GraphQL::Types::ID, required: false
      end
      load = ->(id) { (id ? parent.where(id: id) : parent.order(*parent.primary_key)).to_a }
      define_singleton_method(:posts) { |_context, id: nil| load.call(id) }
      define_method(:posts) { |id: nil| load.call(id) }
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
