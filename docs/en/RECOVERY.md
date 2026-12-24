# v0.8.0 recovery from an agreed baseline

[中文](../RECOVERY.md) · [Baseline checks](BASELINE.md) · [Fault tests](../acceptance/repair.md) · [Archives](ARCHIVE.md)

When packet bodies, archive copies and source events are absent, the controller can reconstruct ordinary transactions from surviving row versions and a prior healthy baseline. Only a complete match to the original local receipt may enter replication. Use small isolated Linux test groups.

## Upgrade from v0.7.0

Pause writers. Let the old version catch up, resolve gaps and pending work, stop synchronization and back up all databases, archives and controller state. On every member repeat `init` with the original role, node name and one registered table, for example `pgmms init --db @a --node A --table public.items`. The upgrade locks packets and receipts and records the original event positions. Inconsistent history rolls back the local upgrade. Check `status` on all members before resuming. Avoid mixed versions. Earlier groups must also complete their [archive](ARCHIVE.md), [membership](MEMBERSHIP.md) and [migration](MIGRATIONS.md) upgrades.

## Configure recovery

Use the original private archive directory. For a new unmanaged test group, create a dedicated directory on the controller and capture a clean baseline once all active members agree.

```bash
umask 077
export PGMMS_ARCHIVE="$HOME/pgmms-archive"
mkdir -p -m 700 "$PGMMS_ARCHIVE"
pgmms baseline --peers @a,@b,@c
```

Back up the returned `baseline` digest and its file. Replace the placeholder below with that digest in the service environment.

```bash
export PGMMS_BASELINE='<64 lowercase hex digits>'
pgmms run --peers @a,@b,@c --once
pgmms baseline --peers @a,@b,@c --check "$PGMMS_BASELINE"
```

Omit `--once` for continuous operation. The `--baseline` option on `run` overrides the environment. With neither configured, ordinary recovery still runs. Standalone `sync` and `baseline --check` do not initiate baseline repair.

Managed groups use only their existing controller with both environment variables. Capture and check baselines with the current `PGMMS_CONTROL`, service configuration and bound endpoints. After any change to membership, physical endpoints, generation or schema, wait for a healthy group before capturing a new baseline. Keep independent backups. Restore offline archive mounts first.

## Evidence and retry

1. Try existing archives, peers and retained source events first. On a history or archive failure, require every active member to be available with matching scope, schema and original receipt prefixes.
2. Compare repeatable-read snapshots, including live rows, tombstones, clocks and pending changes. Group single-writer advances by the event IDs recorded in the original receipts. Updates and deletes require a surviving copy of the old baseline image. A delete also requires an explicit tombstone. Recheck the image stamp when reading it.
3. Only transactions after the baseline with an applied source receipt are eligible. Validate original event order, origin, group, batch, transaction and full SHA-256. Keep PostgreSQL JSONB spelling for numeric values. Incomplete evidence prevents publication of the new proof set.
4. Flush verified packets to the private archive before retrying failed links. A `baseline_retry` flag marks a retry. Restore local receipt states and use ordinary atomic replay on new receivers. Post-scan edits still undergo version checks. A conflicting write rolls back the whole incoming transaction.
5. After interruption, reuse complete files and local receipts. Damaged files, redirects and access failures block recovery. Verify using `baseline --check`. Retain both branches when a [conflict](SYNC.md) needs review.

## Paged delivery and concurrent retries

A page contains at most 256 transaction packets. The development build includes the count and an ordered digest of the preceding transaction IDs, packet digests and event IDs with every page. The receiver checks that prefix in the same transaction as the incoming changes. It can verify identical older pages even after later batches have arrived. Concurrent senders each advance only through the pages they checked.

This works without a schema or configuration change. Checking earlier receipts costs more as history grows. The check uses stored digests. [Verify the packets and archive files](ARCHIVE.md) separately. Before restoring a database, stop writes and synchronization and let outstanding operations finish.

A mismatch rolls back the incoming page. Previously committed pages remain. If retries keep failing, preserve both databases, archives and controller state. Check each member's `status` and compare histories with [`pgmms-monitor`](MONITOR.md). Investigate [divergent histories](BACKUP.md) before resuming. Keep receipts and counters intact and avoid replaying test files.

## Limits

Baselines omit raw values. Missing receipts, gaps before the baseline, absent old images, repeated changes to one key, overwritten intermediate versions, missing decisions or schema changes may prevent reconstruction. Preserve all copies. Never reset counters or fabricate receipts.

[Baseline limits](BASELINE.md) apply. A new proof set is limited to 256 packets and 64 MiB. Durable files and local receipts provide retry points. Individual databases commit independently. Other healthy links may progress during a failed round.
