# frozen_string_literal: true

require "graphql/nested_connections"

# So that the weekly run against the development version of Rails names what a later one removes.
ActiveRecord.deprecator.behavior = :raise

# PART=2/4 runs the second of four parts, which can run at the same time. The random cases take most of the time and are
# spread over all parts. The first part has everything else too.
PART, PARTS = ENV.fetch("PART", "1/1").split("/").map { |number| Integer(number) }

database = "nested_connections_test#{PART if PART > 1}"
DB_CONFIGS = {
  "sqlite3" => { adapter: "sqlite3", database: ":memory:" },
  "postgresql" => { adapter: "postgresql", database: database },
  "mysql" => { adapter: "mysql2", host: ENV.fetch("MYSQL_HOST", "127.0.0.1"), username: "root", database: database }
}.freeze
db_config = DB_CONFIGS.fetch(ENV.fetch("DB", "sqlite3"))
ActiveRecord::Tasks::DatabaseTasks.create(db_config) if PART > 1 && db_config[:adapter] != "sqlite3"
ActiveRecord::Base.establish_connection(db_config)

# The strategies the database under test supports; the last one is what :auto picks for an indexed has_many.
STRATEGIES = { "sqlite3" => %i[window union], "postgresql" => %i[window union lateral], "mysql" => %i[window union] }
             .fetch(ENV.fetch("DB", "sqlite3"))

Dir[File.join(__dir__, "support/**/*.rb")].each { |f| require f }

RSpec.configure do |config|
  # Enable flags like --only-failures and --next-failure
  config.example_status_persistence_file_path = ".rspec_status"

  config.pattern = "**/differential_spec.rb" if PART > 1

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
