# GraphQL::NestedConnections

Load a connection nested inside a list, such as each post's latest comments, with at most two SQL queries whatever the
number of parents: one query for every parent's page, and one `GROUP BY` query for `totalCount`. Neither runs when the
GraphQL query does not need it: the count runs only when `totalCount` is selected and some parent has more children
than the page holds, and selecting `totalCount` alone loads no page.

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

Each loaded child is linked to its parent record, as `post.comments` would, so `comment.post` runs no query (when Rails
knows the inverse association).

### Options

`nested_connection` takes every `field` option and these:

| Option | Default | Meaning |
|---|---|---|
| `association:` | the field name | A `has_many` on the parent model, direct, `as:`, or `through:` one other association. Its scope applies, except that `order:` replaces the scope's order; a scope with `limit` or `offset` raises `ConfigurationError` |
| `order:` | `{}` | Columns and directions. The primary key is appended when missing, so the order is unique. Every column must be `NOT NULL` |
| `cursor_scope:` | `:parent` | `:parent` applies an `after` cursor only to the parent it came from and returns an error for the others. `:global` applies it to every parent |
| `strategy:` | `:auto` | How the page query cuts each parent's page; see [Strategies](#strategies) |
| `max_parents_per_query:` | `1000` | Parents per `IN (...)` list; larger batches run one page query (and one count query) per slice |
| `model:` | the model named like the type | The parent model, used only by `verify!` when the type's GraphQL name differs from the model's name |

`first`, `after`, `last`, and `before` follow graphql-ruby's connection rules: `first` and `last` are capped by
`max_page_size`, omitting both uses `default_page_size` and then `max_page_size` as `first`, and a negative value counts
as 0. Unlike graphql-ruby, a field with
neither `max_page_size` nor `default_page_size` (on the field or the schema) raises `ConfigurationError` instead of
loading every row.

`top_n` takes `limit:` instead of page arguments and returns a plain list.

### Strategies

| `strategy:` | Page query | Databases |
|---|---|---|
| `:window` | Ranks every child of the parents with `ROW_NUMBER()`, then cuts | all |
| `:lateral` | One `LIMIT` per parent in a `LATERAL` join | PostgreSQL |
| `:union` | One `LIMIT` per parent, joined with `UNION ALL` | PostgreSQL, MySQL |
| `:auto` | `:lateral` on PostgreSQL and `:union` on MySQL when an index starts with the foreign key; `:window` otherwise, on SQLite, and for `through:` | all |

A `LIMIT` per parent stops after the page when an index holds the foreign key followed by the order columns, however
many children a parent has. With 100 parents of 1,000 children each, the median was 17 ms for `:lateral` against
505 ms for `:window` on PostgreSQL 14, and 32 ms for `:union` against 119 ms on MySQL 8.4. With 10 children each,
`:lateral` and `:window` took about the same time, and `:union` took 0.2 ms more per parent than `:window`. Choose
`strategy: :window` on MySQL for an association whose parents all have few children. See
[docs/benchmarks.md](docs/benchmarks.md).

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

### Finding unbatched connections with RuboCop

Add the cop to `.rubocop.yml`:

```yaml
require:
  - graphql/nested_connections/rubocop
```

`NestedConnections/UnbatchedConnection` flags a connection `field` that graphql-ruby reads from `object`, or whose
resolver method queries from `object` without a dataloader. It looks at one class body at a time, so it also flags a
field whose resolver method is inherited or comes from a module.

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

## Limitations

- `has_many :through` works through one association. Going through another `:through` association, and
  `disable_joins: true`, raise `ConfigurationError`.
- A child linked to the same parent by several rows of the through table appears once in the page and in `totalCount`,
  as if the association were `distinct`.
- For `through:`, a scope with a condition on the other of the two tables has to name it in a Hash, as in
  `where(taggings: { hidden: false })`, or with `references(:taggings)` if the condition is a string.
- The columns of `order:` cannot be binary or single-precision floats, which raise `ConfigurationError`. Paging does
  not work past an infinite number on SQLite, or past a row whose stored value differs from what `normalizes` makes of
  it.
- On SQLite, and for `through:`, the page query reads every child of the loaded parents before cutting each page, so
  it slows down with the number of children per parent.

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
