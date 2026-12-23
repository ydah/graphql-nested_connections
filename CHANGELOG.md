## [Unreleased]

### Fixed

- An association scope or `scope_items` with `order` no longer breaks `totalCount` on PostgreSQL and MySQL
- An association scope or `scope_items` with `limit` or `offset` raises `ConfigurationError` instead of silently dropping other parents' children
- Scopes with `select`, `distinct`, or `eager_load` load full records without duplicates, and `includes` and `preload` are honored

## [0.1.0] - 2026-12-20

- Initial release
