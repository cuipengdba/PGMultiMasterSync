# Changelog

[中文](CHANGELOG.md)

## v0.2.0 · Bidirectional preview

- Added one-use invitations, empty-database bootstrap, stable identifiers and direct synchronization.
- Added receipt deduplication, dependency waits, tombstones, conflict quarantine and a polling service.
- Added lost acknowledgement, reordered commit and three-instance recovery tests. No pgactive transport or distributed conflict resolution yet.
- Back up the test database and repeat init under the original deployment role to upgrade from v0.1.0. Do not modify upgraded metadata using an old CLI.

## v0.1.0 · Local capture preview

- Added doctor, init and status, including composite primary keys and trigger health checks.
- Record local DML atomically with business transactions. Block primary-key changes and TRUNCATE.
- Added Linux amd64 packaging and PostgreSQL 18 tests. For testing only. No remote sync or automatic pruning.
