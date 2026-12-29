## [Unreleased]

### Added

- `connections.add(ActiveRecord::Relation, GraphQL::NestedConnections::KeysetConnection)` pages lists without a parent, such as `Query.posts`, by the values of their order instead of by OFFSET, so that rows added or deleted between two pages are neither repeated nor skipped
- `top_one :latest_comment, Types::CommentType, association: :comments, order: { created_at: :desc }` returns the first child of each parent, in one query for all parents
- A `filter:` that does not take the children and the context raises a `ConfigurationError` when the field is defined
- RBS signatures of the public API, with which Steep finds a misspelled strategy or direction
- `object.items.average(:rating)` in a connection type, and `sum`, `minimum` and `maximum`, run one query for all parents. They raised `NoMethodError`
- `object.items.empty?` and `exists?` in a connection type. `blank?` was always `false`
- `max_count: 1000` lets the database stop counting for `totalCount` after 1,000 children of a parent
- `counter_cache: true` takes `totalCount` from the association's counter cache
- `last` and `before`
- `order:` and `orders:` take nullable columns, which raised `ConfigurationError`
- `:desc_nulls_last` and the like in `order:` and `orders:` say where the children without a value come
- `filter:` narrows the children by arguments that the field defines in a block. The block used to be ignored
- `orders:` adds an `orderBy` argument with which the client chooses one of several named orders
- `has_and_belongs_to_many`, and `has_many :through` associations that go through others
- Scopes of a `has_many :through` with conditions on the through table, such as `where(taggings: { hidden: false })`
- `has_many :through` (including `source_type:`) and polymorphic `has_many ... as:` associations
- Composite primary and foreign keys
- `NestedConnections/UnbatchedConnection`, a RuboCop cop that finds connection fields that run a query for every parent. It accepts fields that load through `GraphQL::Dataloader`, graphql-batch or batch-loader
- `strategy:`, with `:lateral` (PostgreSQL) and `:union` running one `LIMIT` per parent. The default, `:auto`, uses them when an index starts with the foreign key

### Changed

- Needs Active Record 7.2.2. With 7.2.0 and 7.2.1, some hundred parents with composite keys raised `SystemStackError`
- `verify!` finds a method that was left in the type and takes the place of the field's, such as `def latest_comments = object.comments.limit(3)` after `top_n :latest_comments`, which ran a query for every parent. It also suggests the name of a misspelled association or column
- `verify!` finds a `nested_connection` with the type of a child in place of its connection type, and says what is wrong with a `top_one` that has a connection type
- `top_n` reads no more than `limit:` rows per parent; it read one more to know whether there are others, which a list does not tell
- The operations of a `multiplex` load a field together, also with a `filter:` or `scope_items` if these give the same SQL for them. Five operations that select the comments and their `totalCount` run 2 queries for them instead of 10. 50 operations for one post, half of them of an admin who sees more, take 18 ms instead of 30 on SQLite. A `filter:` costs a single operation 0.05 ms more
- `verify!` finds a schema without `use GraphQL::Dataloader`, in which every query of these fields failed on the legacy runtime
- Loading a page makes 20% fewer objects. 20 children for each of 100 parents, with `nodes { id body }`, take 27 ms instead of 32 ms on SQLite
- `verify!` finds a `filter:` that does not take an argument of the field, or that requires one that a query may leave out. The latter failed only in the queries that left it out
- `verify!` finds a list type given to `nested_connection` and a connection type given to `top_n`
- Wrong values of `limit:`, `filter:`, `max_parents_per_query:` and an empty `orders:` raise `ConfigurationError` when the field is defined. They passed `verify!` and failed in a query
- `strategy: :union` lets the database stop early for a `has_many :through` as well. With 20 parents of 20,000 children each and an index on the order, a page takes 6 ms instead of 277 ms on PostgreSQL, and 12 ms instead of 520 ms on MySQL. On SQLite, which does not stop early, it takes 75 ms instead of 53 ms
- The legacy runtime no longer keeps one fiber waiting per parent. `nodes { id }` for 10,000 parents adds 171 MB of memory instead of 634 MB
- `strategy: :union`, the default on MySQL and SQLite, writes the SQL of a page once instead of once per parent. A page of 10 for 500 parents with 10 children each takes 36 ms instead of 56 ms on SQLite
- With `GraphQL::Dataloader::AsyncDataloader`, `Execution::Next` runs the queries of different fields at the same time, as the legacy runtime did
- `Execution::Next` loads a field that is in several places of the query at once, and coerces its arguments once instead of twice
- SQLite runs one `LIMIT` per parent (`strategy: :union`) when an index starts with the foreign key. It read all children of the loaded parents, and took 379 ms instead of 1.2 ms for 5 parents with 100,000 children each
- Selecting only `totalCount` no longer loads a page, and `totalCount` is not queried for parents whose children all fit on the page
- Loaded children are linked to their parent record through the inverse association
- The legacy runtime reads the arguments and the selection of a field once instead of once per parent
- A page after or before a cursor starts reading at the cursor on PostgreSQL and SQLite instead of filtering out every earlier row, also when many rows have the cursor's value in the first column of the order, or the order mixes directions

### Fixed

- With `broadcast: true, default_broadcastable: true`, a subscription that selects a field with a `filter:` or `scope_items` sent the children of one viewer to all subscribers. Such a field is now `broadcastable` only if it says so
- Every field raised a `NoMethodError` with the development version of Rails 8.2, which no longer has two methods of Active Record that the gem used, and one that it uses gave a deprecation warning
- `object.items.count { ... }` in a connection type raises an `ArgumentError`. It ignored the block and returned the number of all children
- `object.items.count(:rating)` in a connection type counted the children without a rating too
- A connection type that inherits its `edge_type` from another connection type failed in every query
- A query that selects only fields of the application from the connection, and nothing of the page, no longer loads the page unless such a field reads it
- A `filter:` that takes the arguments as a Hash, such as `->(children, context, arguments)`, gets an empty one from a query without arguments. The query failed
- With `Execution::Next`, an error such as `Cursor belongs to another parent` is reported for every alias of a field, each with its own path and location. Only the last alias with the same arguments was reported, at the location of the first
- `order:` refuses `ENUM` and `SET` columns of MySQL with a `ConfigurationError`. MySQL sorts them by position but compares them with a cursor by their text, so pages repeated or skipped rows
- Parents loaded without their primary key, as with `Post.select(:title)`, raise `ConfigurationError`. They looked like parents without children
- `order: :created_at` raises a `ConfigurationError` that shows the form it takes, in place of a `NoMethodError`
- With a `fiber_limit` on `GraphQL::Dataloader`, the legacy runtime loads all parents at once. It loaded no more of them per query than the limit allows fibers, so 200 parents with a limit of 5 took 501 queries for three fields instead of 4
- The gem needs graphql 2.6.2. In older ones, `Execution::Next` raises `NoMethodError` in place of an error such as `Invalid cursor`
- `strategy: :auto` no longer relies on a partial index whose condition the association does not have. It read the whole child table once per parent
- `verify!` warns when an index has the order's columns but not its directions
- `nested_connection` takes a connection type whose name does not end in `Connection`. The field had no `first` and `after`
- A connection type whose `total_count` returns `object.items.size` or `object.items.count` works for nested connections too. It raised `NoMethodError`
- Records have the attribute types of their model. `encrypts` columns came back as ciphertext, enums as numbers, and `serialize` columns as text, on PostgreSQL and with activerecord 8.1
- Parents of several models or STI classes behind one GraphQL type each get the children of their own association. They got the children of the first parent's
- Children of an STI subclass load with `:lateral` and `:union`, which raised a SQL error
- Paging by a column with a custom type, a `serialize` column or an enum no longer skips or repeats rows. Neither does a `time` with a fraction of a second, or a `normalizes` column with rows from before it was declared
- A foreign key whose type differs from the parent's key, such as a polymorphic id that is a string, matches its parent
- Tables named like a SQL keyword or with a schema work with `:window`
- Paging past an infinite number or time on PostgreSQL, past `NaN` on PostgreSQL, and past an infinite number on SQLite
- `order:` with a JSON, array, range, `hstore` or `money` column raises `ConfigurationError`. Paging by one repeated or skipped rows, or raised a SQL error
- A cursor that a client has altered, such as one with a number in place of a time, too large a number or a NUL character, is an `Invalid cursor` instead of an exception
- A `limit` in the scope of a through association is ignored, as Active Record does, and `readonly` and `strict_loading` are kept
- `nested_connection` and `top_n` work on interfaces with `Execution::Next`
- An empty `after` counts as no cursor, as in graphql-ruby, instead of returning `Invalid cursor`
- An association scope or `scope_items` with `order` no longer breaks `totalCount` on PostgreSQL and MySQL
- An association scope or `scope_items` with `limit` or `offset` raises `ConfigurationError` instead of silently dropping other parents' children
- A cursor of a parent whose key is a date or time no longer raises `Cursor belongs to another parent`
- Scopes with `select`, `distinct`, or `eager_load` load full records without duplicates, and `includes` and `preload` are honored

## [0.1.0] - 2026-12-20

- Initial release
