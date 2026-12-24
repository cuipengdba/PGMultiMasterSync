# Changelog

[中文](CHANGELOG.md)

## Unreleased

- [Recheck replication settings before commit](docs/acceptance/native.md#提交前刷新订阅). Export and receive roll back the local transaction if they detect pgactive in the business database or a built-in subscription targeting a registered table. The monitor omits backlog estimates for affected directions.

- Check the [acknowledged history before applying each page](docs/en/RECOVERY.md#paged-delivery-and-concurrent-retries). Another worker's later acknowledgment can no longer cause a sender to skip its own remaining pages.

- Add a [three-writer catch-up test](docs/en/CAPACITY.md#catch-up-with-writes) with per-direction delivery checks, writes during recovery, timing and archive sizes.

- Record the batch count and receipt digest for new retirements. The controller stops on identical losses and supports [read-only verification](docs/en/MEMBERSHIP.md#retired-writer-history). [Defer retirement](docs/en/UPGRADE.md) while rollback to an older controller is required.

- Pause both directions when survivors disagree on [retirement](docs/en/MEMBERSHIP.md#retired-writer-history) or the retired writer's history. The [monitor](docs/en/MONITOR.md#monitor-after-retirement) now compares both copies and `status` reports `membership_ok`.

- The [T11 rehearsal](docs/en/POWER.md#check-the-paused-transaction) checks that C is still paused in the same transaction, verifies archives against each writer after recovery and rejects duplicate directions.

- Added [`pgmms archive --verify --db @a`](docs/en/ARCHIVE.md#verify-an-archive-without-writes) for read-only checks before recovery. The report distinguishes missing database packets, missing files and receipt mismatches.

- Fixed false healthy reports for damaged packets and reordered receipts. [Read-only checks](docs/en/MONITOR.md#check-local-packets) now report `invalid_packets` separately from missing packets.

- Receivers can [export individual transactions](docs/en/SYNC.md#export-a-multi-party-or-multi-row-conflict) for multi-party and multi-row conflicts. Fixed a bug that allowed export or resolution with incorrect event IDs in a receipt.

- [T11](docs/en/POWER.md#interrupting-recovery-a-second-time) now tests an unwritable archive, a nearly full volume and a second receiver crash during replay. The single-cut lab command remains available.

- [T12](docs/acceptance/native.md#t12-over-tcp) can start two disposable PostgreSQL instances on separate hosts and check identity, native replay, registration refusal and catch-up from a third host.

- [Archive capacity checks](docs/en/ARCHIVE.md) now detect inode pressure even when free bytes are plentiful. The controller checks projected usage before writing and the monitor exports inode metrics.

- [Replication checks](docs/en/README.md) now detect built-in PostgreSQL subscriptions on registered tables. Sync pauses for the affected database and the monitor reports `native-replication`.

- The [managed upgrade rehearsal](docs/en/UPGRADE.md) now accepts v0.8.0 and v0.9.0 packages, checks all six directions by member ID and verifies that rollback preserves an update, delete and insert in one transaction.

- [Duplicate delivery](docs/acceptance/replay.md) now rechecks the stored transaction and local receipt. A damaged body, missing receipt or change in event order rolls back the receive transaction.

- The [managed controller](docs/en/MEMBERSHIP.md) now reports an unrecorded relay detach separately from ordinary disconnection or an unverified slot state.

- [`pgmms join --verify`](docs/en/SYNC.md#verify-a-join) compares membership and redemption records after a lost join reply without requiring another invitation.

- [Join](docs/en/SYNC.md) holds the destination's installation lock from the empty database check through commit. Concurrent attempts with separate invitations can no longer allocate two members for that destination.

- [Join preflight](docs/en/SYNC.md#preflight-a-new-member) checks both databases before redemption to avoid allocating a member when the target lacks required privileges. Run `pgmms join --check` separately to diagnose setup issues.

- [Monitoring](docs/en/MONITOR.md) checks shared batch history at unequal positions to distinguish a fork after a stale restore from ordinary lag.
- Check page checksums before the first relay start. A verified bad page in an unstarted, unpinned candidate triggers [quarantine and replacement within the same generation](docs/en/README.md#page-checks-before-the-first-relay-start).
- `pgmms doctor` now reports missing permissions for schema creation, schema access, table locking and trigger installation. See [registration permissions](docs/en/README.md#check-registration-permissions).

## v0.9.0 · Deployment and recovery preview

- Add a [read-only monitor](docs/en/MONITOR.md) for directional backlog, conflicts and archive capacity, with JSON, Prometheus rules and a systemd timer.
- Retry direct connections per pair. Verify managed relay identity at startup and wait briefly for slots to recover. Publish [outage and reconnect measurements](docs/en/CAPACITY.md).
- Add `pgmms archive --space` and pause new archive writes at 95% usage. Block synchronization on conflicting histories after restoring an old backup. Hide connection details on connection failures.
- Document [managed upgrades and rollback](docs/en/UPGRADE.md), [physical recovery](docs/en/BACKUP.md) and the [combined fault rehearsal](docs/acceptance/compound.md). Unsigned preview for isolated tests. The 72-hour run is still in progress.

## v0.8.0 · Baseline and history recovery preview

- Recover missing packet bodies from peers or complete origin events, preserving local conflict and waiting states.
- Save agreed baselines and check row versions and tombstones in primary-key hash buckets.
- Use `run --baseline` to reconstruct verifiable ordinary transactions, archive before retry and retain concurrent edits on conflict.
- [Upgrade all members](docs/en/RECOVERY.md) to record original event positions. For isolated testing only. The 72-hour test is still pending.

## v0.7.0 · Offline schema migration preview

- [Coordinator migrations](docs/en/MIGRATIONS.md) support nullable additions, renames and lossless widening. Returning peers seal old writes and translate by stable column ID.
- Stage or withdraw narrowing, column retirement and NOT NULL proposals. Preserve the original columns, shadow values and blocked transactions. Destructive cutover is unavailable.
- Isolate local column differences while independent transactions continue. Use the audited export to recover held packets.
- Repeat `init` on every existing database before use. Unsigned experimental build. The 72-hour test remains outstanding.

## v0.6.0 · Managed membership preview

- [Managed groups](docs/en/MEMBERSHIP.md) pin the controller, physical endpoint and relay generation. Stale generations and copied databases fail the transfer checks.
- After verified WAL loss, the controller checks business histories and records maintenance before detaching an affected relay. The detach and receipt commit together. An unexplained removal blocks rebuilding.
- `managed.sh retire` permanently excludes a non-founder. The survivors exchange changes directly. Upgrade each database with `init` and use `bind` for an existing managed group.
- Unsigned single-controller preview for isolated labs. Cross-controller consensus, credential revocation, offline schema changes and the continuous 72-hour run remain outstanding.

## v0.5.0 · Archive and recovery preview

- Set `PGMMS_ARCHIVE` to [archive packets before delivery](docs/en/ARCHIVE.md). Backfill sealed history with `pgmms archive --db @a`. Sync can restore missing packets while preserving each database's local receipt and conflict state.
- Fixed joins renumbering transactions when history is incomplete. Local status now reports receipt installation, continuity and missing packets.
- [Three-VM trials](docs/acceptance/archive.md) covered lost remote tails, archive outages, removed WAL, interrupted relay rebuilds and recovery of all six directions.
- Verify and back up existing groups and repeat registration on every node. Baseline recovery without evidence remains pending. Unsigned preview for isolated labs.

## v0.4.0 · Conflict resolution preview

- Added [`conflicts` and `resolve`](docs/en/SYNC.md#manual-decisions). Listings omit row values. Exports and decisions leave an audit record. Receivers verify the original branches and the current row.
- Fixed stale updates overwriting local changes after field reversions or key reuse. Column history and whole-row decisions protect against late writes. See the [three-VM results](docs/acceptance/conflicts.md).
- Retry a missing publish acknowledgement once on the same relay. The development soak timed out in round 15. A retry recovered the missing transactions. The 72-hour gate remains open.
- Unsigned lab preview. Pause writes, synchronize, back up and repeat `init` across the group before resuming. Mixed versions are unsupported.

## v0.3.0 · Three-writer preview

- One Linux controller manages three dedicated relay instances and six directions. Install pgactive 2.1.10 separately.
- Retry unconfirmed publications, back off during short apply delays and use retained business records for recovery after confirmed WAL removal.
- [Three-VM recovery](docs/en/README.md#three-writer-recovery) covered 10,000 inserts, two updates and two deletes during a business outage. Isolated labs only. The 72-hour test, membership recovery and schema migrations remain open.

## v0.2.0 · Bidirectional preview

- Added one-use invitations, empty-database bootstrap, stable identifiers and direct synchronization.
- Added receipt deduplication, dependency waits, tombstones, conflict quarantine and a polling service.
- Added lost acknowledgement, reordered commit and three-instance recovery tests. No pgactive transport or distributed conflict resolution yet.
- Back up the test database and repeat init under the original deployment role to upgrade from v0.1.0. Do not modify upgraded metadata using an old CLI.

## v0.1.0 · Local capture preview

- Added doctor, init and status, including composite primary keys and trigger health checks.
- Record local DML atomically with business transactions. Block primary-key changes and TRUNCATE.
- Added Linux amd64 packaging and PostgreSQL 18 tests. For testing only. No remote sync or automatic pruning.
