# frozen_string_literal: true

# Compares the three ways to load comments(first: 10) for 100 posts on PostgreSQL:
# one query per parent, the window-function query this gem runs, and a LATERAL join (v0.2 candidate).
#
#   createdb nested_connections_bench
#   bundle exec ruby benchmark/strategies.rb [children per parent ...]   # default: 10 1000 100000
#
# Rounds run the strategies interleaved so cache warmth and drift favor none of them.

require "bundler/setup"
require "graphql/nested_connections"

PARENTS = 100
FIRST = 10
ROUNDS = Integer(ENV.fetch("ROUNDS", 30))
WARMUP = 3

ActiveRecord::Base.establish_connection(adapter: "postgresql",
                                        database: ENV.fetch("BENCH_DB",
                                                            "nested_connections_bench"))
ActiveRecord::Schema.verbose = false
CONNECTION = ActiveRecord::Base.lease_connection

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
  nested_connection :comments, CommentConnection, null: false, order: { created_at: :desc, id: :desc },
                                                  max_page_size: 50
end

class BenchSchema < GraphQL::Schema
  query(Class.new(GraphQL::Schema::Object) do
    graphql_name "Query"
    field :post, PostType
  end)
end

CONFIG = PostType.nested_connection_configs[:comments]
CONTEXT = GraphQL::Query.new(BenchSchema, "{ __typename }").context
PLAN = GraphQL::NestedConnections::Planner::Plan.new(first: FIRST, after: nil, total_count: false)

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
  CONNECTION.execute("INSERT INTO posts (title) SELECT 'p' || i FROM generate_series(1, #{PARENTS}) i")
  CONNECTION.execute(<<~SQL)
    INSERT INTO comments (post_id, body, created_at)
    SELECT p, 'c' || n, TIMESTAMP '2026-01-01' + n * INTERVAL '1 second'
    FROM generate_series(1, #{PARENTS}) p, generate_series(1, #{children}) n
  SQL
  CONNECTION.add_index :comments, %i[post_id created_at id], order: { created_at: :desc, id: :desc }
  CONNECTION.execute("VACUUM ANALYZE posts")
  CONNECTION.execute("VACUUM ANALYZE comments")
end

def lateral_sql(ids)
  <<~SQL
    SELECT c.* FROM unnest(ARRAY[#{ids.join(",")}]::bigint[]) WITH ORDINALITY AS parent(id, ord)
    CROSS JOIN LATERAL (
      SELECT comments.* FROM comments
      WHERE comments.post_id = parent.id
      ORDER BY comments.created_at DESC, comments.id DESC
      LIMIT #{FIRST + 1}
    ) c
    ORDER BY parent.ord
  SQL
end

def naive_relation(post) = post.comments.order(created_at: :desc, id: :desc).limit(FIRST + 1)

STRATEGIES = {
  "per-parent" => ->(posts) { posts.map { |post| naive_relation(post).to_a.first(FIRST).map(&:id) } },
  "window" => lambda { |posts|
    GraphQL::NestedConnections::Loader.call(CONFIG, posts, CONTEXT, PLAN).map do |c|
      c.nodes.map(&:id)
    end
  },
  "lateral" => lambda do |posts|
    result = CONNECTION.select_all(lateral_sql(posts.map(&:id)))
    records = result.map { |row| Comment.instantiate(row, result.column_types) }
    pages = records.group_by(&:post_id)
    posts.map { |post| pages.fetch(post.id, []).first(FIRST).map(&:id) }
  end
}.freeze

def explain(sql) = CONNECTION.select_values("EXPLAIN (ANALYZE, BUFFERS) #{sql}")

def median(values) = values.sort[values.size / 2]

sizes = ARGV.empty? ? [10, 1_000, 100_000] : ARGV.map { |a| Integer(a) }
puts "PostgreSQL: #{CONNECTION.select_value("SHOW server_version")}, " \
     "shared_buffers=#{CONNECTION.select_value("SHOW shared_buffers")}, " \
     "work_mem=#{CONNECTION.select_value("SHOW work_mem")}"
puts "Ruby #{RUBY_VERSION}, activerecord #{ActiveRecord.version}, graphql #{GraphQL::VERSION}, rounds #{ROUNDS}"

sizes.each do |children|
  started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
  load_data(children)
  loaded = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
  posts = Post.order(:id).to_a
  expected = STRATEGIES["per-parent"].call(posts)
  mismatches = Hash.new(0)
  timings = Hash.new { |h, k| h[k] = [] }
  (WARMUP + ROUNDS).times do |round|
    STRATEGIES.each do |name, strategy|
      t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      ids = strategy.call(posts)
      elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0
      mismatches[name] += 1 unless ids == expected
      timings[name] << (elapsed * 1000) if round >= WARMUP
    end
  end

  puts "\n## #{children} children per parent (#{PARENTS * children} comments, loaded in #{loaded.round(1)} s)"
  puts "| strategy | median ms | min ms | max ms | wrong results |"
  puts "|---|---:|---:|---:|---:|"
  timings.each do |name, ms|
    puts format("| %<name>s | %<median>.2f | %<min>.2f | %<max>.2f | %<wrong>d |",
                name: name, median: median(ms), min: ms.min, max: ms.max, wrong: mismatches[name])
  end

  window_sql = GraphQL::NestedConnections::Query.page(
    Comment.where(post_id: posts.map(&:id)), CONFIG.target(Post), FIRST, nil
  ).to_sql
  { "per-parent (one of #{PARENTS})" => naive_relation(posts.first).to_sql,
    "window" => window_sql, "lateral" => lateral_sql(posts.map(&:id)) }.each do |name, sql|
    puts "\n<details><summary>EXPLAIN (ANALYZE, BUFFERS): #{name}</summary>\n\n```"
    puts explain(sql)
    puts "```\n\n</details>"
  end
end
