# frozen_string_literal: true

require "graphql/nested_connections"

# So that the weekly run against the development version of Rails names what a later one removes.
ActiveRecord.deprecator.behavior = :raise

DB_CONFIGS = {
  "sqlite3" => { adapter: "sqlite3", database: ":memory:" },
  "postgresql" => { adapter: "postgresql", database: "nested_connections_test" },
  "mysql" => { adapter: "mysql2", host: ENV.fetch("MYSQL_HOST", "127.0.0.1"),
               username: "root", database: "nested_connections_test" }
}.freeze
ActiveRecord::Base.establish_connection(DB_CONFIGS.fetch(ENV.fetch("DB", "sqlite3")))

# The strategies the database under test supports; the last one is what :auto picks for an indexed has_many.
STRATEGIES = { "sqlite3" => %i[window union], "postgresql" => %i[window union lateral], "mysql" => %i[window union] }
             .fetch(ENV.fetch("DB", "sqlite3"))

Dir[File.join(__dir__, "support/**/*.rb")].each { |f| require f }

RSpec.configure do |config|
  # Enable flags like --only-failures and --next-failure
  config.example_status_persistence_file_path = ".rspec_status"

  # Disable RSpec exposing methods globally on `Module` and `main`
  config.disable_monkey_patching!

  config.expect_with :rspec do |c|
    c.syntax = :expect
  end

  config.around do |example|
    # Queries on other connections do not see what a transaction wrote. The example cleans up after itself.
    next example.run if example.metadata[:committed]

    ActiveRecord::Base.transaction do
      example.run
      raise ActiveRecord::Rollback
    end
  end
end
