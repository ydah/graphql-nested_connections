# frozen_string_literal: true

ActiveRecord::Schema.verbose = false
ActiveRecord::Schema.define do
  create_table :posts, force: true do |t|
    t.string :title
  end
  create_table :comments, force: true do |t|
    t.bigint :post_id, null: false
    t.string :body
    t.boolean :spam, null: false, default: false
    t.datetime :created_at, precision: 6, null: false
    t.datetime :edited_at, precision: 6
  end
  add_index :comments, %i[post_id created_at id], order: { created_at: :desc, id: :desc }
end

class Post < ActiveRecord::Base
  has_many :comments
  has_many :clean_comments, -> { where(spam: false) }, class_name: "Comment"
  has_one :pinned_comment, class_name: "Comment"
  has_many :commenters, through: :comments, source: :post
  has_many :attachments, as: :owner, class_name: "Comment"
  has_many :titled_comments, ->(post) { where(body: post.title) }, class_name: "Comment"
end

class Comment < ActiveRecord::Base
  belongs_to :post
end

module Types
  class BaseObject < GraphQL::Schema::Object
    extend GraphQL::NestedConnections::DSL
  end

  class CommentType < BaseObject
    graphql_name "Comment"
    field :body, String
    field :post_id, Integer

    def self.scope_items(items, context)
      context[:hide_spam] ? items.where(spam: false) : items
    end
  end

  class CommentConnection < GraphQL::Types::Relay::BaseConnection
    edge_type(CommentType.edge_type)
    field :total_count, Integer, null: false
  end

  class PostType < BaseObject
    graphql_name "Post"
    field :title, String

    nested_connection :comments, CommentConnection,
                      null: false, association: :comments, order: { created_at: :desc, id: :desc }, max_page_size: 5
    nested_connection :clean_comments, CommentConnection,
                      null: true, order: { created_at: :desc }, default_page_size: 2, max_page_size: 5
    nested_connection :comments_any_cursor, CommentConnection,
                      null: false, association: :comments, order: { created_at: :desc, id: :desc },
                      cursor_scope: :global, max_page_size: 5
    top_n :latest_comments, [CommentType], null: false, association: :comments, order: { created_at: :desc }, limit: 2
  end

  class QueryType < BaseObject
    field :posts, [PostType], null: false, resolve_static: true
    field :post, PostType, resolve_static: true do
      argument :id, ID
    end

    def self.posts(_context) = Post.order(:id).to_a
    def posts = self.class.posts(context)
    def self.post(_context, id:) = Post.find_by(id: id)
    def post(id:) = self.class.post(context, id: id)
  end
end

class AppSchema < GraphQL::Schema
  query Types::QueryType
  use GraphQL::Dataloader
  use GraphQL::Execution::Next
end
