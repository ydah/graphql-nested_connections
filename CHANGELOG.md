## [Unreleased]

## [0.1.0] - 2026-12-20

- Add `nested_connection`, which loads a `has_many` connection for every parent in the list with one window-function
  query for the pages and, only when `totalCount` is selected, one `GROUP BY` query for the counts.
- Add `top_n`, a list field of each parent's first N children, loaded the same way.
- Support both `GraphQL::Execution::Next` (`resolve_batch:`) and the legacy runtime (`GraphQL::Dataloader`).
- Page forward with `first` / `after`. Cursors carry the parent's key and are rejected for other parents unless
  `cursor_scope: :global`.
- Apply the node type's `scope_items` to the SQL, so authorization scopes filter both the page and the count.
- Add `GraphQL::NestedConnections.verify!(schema)` to check every field's configuration at boot or in a test.
- Instrument each batch as `load.graphql_nested_connections`.
