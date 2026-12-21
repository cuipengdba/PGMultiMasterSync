# Changelog

[中文](CHANGELOG.md)

## v0.1.0 · Local capture preview

- Added doctor, init and status, including composite primary keys and trigger health checks.
- Record local DML atomically with business transactions. Block primary-key changes and TRUNCATE.
- Added Linux amd64 packaging and PostgreSQL 18 tests. For testing only. No remote sync or automatic pruning.
