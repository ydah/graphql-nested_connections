# GraphQL::NestedConnections

Load a connection nested inside a list, such as each post's latest comments, with two SQL queries whatever the
number of parents: one window-function query for every parent's page, and one `GROUP BY` query for `totalCount`,
issued only when `totalCount` is selected.

It works on both graphql-ruby runtimes. On `GraphQL::Execution::Next` the field resolves with `resolve_batch:`; on
the legacy runtime it batches through `GraphQL::Dataloader`. Both return the same JSON with the same queries.

## Installation

```bash
bundle add graphql-nested_connections
```

## Usage

Extend your base object with the DSL and declare the field:

```ruby
class Types::BaseObject < GraphQL::Schema::Object
  extend GraphQL::NestedConnections::DSL
end

class Types::CommentConnection < GraphQL::Types::Relay::BaseConnection
  edge_type(Types::CommentType.edge_type)
  field :total_count, Integer, null: false
end

class Types::PostType < Types::BaseObject
  nested_connection :comments, Types::CommentConnection,
    null: false,
    association: :comments,
    order: { created_at: :desc, id: :desc },
    max_page_size: 50

  top_n :latest_comments, [Types::CommentType],
    null: false,
    association: :comments,
    order: { created_at: :desc, id: :desc },
    limit: 3
end

class AppSchema < GraphQL::Schema
  use GraphQL::Dataloader          # the legacy runtime batches through Dataloader
  use GraphQL::Execution::Next     # optional: Execution::Next calls the batch method directly
end
```

`posts { comments(first: 10) { totalCount edges { node { body } } } }` now runs one query for the posts, one for
all their comment pages, and one for all their counts.

### Options

`nested_connection` takes every `field` option and these:

| Option | Default | Meaning |
|---|---|---|
| `association:` | the field name | A `has_many` on the parent model, direct, `as:`, or `through:` one other association. Its scope applies, except that `order:` replaces the scope's order; a scope with `limit` or `offset` raises `ConfigurationError` |
| `order:` | `{}` | Columns and directions. The primary key is appended when missing, so the order is unique. Every column must be `NOT NULL` |
| `cursor_scope:` | `:parent` | `:parent` applies an `after` cursor only to the parent it came from and returns an error for the others. `:global` applies it to every parent |
| `max_parents_per_query:` | `1000` | Parents per `IN (...)` list; larger batches run one page query (and one count query) per slice |
| `model:` | the model named like the type | The parent model, used only by `verify!` when the type's GraphQL name differs from the model's name |

`first`, `after`, `last`, and `before` follow graphql-ruby's connection rules: `first` and `last` are capped by
`max_page_size`, omitting both uses `default_page_size` and then `max_page_size` as `first`, and a negative value counts
as 0. Unlike graphql-ruby, a field with
neither `max_page_size` nor `default_page_size` (on the field or the schema) raises `ConfigurationError` instead of
loading every row.

`top_n` takes `limit:` instead of page arguments and returns a plain list.

### Authorization

The generated fields set `scope: false`, because graphql-ruby's scope extension would call `scope_items` on the
returned connection object. Instead, the node type's `scope_items` is applied to the relation before the SQL is
built, so it filters both the page and the count. It must return an `ActiveRecord::Relation`. Each node's
`authorized?` still runs as usual.

### Checking the configuration

Associations are reflected on first use, since Zeitwerk may load types before models. To catch mistakes at boot or
in a test, call:

```ruby
GraphQL::NestedConnections.verify!(AppSchema)
```

It raises `GraphQL::NestedConnections::ConfigurationError` for a missing association, an association that is not a
`has_many`, a scope that takes the parent as an argument, a nullable or missing order column, or a field with
no page size. It warns when the child table has no index on the foreign key followed by the order columns (for
`through:`, when the through table has none on its foreign key), such as:

```ruby
add_index :comments, [:post_id, :created_at, :id], order: { created_at: :desc, id: :desc }
```

### Instrumentation

Each batch emits `load.graphql_nested_connections` through `ActiveSupport::Notifications`, with `field`
(`"Post.comments"`), `parents`, `rows`, `strategy`, and `count_query` (whether the count ran in the batch).

## Supported versions

| Dependency | Versions |
|---|---|
| Ruby | 3.3, 3.4, 4.0 |
| graphql | >= 2.6, < 3 |
| activerecord | 7.2, 8.0, 8.1 |
| PostgreSQL | versions in upstream support |
| MySQL | 8.0 and later (CI runs 8.4) |
| SQLite | 3.25 and later |

MariaDB is not supported.

## Limitations in 0.1

- `has_many :through` works through one association. Going through another `:through` association, and
  `disable_joins: true`, raise `ConfigurationError`.
- A child linked to the same parent by several rows of the through table appears once in the page and in `totalCount`,
  as if the association were `distinct`.
- Single-column primary keys only.
- The page query always uses a window function, which reads every child of the loaded parents before cutting each
  page. With thousands of children per parent it is no faster than one query per parent, and much slower beyond
  that: on PostgreSQL 14, 100 parents with 100,000 children each took 42 s against 25 ms for a `LATERAL` join. A
  `LATERAL` strategy is planned for 0.2; see [docs/benchmarks.md](docs/benchmarks.md).

## Development

```bash
bin/setup
bundle exec rake                                  # specs on SQLite and RuboCop
DB=postgresql bundle exec rspec                   # needs a nested_connections_test database
docker compose up -d mysql && DB=mysql bundle exec rspec
BUNDLE_GEMFILE=gemfiles/activerecord_7.2.gemfile bundle exec rspec
```

Set `SEED` to replay a differential-test run, and `UPDATE_SQL_FIXTURES=1` to record the expected SQL for a
database.

## License

The gem is available as open source under the terms of the [MIT License](https://opensource.org/licenses/MIT).
