# frozen_string_literal: true

# Compares the gem's strategies with one query per parent, for comments(first: 10) on 100 posts.
#
#   createdb nested_connections_bench
#   bundle exec ruby benchmark/strategies.rb [children per parent ...]   # default: 10 1000 100000
#   DB=mysql bundle exec ruby benchmark/strategies.rb 10 1000            # database nested_connections_bench
#
# INDEX=foreign_key leaves the order columns out of the index. AFTER=0.9 asks one post for the page after 90% of its
# children. Rounds run the strategies interleaved so cache warmth and drift favor none of them.

require "bundler/setup"
require "graphql/nested_connections"

PARENTS = 100
FIRST = 10
ROUNDS = Integer(ENV.fetch("ROUNDS", 30))
WARMUP = 3
AFTER = ENV["AFTER"]&.to_f
MYSQL = ENV["DB"] == "mysql"
INDEX = ENV["INDEX"] == "foreign_key" ? %i[post_id] : %i[post_id created_at id]

ActiveRecord::Base.establish_connection(
  database: "nested_connections_bench",
  **(MYSQL ? { adapter: "mysql2", host: "127.0.0.1", username: "root" } : { adapter: "postgresql" })
)
ActiveRecord::Schema.verbose = false
CONNECTION = ActiveRecord::Base.lease_connection
GEM_STRATEGIES = MYSQL ? %i[window union] : %i[window union lateral]

class Post < ActiveRecord::Base
  has_many :comments
end

class Comment < ActiveRecord::Base
  belongs_to :post
end

class CommentType < GraphQL::Schema::Object
  field :body, String
end

class CommentConnection < GraphQL::Types::Relay::BaseConnection
  edge_type(CommentType.edge_type)
end

class PostType < GraphQL::Schema::Object
  extend GraphQL::NestedConnections::DSL

  graphql_name "Post"
  GEM_STRATEGIES.each do |strategy|
    nested_connection strategy, CommentConnection, null: false, association: :comments, strategy: strategy,
                                                   order: { created_at: :desc, id: :desc }, max_page_size: 50
  end
end

class BenchSchema < GraphQL::Schema
  query(Class.new(GraphQL::Schema::Object) do
    graphql_name "Query"
    field :post, PostType
  end)
end

CONTEXT = GraphQL::Query.new(BenchSchema, "{ __typename }").context

def load_data(children)
  ActiveRecord::Schema.define do
    create_table :posts, force: true do |t|
      t.string :title
    end
    create_table :comments, force: true do |t|
      t.bigint :post_id, null: false
      t.string :body
      t.datetime :created_at, precision: 6, null: false
    end
  end
  Post.insert_all(Array.new(PARENTS) { |i| { title: "p#{i}" } })
  # One child per parent at a time, as an application would insert them: a parent's rows are spread over the table.
  numbers = "WITH RECURSIVE numbers (n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM numbers WHERE n < #{children})"
  time = MYSQL ? "TIMESTAMPADD(SECOND, n, '2026-01-01')" : "TIMESTAMP '2026-01-01' + n * INTERVAL '1 second'"
  select = "SELECT posts.id, 'comment', #{time} FROM numbers CROSS JOIN posts ORDER BY n, posts.id"
  CONNECTION.execute("SET SESSION cte_max_recursion_depth = #{children + 1}") if MYSQL
  insert = "INSERT INTO comments (post_id, body, created_at)"
  CONNECTION.execute(MYSQL ? "#{insert} #{numbers} #{select}" : "#{numbers} #{insert} #{select}")
  CONNECTION.add_index :comments, INDEX, order: { created_at: :desc, id: :desc }.slice(*INDEX)
  CONNECTION.execute(MYSQL ? "ANALYZE TABLE posts, comments" : "VACUUM ANALYZE")
end

def naive_relation(post, cursor)
  relation = post.comments.order(created_at: :desc, id: :desc).limit(FIRST + 1)
  return relation unless cursor

  relation.where("created_at < :at OR (created_at = :at AND id < :id)", at: cursor.created_at, id: cursor.id)
end

def gem_load(strategy, posts, cursor)
  config = PostType.nested_connection_configs[strategy]
  after = cursor && GraphQL::NestedConnections::CursorCodec.encode(CONTEXT, config.target(Post), cursor.post_id, cursor)
  plan = GraphQL::NestedConnections::Planner::Plan.new(first: FIRST, after: after)
  GraphQL::NestedConnections::Loader.call(config, posts, CONTEXT, plan).map { |c| c.nodes.map(&:id) }
end

STRATEGIES = {
  "per-parent" => lambda { |posts, cursor|
    posts.map { |post| naive_relation(post, cursor).to_a.first(FIRST).map(&:id) }
  },
  **GEM_STRATEGIES.to_h { |name| [name.to_s, ->(posts, cursor) { gem_load(name, posts, cursor) }] }
}.freeze

def clock = Process.clock_gettime(Process::CLOCK_MONOTONIC) * 1000

def explain(strategy, posts, cursor)
  sqls = []
  callback = ->(*, payload) { sqls << [payload[:sql], payload[:binds]] unless payload[:name] == "SCHEMA" }
  CONNECTION.unprepared_statement do
    ActiveSupport::Notifications.subscribed(callback, "sql.active_record") { strategy.call(posts.first(1), cursor) }
  end
  CONNECTION.select_values("EXPLAIN #{"(ANALYZE, BUFFERS)" unless MYSQL}#{"ANALYZE" if MYSQL} #{sqls.first.first}")
end

sizes = ARGV.empty? ? [10, 1_000, 100_000] : ARGV.map { |a| Integer(a) }
puts "#{CONNECTION.adapter_name} #{CONNECTION.select_value("SELECT version()")[/[\d.]+/]}, Ruby #{RUBY_VERSION}, " \
     "activerecord #{ActiveRecord.version}, graphql #{GraphQL::VERSION}, #{ROUNDS} rounds, index #{INDEX}"

sizes.each do |children|
  load_data(children)
  posts = Post.order(:id).to_a
  if AFTER
    posts = posts.first(1)
    cursor = posts.first.comments.order(created_at: :desc, id: :desc).offset((children * AFTER).to_i).first!
  end
  expected = STRATEGIES["per-parent"].call(posts, cursor)
  mismatches = Hash.new(0)
  timings = Hash.new { |h, k| h[k] = [] }
  (WARMUP + ROUNDS).times do |round|
    STRATEGIES.each do |name, strategy|
      started = clock
      ids = strategy.call(posts, cursor)
      elapsed = clock - started
      mismatches[name] += 1 unless ids == expected
      timings[name] << elapsed if round >= WARMUP
    end
  end

  puts "\n#{children} children per parent, #{posts.size} parents#{", after #{AFTER}" if AFTER}, " \
       "#{expected.sum(&:size)} rows per round\n\n"
  puts "| strategy | median ms | min ms | max ms | wrong results |"
  puts "|---|---:|---:|---:|---:|"
  timings.each do |name, ms|
    puts format("| %<name>s | %<median>.2f | %<min>.2f | %<max>.2f | %<wrong>d |",
                name: name, median: ms.sort[ms.size / 2], min: ms.min, max: ms.max, wrong: mismatches[name])
  end
  next unless ENV["EXPLAIN"]

  STRATEGIES.each { |name, strategy| puts "\n#{name} (one parent)", explain(strategy, posts, cursor) }
end
