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
