# frozen_string_literal: true

require "graphql/nested_connections/rubocop"
require "rubocop/rspec/support"

RSpec.describe RuboCop::Cop::NestedConnections::UnbatchedConnection, :config do
  include RuboCop::RSpec::ExpectOffense

  let(:ruby_version) { 3.3 }
  let(:message) { described_class::MSG }

  it "flags a connection that graphql-ruby reads from the object" do
    expect_offense(<<~RUBY)
      class PostType < BaseObject
        field :comments, Types::CommentType.connection_type, null: false
        ^^^^^ #{message}
        field :replies, Types::ReplyConnection, method: :all_replies
        ^^^^^ #{message}
        field "likes", type: Types::LikeType.connection_type
        ^^^^^ #{message}
        field :tags, [Types::TagType], connection: true
        ^^^^^ #{message}
        field :views, null: false do
        ^^^^^ #{message}
          description "Who saw it"
          type Types::ViewType.connection_type
          argument :query, String
        end
        field :shares, Types::ShareType.connection_type do
        ^^^^^ #{message}
        end
      end
    RUBY
  end

  it "flags a resolver method that queries from the object" do
    expect_offense(<<~RUBY)
      class PostType < BaseObject
        field :comments, Types::CommentType.connection_type
        ^^^^^ #{message}
        field :replies, Types::ReplyType.connection_type, resolver_method: :load_replies
        ^^^^^ #{message}

        def comments = @object.comments.order(:id)

        def load_replies
          Reply.where(post_id: object.id)
        end
      end
    RUBY
  end

  it "flags a field that a batched method of the same name does not resolve" do
    expect_offense(<<~RUBY)
      class PostType < BaseObject
        field :comments, Types::CommentType.connection_type, method: :all_comments
        ^^^^^ #{message}
        def comments = dataload(Sources::Comments, object.id)

        class Draft < BaseObject
          field :comments, Types::CommentType.connection_type
          ^^^^^ #{message}
        end
      end
    RUBY
  end

  it "flags a batch that is not one of a loader" do
    expect_offense(<<~RUBY)
      class PostType < BaseObject
        field :comments, Types::CommentType.connection_type
        ^^^^^ #{message}
        def comments = object.comments.batch(20)
      end
    RUBY
  end

  it "accepts fields that are batched, resolved elsewhere or not connections" do
    expect_no_offenses(<<~RUBY)
      class PostType < BaseObject
        nested_connection :comments, Types::CommentType.connection_type
        field :replies, Types::ReplyType.connection_type, resolve_batch: true
        field :likes, Types::LikeType.connection_type, resolver: Resolvers::Likes
        field :shares, Types::ShareType.connection_type
        field :title, String
        field :latest, Types::CommentConnection, connection: false
        field :links, resolver: Resolvers::Links
        field(:summary) { type String }
        field :name
        field(*args)

        def shares = dataload(Sources::Shares, object.id)

        field :tags, Types::TagType.connection_type do
          argument :query, String
        end
        private def tags(query:) = Loaders::ForeignKey.for(Tag, :post_id).load(object.id)

        with_options null: false do
          field :votes, Types::VoteType.connection_type
        end
        def votes = dataload_association(:votes)

        field :views, Types::ViewType.connection_type, resolver_method: RESOLVER

        field :drafts, Types::PostType.connection_type
        def drafts
          return unless object.author?

          BatchLoader::GraphQL.for(object.id).batch(default_value: []) do |ids, loader|
            Post.draft.where(author_id: ids).group_by(&:author_id).each { |id, posts| loader.call(id, posts) }
          end
        end
      end

      class QueryType < BaseObject
        field :posts, Types::PostType.connection_type

        def posts = Post.all
      end

      PageType = Class.new(BaseObject) do
        with_options null: false do
          field :votes, Types::VoteType.connection_type
        end
        def votes = dataload_association(:votes)
      end

      form.field :comments, Types::CommentType.connection_type
    RUBY
  end
end
