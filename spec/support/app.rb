# frozen_string_literal: true

ActiveRecord::Schema.verbose = false
ActiveRecord::Schema.define do
  create_table :posts, force: true do |t|
    t.string :title
    t.integer :counted_comments_count
  end
  create_table :comments, force: true do |t|
    t.bigint :post_id, null: false
    t.bigint :reviewed_post_id
    t.string :body
    t.boolean :spam, null: false, default: false
    t.datetime :created_at, precision: 6, null: false
    t.datetime :edited_at, precision: 6
  end
  add_index :comments, %i[post_id created_at id], order: { created_at: :desc, id: :desc }
  create_table :alerts, force: true do |t|
    t.bigint :post_id
    t.integer :level, null: false
    t.datetime :closed_at
  end
  # MySQL has no partial indexes and ignores the condition.
  add_index :alerts, %i[post_id level id], where: "closed_at IS NULL"
  create_table :tags, force: true do |t|
    t.string :name, null: false
    t.integer :weight
  end
  create_table :taggings, force: true do |t|
    t.references :post, null: false
    t.bigint :tag_id, null: false
    t.boolean :hidden, null: false, default: false
  end
  create_table :posts_tags, id: false, force: true do |t|
    t.bigint :post_id, null: false
    t.bigint :tag_id, null: false
  end
  create_table :notes, force: true do |t|
    t.references :owner, polymorphic: true, null: false
    t.integer :rank, null: false
    t.integer :score
  end
  create_table :links, force: true do |t|
    t.bigint :post_id, null: false
    t.references :subject, polymorphic: true, null: false
  end
  create_table :shops, primary_key: %i[region number], force: true do |t|
    t.string :region, null: false, limit: 10
    t.integer :number, null: false
  end
  create_table :sales, primary_key: %i[region number], force: true do |t|
    t.string :region, null: false, limit: 10
    t.integer :number, null: false
    t.integer :shop_number
    t.bigint :post_id
    t.integer :amount, null: false
  end
  add_index :sales, %i[region shop_number amount number]
  create_table :listings, force: true do |t|
    t.string :region, null: false, limit: 10
    t.integer :shop_number, null: false
    t.integer :sale_number, null: false
  end
  create_table :refunds, force: true do |t|
    t.string :region, null: false, limit: 10
    t.integer :sale_number, null: false
  end
  create_table :days, primary_key: %i[region day], force: true do |t|
    t.string :region, null: false, limit: 10
    t.date :day, null: false
  end
  create_table :visits, force: true do |t|
    t.string :region, null: false, limit: 10
    t.date :day, null: false
  end
  create_table :animals, force: true do |t|
    t.string :type
  end
  create_table :toys, force: true do |t|
    t.references :animal, null: false
    t.string :type
    t.boolean :hidden, null: false, default: false
    t.integer :status, null: false, default: 0
    t.integer :price, null: false, default: 0
    t.time :opens_at, precision: 6
    t.string :name, null: false, default: ""
    t.text :settings
    t.text :secret
    t.binary :digest, limit: 32, null: false, default: ""
    t.float :weight, limit: 53
    t.json :parts
    t.integer :sizes, array: true if t.respond_to?(:int4range)
  end
  create_table :order, force: true do |t|
    t.string :record_type, null: false
    t.string :record_id, null: false
  end
  add_index :order, %i[record_id record_type]
end

ActiveRecord::Encryption.configure(primary_key: "p" * 32, deterministic_key: "d" * 32, key_derivation_salt: "s" * 32)

class Post < ActiveRecord::Base
  has_many :comments
  has_many :clean_comments, -> { where(spam: false) }, class_name: "Comment"
  has_one :pinned_comment, class_name: "Comment"
  has_many :notes, as: :owner
  has_many :taggings
  has_many :visible_taggings, -> { where(hidden: false).order(:id) }, class_name: "Tagging"
  has_many :tags, through: :taggings
  has_many :visible_a_tags, -> { where("tags.name < 'n'") }, through: :visible_taggings, source: :tag
  has_many :shown_tags, -> { where(taggings: { hidden: false }) }, through: :taggings, source: :tag
  has_many :early_tags, -> { where("taggings.tag_id < tags.id + 1 AND tags.name < 'n'").references(:taggings) },
           through: :taggings, source: :tag
  has_many :a_taggings, -> { includes(:tag).where(tags: { name: "a".."h" }) }, class_name: "Tagging"
  has_many :a_tags, through: :a_taggings, source: :tag
  has_many :comment_notes, through: :comments, source: :notes
  has_many :top_comment_notes, -> { where(comments: { spam: false }).where(rank: 1..4) }, through: :comments,
                                                                                          source: :notes
  has_many :tag_notes, through: :tags, source: :notes
  has_many :low_tag_notes, -> { where(rank: ..3) }, through: :visible_a_tags, source: :notes
  has_many :tag_posts, through: :tags, source: :posts
  has_many :tag_comments, through: :tags, source: :clean_comments
  has_and_belongs_to_many :labels, class_name: "Tag", join_table: :posts_tags, association_foreign_key: :tag_id
  has_many :label_notes, through: :labels, source: :notes
  has_many :links
  has_many :linked_posts, through: :links, source: :subject, source_type: "Post"
  has_many :links_here, as: :subject, class_name: "Link"
  has_many :linking_posts, through: :links_here, source: :post
  has_many :counted_comments, class_name: "Comment", counter_cache: :counted_comments_count
  has_many :alerts
  has_many :open_alerts, -> { where(closed_at: nil) }, class_name: "Alert"
  has_many :titled_comments, ->(post) { where(body: post.title) }, class_name: "Comment"
end

class Alert < ActiveRecord::Base
end

class Comment < ActiveRecord::Base
  belongs_to :post
  has_many :notes, as: :owner
  has_many :siblings, through: :post, source: :comments
end

class Tag < ActiveRecord::Base
  has_many :notes, as: :owner
  has_many :taggings
  has_many :posts, through: :taggings
  has_many :clean_comments, through: :posts
end

class Tagging < ActiveRecord::Base
  belongs_to :post
  belongs_to :tag
end

# The join table of Post.labels.
class Labeling < ActiveRecord::Base
  self.table_name = "posts_tags"
end

class Note < ActiveRecord::Base
  belongs_to :owner, polymorphic: true
end

class Link < ActiveRecord::Base
  belongs_to :post
  belongs_to :subject, polymorphic: true
end

class Shop < ActiveRecord::Base
  self.primary_key = %i[region number]
  has_many :sales, foreign_key: %i[region shop_number]
  has_many :distinct_sales, -> { distinct }, class_name: "Sale", foreign_key: %i[region shop_number]
  has_many :posts, through: :sales
  has_many :refunds, through: :sales
  has_many :listings, foreign_key: %i[region shop_number]
  has_many :listed_sales, through: :listings, source: :sale
end

class Sale < ActiveRecord::Base
  self.primary_key = %i[region number]
  belongs_to :post
  has_many :refunds, foreign_key: %i[region sale_number]
end

class Listing < ActiveRecord::Base
  belongs_to :sale, foreign_key: %i[region sale_number]
end

class Refund < ActiveRecord::Base
end

class Day < ActiveRecord::Base
  self.primary_key = %i[region day]
  has_many :visits, foreign_key: %i[region day]
end

class Visit < ActiveRecord::Base
end

class CentsType < ActiveRecord::Type::Value
  def cast(dollars) = dollars && Float(dollars)
  def serialize(dollars) = dollars && (dollars * 100).round
  def deserialize(cents) = cents && (Integer(cents) / 100.0)
end

class Animal < ActiveRecord::Base
  has_many :toys, foreign_key: :animal_id
  has_many :balls, foreign_key: :animal_id
  has_many :order_lines, as: :record
end

class Dog < Animal
end

class Cat < Animal
  has_many :toys, -> { where(hidden: false) }, foreign_key: :animal_id
end

class Toy < ActiveRecord::Base
  enum :status, { draft: 0, sold: 1 }
  attribute :price, CentsType.new
  serialize :settings, coder: YAML
  encrypts :secret
  normalizes :name, with: ->(name) { name.strip.downcase }
end

class Ball < Toy
end

class OrderLine < ActiveRecord::Base
  self.table_name = "order"
  belongs_to :record, polymorphic: true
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

  # Any model's record, for the associations whose children are not comments.
  class RecordType < BaseObject
    graphql_name "Record"
    field :id, ID, null: false
  end

  class RecordConnection < GraphQL::Types::Relay::BaseConnection
    edge_type(RecordType.edge_type)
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
    top_one :latest_comment, CommentType, association: :comments, order: { created_at: :desc }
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
