# frozen_string_literal: true

RSpec::Matchers.define :make_sql_queries do |expected|
  supports_block_expectations
  match do |block|
    @count = 0
    callback = ->(*, payload) { @count += 1 unless %w[SCHEMA TRANSACTION].include?(payload[:name]) }
    ActiveSupport::Notifications.subscribed(callback, "sql.active_record", &block)
    @count == expected
  end
  failure_message { "expected #{expected} SQL queries, got #{@count}" }
end

def capture_sql(&)
  sqls = []
  callback = ->(*, payload) { sqls << payload[:sql] unless %w[SCHEMA TRANSACTION].include?(payload[:name]) }
  ActiveSupport::Notifications.subscribed(callback, "sql.active_record", &)
  sqls
end

# The rows after a cursor are read in one query or in parts, by whether an index has the order. Both have to give the
# same rows, so this takes either at random, whatever indexes there are.
def split_at_random(seed)
  random = Random.new(seed)
  allow_any_instance_of(GraphQL::NestedConnections::OrderedTable)
    .to receive(:ordered_index?) { random.rand < 0.5 }
end
