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

  top_one :latest_comment, Types::CommentType,   # or null
    association: :comments,
    order: { created_at: :desc, id: :desc }
end

class AppSchema < GraphQL::Schema
  use GraphQL::Dataloader          # the legacy runtime batches through Dataloader
  use GraphQL::Execution::Next     # optional
end
```

`posts { comments(first: 10) { totalCount edges { node { body } } } }` now runs one query for the posts, one for
all their comment pages, and one for all their counts. A nested connection of `CommentType` would add at most two more
queries, for all comments of all posts together.

In a Rails app, `Types::CommentConnection` can inherit from the generated `Types::BaseConnection` instead. Use it
wherever you would use `Types::CommentType.connection_type`, since a schema cannot have two types of that name. For
fields that this gem does not load, it needs a method, which works for both:

```ruby
def total_count = object.items.size
```

With `use GraphQL::Dataloader::AsyncDataloader` instead of `GraphQL::Dataloader`, the queries of different fields, such
as `comments` and `latest_comments`, run at the same time, each on a database connection of its own. It needs the
`async` gem and `config.active_support.isolation_level = :fiber`.

> [!WARNING]
> With that isolation level, `connected_to(shard: ..., role: ...)` around a GraphQL query has no effect inside it, with
> either dataloader. graphql-ruby resolves fields in fibers of their own, which do not inherit it, so all of the query's
> fields, these included, silently read the default shard. If you switch shards or roles, hand them on:

```ruby
class AppDataloader < GraphQL::Dataloader::AsyncDataloader
  def get_fiber_variables
    super.merge(connection: { role: ApplicationRecord.current_role, shard: ApplicationRecord.current_shard })
  end

  def set_fiber_variables(variables)
    ApplicationRecord.connecting_to(**variables[:connection]) # until this fiber ends
    super(variables.except(:connection))
  end
end
```

Then write `use AppDataloader` in the schema. `ApplicationRecord` stands for the class that has your `connects_to`.

Each loaded child is linked to its parent record, as `post.comments` would, so `comment.post` runs no query (when Rails
knows the inverse association).

### Associations of the nodes

This gem loads the nodes, but not what the fields of a node read from them. A plain `field :author, Types::UserType` on
`Types::CommentType` runs one query for every comment. Let graphql-ruby's dataloader load the authors of all comments
together:

```ruby
class Types::CommentType < Types::BaseObject
  field :author, Types::UserType, dataload: { association: true }  # Execution::Next uses this option

  def author = dataload_association(:author)                       # the legacy runtime calls this method
end
```

### Options

`nested_connection` takes every `field` option and these:

| Option | Default | Meaning |
|---|---|---|
| `association:` | the field name | A `has_many` on the parent model, direct, `as:`, or `through:` other associations, or a `has_and_belongs_to_many`. Its scope applies, except that `order:` replaces the scope's order; a scope with `limit` or `offset` raises `ConfigurationError` |
| `order:` | `{}` | Columns and directions. The primary key is appended when missing, so the order is unique. NULLs come where the database puts them; see [Ordering by a nullable column](#ordering-by-a-nullable-column) |
| `orders:` | none | Several named orders for the client to choose from, in place of `order:`; see [Letting the client choose the order](#letting-the-client-choose-the-order) |
| `filter:` | none | Narrows the children by arguments of your own; see [Filtering by arguments](#filtering-by-arguments) |
| `cursor_scope:` | `:parent` | `:parent` applies an `after` cursor only to the parent it came from and returns an error for the others. `:global` applies it to every parent |
| `counter_cache:` | `false` | `true` takes `totalCount` from the association's counter cache; see [Counting many children](#counting-many-children) |
| `max_count:` | `nil` | `totalCount` counts no further than this number; see [Counting many children](#counting-many-children) |
| `strategy:` | `:auto` | How the page query cuts each parent's page; see [Strategies](#strategies) |
| `max_parents_per_query:` | `1000` | Parents per `IN (...)` list; larger batches run one page query (and one count query) per slice |
| `model:` | the model named like the type | The parent model, used only by `verify!` when the type's GraphQL name differs from the model's name |

`first`, `after`, `last`, and `before` follow graphql-ruby's connection rules: `first` and `last` are capped by
`max_page_size`, omitting both uses `default_page_size` and then `max_page_size` as `first`, and a negative value counts
as 0. Unlike graphql-ruby, a field with
neither `max_page_size` nor `default_page_size` (on the field or the schema) raises `ConfigurationError` instead of
loading every row.

`top_n` takes `filter:` too, and `limit:` instead of page arguments and returns a plain list. `top_one` returns the first
child alone, or `null` for a parent without children. A `has_one :latest_comment, -> { order(created_at: :desc) }` in
place of it would load every comment of all posts when Rails preloads it.

### Letting the client choose the order

```ruby
nested_connection :comments, Types::CommentConnection,
  null: false,
  orders: { newest: { created_at: :desc }, top: { score: :desc, created_at: :desc } },
  max_page_size: 50
```

This adds an argument to the field, `orderBy: PostCommentsOrder = NEWEST`, whose enum has a value for each order. The
first order is the default. A cursor works only with the order it was made for and gives an `Invalid cursor` error with
another, so renaming an order invalidates its cursors. `verify!` checks the columns and indexes of every order.

### Ordering by a nullable column

Children whose column is NULL come where the database puts them, as with `order` in Active Record: PostgreSQL treats
NULL as larger than every value, and MySQL and SQLite as smaller. So `{ published_at: :desc }` starts with the
unpublished children on PostgreSQL and ends with them elsewhere. Say where they come with `:asc_nulls_first`,
`:asc_nulls_last`, `:desc_nulls_first` or `:desc_nulls_last`:

```ruby
order: { published_at: :desc_nulls_last }
```

PostgreSQL needs an index of the same form to stop after the page, for which `verify!` asks:

```ruby
add_index :comments, [:post_id, :published_at, :id], order: { published_at: "DESC NULLS LAST", id: :desc }
```

MySQL and SQLite have no such index. There, a direction that differs from the database's own sorts all children of each
parent. SQLite takes it from version 3.30.

### Filtering by arguments

```ruby
nested_connection :comments, Types::CommentConnection,
  null: false,
  order: { created_at: :desc },
  max_page_size: 50,
  filter: ->(comments, context, author_id: nil) { author_id ? comments.where(author_id: author_id) : comments } do
  argument :author_id, ID, required: false
end
```

`filter:` gets the relation of all parents' children, the query context and the field's own arguments, and returns an
`ActiveRecord::Relation`. It applies to the page and to `totalCount`, before `scope_items`. Fields with the same
arguments still load together. Arguments without a `filter:` raise `ConfigurationError`.

### Values of the through table

An edge knows its parent and its node, so a field of the edge can load the row that links them, such as a member's role
in a team:

```ruby
class Types::MembershipEdge < GraphQL::Types::Relay::BaseEdge
  node_type Types::UserType
  field :role, String, null: false, resolve_batch: true

  # The legacy runtime calls this one.
  def role = dataload_record(Membership, [object.parent.id, object.node.id], find_by: %i[team_id user_id]).role

  # Execution::Next calls this one.
  def self.role(edges, context)
    keys = edges.map { |edge| [edge.parent.id, edge.node.id] }
    context.dataload_all_records(Membership, keys, find_by: %i[team_id user_id]).map(&:role)
  end
end
```

This takes one more query for all edges. With `resolve_legacy_instance_method: true` in place of the class method,
`Execution::Next` would run one per edge. Give the connection type this `edge_type`, and the through table a unique index
on the two columns.

### Counting many children

Unlike a page, `totalCount` takes longer the more children a parent has, because the database counts all of them. If the
association has a [counter cache](https://guides.rubyonrails.org/association_basics.html#options-for-belongs-to-counter-cache),
pass `counter_cache: true` to read that column of the parent instead. The counts then run no query.

Like `post.comments.size`, this returns what the column held when the parent was loaded. The children are still counted
when `filter:` or `scope_items` returns another relation than it was given, and when the parent was loaded without the
column.

Where a number such as "1000+" is enough, pass `max_count: 1000`. `totalCount` is then at most 1000, which means 1000 or
more. Say so in the field's description, because the client cannot tell. With the strategies `:lateral` and `:union`, the
database stops counting there. With 20 parents of 20,000 children each and a limit of 1,000, the median fell from 20 ms to
2.5 ms on PostgreSQL 14 and from 9.6 ms to 1.7 ms on SQLite 3.54. For the children that a `filter:` on a column outside the
index leaves, it fell from 122 ms to 5.4 ms on SQLite, but only from 19 ms to 16 ms on PostgreSQL. With few children, it
does not save anything. With `:window`, which `:auto` chooses without a suitable index and for `through:`, the database
still counts all children.

### Sums and averages

The connection type can have fields for a sum, an average, a minimum or a maximum of all children, such as the average
rating of a product:

```ruby
class Types::ReviewConnection < GraphQL::Types::Relay::BaseConnection
  edge_type(Types::ReviewType.edge_type)
  field :average_rating, Float, resolve_each: true

  # Execution::Next calls this one.
  def self.average_rating(connection, context) = connection.items.average(:rating)

  # The legacy runtime calls this one.
  def average_rating = self.class.average_rating(object, context)
end
```

Each runs one query for all parents and covers the same children as `totalCount`, after `filter:` and `scope_items` and
not only those of the page. If the query selects nothing of the page, the page is not loaded. `sum`, `average`,
`minimum` and `maximum` return what Active Record's methods of these names do: the sum of no children is 0, and the
others are `nil`. `object.items.count(:rating)` counts the children that have a rating, and `object.items.empty?` and
`exists?` tell whether there are children, without a query of their own when the first page is loaded. Because the
methods are the same as for a relation, the type also works for fields that this gem does not load.

### Lists without a parent

graphql-ruby pages a list such as `posts(first: 10)` by OFFSET: its cursors say how many rows came before. A row that is
added between two pages then makes the next page repeat one, a deleted row makes it skip one, and the database reads all
rows before the page. One line in the schema pages every relation by the values of its order instead, with the same
cursors as the nested connections:

```ruby
class AppSchema < GraphQL::Schema
  connections.add(ActiveRecord::Relation, GraphQL::NestedConnections::KeysetConnection)
end

class Types::QueryType < Types::BaseObject
  field :posts, Types::PostType.connection_type, null: false, max_page_size: 50

  def posts = Post.where(published: true).order(created_at: :desc)
end
```

For one field only, leave out that line and return `GraphQL::NestedConnections::KeysetConnection.new(relation)`.

With an index on the order, `created_at DESC, id DESC` here, a page of 20 after 200,000 rows took 1.2 ms on PostgreSQL
instead of 7.7 ms. The first page took the same time as before.

- The order has to consist of columns of the relation's own table, which a client's cursor must be able to hold (see
  [Limitations](#limitations)). An SQL expression, a column of a joined table, and a `limit` or `offset` raise
  `ConfigurationError`. The primary key is appended when missing. A relation without an order is paged by it.
- A join that returns a row several times needs `distinct`, because a cursor names a row and not its copies.
- A cursor from another order, or from before you added the line, is an `Invalid cursor`.
- `totalCount` needs no method in the connection type. It runs a `COUNT`, unless the query selects it after the nodes and
  the first page has all of them.
- The first page of an association that is loaded already, for example with `includes`, comes from its rows without a
  query. This does not work for an order with a text column or a text primary key, because the database may sort texts
  differently than Ruby. Such an association, and any page after a cursor, takes a query for every parent. Use
  `nested_connection` for it.

To keep OFFSET for a field whose order this gem cannot page by, return
`GraphQL::Pagination::ActiveRecordRelationConnection.new(relation)` from it.

### Strategies

| `strategy:` | Page query | Databases |
|---|---|---|
| `:window` | Ranks every child of the parents with `ROW_NUMBER()`, then cuts | all |
| `:lateral` | One `LIMIT` per parent in a `LATERAL` join | PostgreSQL |
| `:union` | One `LIMIT` per parent, joined with `UNION ALL` | all |
| `:auto` | `:lateral` on PostgreSQL and `:union` on MySQL and SQLite when an index starts with the foreign key; `:window` otherwise, and for `through:` | all |

A `LIMIT` per parent stops after the page when an index holds the foreign key followed by the order columns, however
many children a parent has. With 100 parents of 1,000 children each, the median was 17 ms for `:lateral` against
505 ms for `:window` on PostgreSQL 14, and 32 ms for `:union` against 119 ms on MySQL 8.4. With 10 children each,
`:lateral` and `:window` took about the same time. On SQLite 3.54, `:union` took 6.3 ms against 68 ms with 1,000
children each, and 6.4 ms against 5.0 ms with 10 each. `strategy: :window` can save a little on MySQL and SQLite for an
association whose parents all have few children. See [docs/benchmarks.md](docs/benchmarks.md).

For `through:`, `strategy: :union` pays off when parents have thousands of children and an index of the child table
starts with the order columns. The database can then read the children in order and stop once it has a page. With 20
parents of 20,000 children each, a page took 6 ms against 255 ms for `:window` on PostgreSQL 14, 12 ms against 940 ms on
MySQL 8.4, and 75 ms against 281 ms on SQLite 3.54. Measure it with your data before you use it on PostgreSQL. When a
parent's children all came last in the order, PostgreSQL read most of the index first and took 799 ms against 21 ms with
1,000 children each. This is why `:auto` stays with `:window`.

`:auto` and `verify!` count a partial index only when the association's own scope has conditions on the columns that the
index's condition names. If `filter:` or `scope_items` adds those conditions instead, pass `strategy: :lateral`
or `:union`.

### Authorization

The generated fields set `scope: false`, because graphql-ruby's scope extension would call `scope_items` on the
returned connection object. Instead, the node type's `scope_items` is applied to the relation before the SQL is
built, so it filters both the page and the count. It must return an `ActiveRecord::Relation`. Each node's
`authorized?` still runs as usual.

### Operations that share a dataloader

The operations of a `multiplex` share a dataloader, and load the same field with the same arguments together: ten
queries for the comments of a post each take one page query, not ten. A `filter:` or `scope_items` runs for each
operation with its own context, and only the operations for which it gives the same SQL load together. So two viewers
never get each other's children, and fifty operations of one viewer, or of admins and others, take a query per kind and
not fifty. A mutation loads apart, because it has to see its own changes.

[graphql-transport](https://github.com/ydah/graphql-transport) shares one in a batch (`max_batch_size:`), and between
the subscribers of an event with `shared_dataloader: true`. With the latter, the scope of the association, of those that
it or a `filter:` preloads, and the model's `default_scope` must not depend on the viewer, for example through
`Current.user`.

With `broadcast: true`, graphql-ruby sends one result to all subscribers with the same query. A field with a `filter:` or
`scope_items` is not `broadcastable` unless you say so, also with `default_broadcastable: true`, so that each subscriber
gets the children that it may see. If yours do not depend on the viewer, pass `broadcastable: true` to the field.

### Checking the configuration

Associations are reflected on first use, since Zeitwerk may load types before models. To catch mistakes at boot or
in a test, call:

```ruby
GraphQL::NestedConnections.verify!(AppSchema)
```

It raises `GraphQL::NestedConnections::ConfigurationError` for a schema without `use GraphQL::Dataloader` (unless it uses
`GraphQL::Execution::Next`), a missing association, an association that is not a
`has_many`, a scope that takes the parent as an argument, a missing order column, a `filter:` whose keywords do not fit
the arguments of the field, or a field with no page size. It warns when the child table has no index on the foreign key followed by the order columns, in the
order's directions or all of them reversed (for `through:`, when the through table has none on its foreign key), such as:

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

### Type checking

The gem ships RBS signatures of its public API. In a Steepfile, `library "graphql-nested_connections"`
loads them. Classes of graphql-ruby are untyped in them.

## Supported versions

| Dependency | Versions |
|---|---|
| Ruby | 3.3, 3.4, 4.0, 4.1 |
| graphql | >= 2.6.2, < 3 |
| activerecord | 7.2.2 or later, 8.0, 8.1 |
| PostgreSQL | versions in upstream support |
| MySQL | 8.0 and later (CI runs 8.4) |
| SQLite | 3.25 and later |

MariaDB is not supported.

## Limitations

- An association with `disable_joins: true`, or that goes through one, raises `ConfigurationError`. So does `having` in
  the scope of an association that goes through more than one other.
- A child linked to the same parent by several rows of the through table appears once in the page and in `totalCount`,
  as if the association were `distinct`.
- For `through:` one association, a scope with a condition on the other of the two tables has to name it in a Hash, as in
  `where(taggings: { hidden: false })`, or with `references(:taggings)` if the condition is a string.
- The columns of `order:` cannot be binary, single-precision floats, JSON, arrays, ranges, `hstore`, `money`, or MySQL's
  `ENUM` and `SET`, which raise `ConfigurationError`. An `enum` of Active Record on an integer or string column is fine.
- A MySQL `TIME` in `order:` has to be a time of day. The mysql2 gem cannot read `25:00:00` and drops the sign of
  `-01:00:00`.
- Active Record drops the host part of an `inet` such as `10.0.0.1/8`, so paging by such a column can repeat or skip
  rows. Addresses without a netmask are fine. Paging past the time `24:00:00` on PostgreSQL is an `Invalid cursor`.
- For `through:`, the page query reads every child of the loaded parents before cutting each page, so it slows down with
  the number of children per parent. [`strategy: :union`](#strategies) can avoid that.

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
