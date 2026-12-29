# frozen_string_literal: true

# Pages through children ordered by a column of each type, whose values have to survive the way through a cursor.
RSpec.describe "Column types of the order" do
  # SQL literals, separated by bars.
  types = {
    "sqlite3" => {
      "integer" => "1 | -5 | 9223372036854775807",
      "real" => "0.1 | 0.30000000000000004 | 1e300 | 9e999 | -9e999",
      "decimal(10,2)" => "1.1 | 2 | -3.25",
      "text" => "'' | 'a' | 'A' | 'é' | '10' | '9'",
      "boolean" => "0 | 1",
      "text COLLATE NOCASE" => "'a' | 'A' | 'b'",
      "date" => "'2024-01-01' | '0044-01-01'",
      "datetime(6)" => "'2024-01-01 00:00:00.123456' | '2024-01-01 00:00:00' | '2024-01-01 00:00:00.000001'"
    },
    "postgresql" => {
      "bigint" => "9223372036854775807 | -9223372036854775808 | 9007199254740993",
      "numeric" => "'NaN' | -1.5 | 99999999999999999999.123456789 | 0.1 | 0.10",
      "boolean" => "true | false",
      "double precision" => "'NaN' | '-Infinity' | 'Infinity' | 0.1 | 0.30000000000000004 | -0.0 | 0 | 1e300",
      "text" => "'' | 'a' | 'A' | 'é' | 'e' | '10' | '9'",
      "char(3)" => "'a' | 'ab' | 'b'",
      "date" => "'2024-02-29' | '-infinity' | 'infinity' | '0044-03-15 BC'",
      "timestamp" => "'2024-01-01 00:00:00.123456' | '2024-01-01 00:00:00.123457' | 'infinity'",
      "timestamptz" => "'2024-01-01 00:00:00.123456+09' | '2023-12-31 15:00:00.123456+00' | '-infinity'",
      "time" => "'00:00' | '23:59:59.999999' | '12:00:00.000001'",
      "interval" => "'1 day' | '24 hours' | '1 mon'",
      "uuid" => "'a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11' | '00000000-0000-0000-0000-000000000000'",
      "inet" => "'10.0.0.1' | '10.0.0.0/8' | '::1'",
      "bit(3)" => "B'101' | B'001'",
      "macaddr" => "'08:00:2b:01:02:03' | '00:00:00:00:00:01'",
      "typed_mood" => "'sad' | 'ok' | 'happy' | 'Not sure'",
      "typed_score" => "3 | 20 | 100"
    },
    "mysql" => {
      "tinyint" => "-3 | 5 | 7",
      "tinyint(1)" => "0 | 1",
      "bigint unsigned" => "0 | 18446744073709551615 | 9007199254740993",
      "decimal(30,10)" => "1.1 | 12345678901234567890.0123456789 | -2",
      "double" => "0.1 | 0.30000000000000004 | 1e300 | -0.0",
      "varchar(20)" => "'' | 'a' | 'A' | 'é' | 'e' | 'a ' | 'ß' | 'ss'",
      "char(5)" => "'a' | 'b'",
      "varchar(21) COLLATE utf8mb4_bin" => "'a' | 'A' | 'a '",
      "text" => "'a' | 'B'",
      "date" => "'2024-01-01' | '1000-01-01'",
      "datetime" => "'2024-01-01 00:00:00' | '2024-01-01 00:00:01'",
      "datetime(6)" => "'2024-01-01 00:00:00.123456' | '2024-01-01 00:00:00.123457'",
      "timestamp(6)" => "'2024-01-01 00:00:00.123456' | '2024-01-01 00:00:01'",
      "time" => "'12:00:00' | '00:00:00' | '23:59:59'",
      "time(6)" => "'12:00:00.000001' | '12:00:00'",
      "year" => "1999 | 2024"
    }
  }.fetch(ENV.fetch("DB", "sqlite3")).transform_values { |literals| literals.split(" | ") }
  refused = {
    "sqlite3" => ["blob"], "postgresql" => ["real", "bytea", "jsonb", "integer[]"],
    "mysql" => ["float", "enum('z','a','m')", "set('z','a')", "bit(1)", "json"]
  }.fetch(ENV.fetch("DB", "sqlite3"))
  names = [*types.keys, *refused].each_with_index.to_h { |type, i| [type, "c#{i}"] }

  before(:context) do
    if ENV["DB"] == "postgresql"
      ActiveRecord::Base.lease_connection.execute(<<~SQL)
        DROP TABLE IF EXISTS typed_rows;
        DROP TYPE IF EXISTS typed_mood;
        DROP DOMAIN IF EXISTS typed_score;
        CREATE TYPE typed_mood AS ENUM ('sad', 'ok', 'happy', 'Not sure');
        CREATE DOMAIN typed_score AS integer CHECK (VALUE > 0);
      SQL
    end
    ActiveRecord::Base.lease_connection.create_table(:typed_rows, force: true) do |t|
      t.bigint :post_id, null: false
      names.each { |type, name| t.column name, "#{type} NULL" }
    end
  end

  after(:context) { ActiveRecord::Base.lease_connection.drop_table(:typed_rows) }

  before do
    stub_const("TypedRow", Class.new(ActiveRecord::Base))
    Post.has_many :typed_rows
  end

  # Every third row repeats a value, and every seventh has none.
  def insert(post, name, literals)
    values = Array.new(20) { |i| "(#{post.id}, #{(i % 7).zero? ? "NULL" : literals[(i * 5 / 3) % literals.size]})" }
    ActiveRecord::Base.lease_connection.execute("INSERT INTO typed_rows (post_id, #{name}) VALUES #{values.join(", ")}")
  end

  # The pages from one end to the other, following the cursors.
  def pages(schema, size, cursor, more)
    query = "query($cursor: String) { posts { typedRows(#{size}: 3, #{cursor}: $cursor) " \
            "{ nodes { id } pageInfo { startCursor endCursor hasNextPage hasPreviousPage } } } }"
    ids = []
    info = { more => true }
    while info[more] && ids.size < 10
      variables = { "cursor" => info[cursor == "after" ? "endCursor" : "startCursor"] }
      result = schema.execute_next(query, variables: variables).to_h
      raise result["errors"].first["message"] if result["errors"]

      nodes, info = result["data"]["posts"][0]["typedRows"].values_at("nodes", "pageInfo")
      ids << nodes.map { |node| node["id"].to_i }
    end
    ids
  end

  refused.each do |type|
    it "refuses #{type}" do
      create_post(0)
      schema = schema_with(:typed_rows, Types::RecordConnection, order: { names.fetch(type) => :asc })
      expect { schema.execute_next("{ posts { typedRows(first: 1) { nodes { id } } } }") }
        .to raise_error(GraphQL::NestedConnections::ConfigurationError, /a cursor cannot hold the exact value/)
    end
  end

  types.each do |type, literals|
    it "pages by #{type}" do
      split_at_random(1)
      name = names.fetch(type)
      insert(post = create_post(0), name, literals)
      STRATEGIES.product(%i[asc desc]) do |strategy, direction|
        schema = schema_with(:typed_rows, Types::RecordConnection, order: { name => direction }, strategy: strategy)
        expected = TypedRow.where(post_id: post.id).order(name => direction, id: direction).ids
        expect(pages(schema, "first", "after", "hasNextPage").flatten).to eq(expected), "#{strategy} #{direction} first"
        expect(pages(schema, "last", "before", "hasPreviousPage").reverse.flatten)
          .to eq(expected), "#{strategy} #{direction} last"
      end
    end
  end
end
