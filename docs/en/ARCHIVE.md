# Local transaction archives

[Home](../../README.en.md) · [中文](../ARCHIVE.md) · [Sync guide](SYNC.md) · [Recovery results](../acceptance/archive.md)

Version 0.5.0 can save each sealed packet before delivery. If a database later loses a packet but retains its local receipt, the next sync can restore that packet without replaying the business transaction.

## Verify an archive without writes

In the development build, use the service account and `PGMMS_ARCHIVE` to inspect existing files before recovery, an upgrade or a storage change. Use `--dir` to check a separate copy.

```bash
pgmms archive --verify --db @a
```

The command takes one read-only database snapshot. For every local receipt it checks the file permissions, digest of the exact bytes, group, origin, batch, transaction ID and event order. A receipt can identify the expected file even when the local packet is missing. Verification never creates files, seals writes or repairs history. Omitting `--verify` runs the usual backfill and recovery workflow.

```json
{"ok":false,"receipts":41,"verified":41,"missing_files":0,"invalid_files":0,"history_ok":false,"missing_packets":3,"invalid_packets":0,"unsealed":false}
```

Here all 41 files match their receipts, but the database is missing three packets. Preserve the evidence and check the [recovery conditions](RECOVERY.md). Never edit receipts or counters by hand.

- `missing_files` counts absent files. `invalid_files` counts files that cannot be read safely or do not match the receipt. Check the mount, permissions and trusted copies.
- `history_ok`, `missing_packets` and `invalid_packets` come from the [local history check](MONITOR.md#check-local-packets). `unsealed` indicates a local commit with neither a packet nor a receipt.
- Exit 0 requires intact local history, full coverage of the receipts and no unsealed writes. Problems return 1. Connection, directory or authorization failures, incomplete input and the five-minute timeout suppress partial reports. Invalid arguments return 2.

Check every member. For a final audit pause writes, wait for delivery and keep the directory stable. Database and file reads are separate operations. This check does not cover extra files, transactions with no surviving evidence, physical backups, row equality or conflict settlement.

## Archive disk monitoring and protection

In the v0.9.0 preview build, run `pgmms archive --space` as the controller account with its usual `PGMMS_ARCHIVE` or pass `--dir`. It checks the archive filesystem without connecting to PostgreSQL or creating files. Poll the JSON fields `level`, `used_percent`, `available_bytes` and `total_bytes`.

The levels are `ok` below 70%, `warning` from 70%, `high` from 85%, and `protected` from 95%. Protected status exits 1. Lower levels exit 0. A failed query exits nonzero without a valid report. Percentages reflect blocks available to an unprivileged user and round down. Allocate more space before the protected level. Monitor database and WAL volumes separately.

The development build also checks inodes. When the filesystem reports an inode pool, the JSON includes `inodes.total`, `inodes.available` and `inodes.used_percent`. The top-level `used_percent` still measures blocks. The higher percentage determines `level`. Without an inode total, the object is omitted and only blocks are checked.

Each new packet or baseline needs one new file. The controller estimates whole blocks and one inode before creation. It refuses the write if either resource would reach 95%. With six free inodes out of 100, for example, `archive --space` reports `high` and the next file would cross the protection threshold. Quotas or concurrent writers can also cause an actual write to fail. Existing files remain readable and local writes continue to log in the business database. Keep the archive enabled and preserve every required copy. Once space is available, the service retries automatically. Rerun a one-shot job with its original arguments.

## Setup

Use a dedicated directory for each group on the Linux controller, owned by the controller account. The filesystem must support hard links and directory sync. Keep the directory separate from database and relay storage. Archives contain complete business data and decisions in plaintext.

```bash
umask 077
export PGMMS_ARCHIVE="$HOME/pgmms-archive"
mkdir -m 700 "$PGMMS_ARCHIVE"
```

Configure the same absolute path in the controller environment. For an existing group, upgrade all databases first. Backfill history once per node. Use a single controller for normal operation.

```bash
for db in @a @b @c; do
    pgmms archive --db "$db" || exit 1
done
pgmms run --peers @a,@b,@c --once
pgmms status --db @a
```

For managed transport, configure the same environment variable in the controller service and skip the standalone `run` command. Do not run a second worker alongside it.

The standalone `archive` command also accepts `--dir` for that invocation. It tries to fill known gaps, then verifies or writes the sealed history visible at startup. `verified` counts checked packets. `unsealed: true` means committed work is still awaiting normal export. Ongoing sync archives packets it sends. The per-link `archived` count includes verified existing files. Each digest has one file. `restored` counts repaired copies across the pair. Waiting and conflicted receipts retain their original local state.

## Recovery from a peer

The v0.8.0 preview checks the current peer automatically during `sync`, `run` and managed synchronization. In v0.7.0, run `archive` on the surviving peer first. The standalone archive command only accesses the specified database.

A local receipt is required. If no archive is configured or a file is absent, the other active member can supply the exact bytes. Both members must recognize each other and agree on group, coordinator and registered schema. Existing corrupt files, symlinks and inaccessible directories still block recovery. The controller verifies the entire set and, when configured, saves missing files before restoring the database. The receiver keeps its own conflict and waiting states. The optional `from_peer` field counts the subset of `restored` obtained from this peer.

One attempt uses one peer plus any local archive. When the set is incomplete the database stays unchanged. Subsequent rounds can try other links. See the [three-guest test](../acceptance/peer-recovery.md).

## Rebuilding from the writer

When both sides lack a packet and its archive is absent, the v0.8.0 preview can reconstruct normal DML during synchronization if the original writer is one of the two endpoints. The optional `from_outbox` count is included in `restored` and excludes intact peer copies.

The writer must have its applied receipt and all original events. The original transaction number, batch, event order, parent clocks and row images are preserved. The code checks up to eight recent positive schema revisions, revision zero and the earlier encoding without a revision field. Only a complete match to the original digest is accepted. This path cannot reconstruct decisions. Preserve the databases and archives when no encoding matches or the source evidence is gone. [Test results](../acceptance/outbox-recovery.md) cover a missing transaction and later schema changes.

## When the capture table or receiver WAL volume fills

Archive free space covers only the controller volume. Monitor the source outbox tablespace and receiver WAL separately. Restore capacity and bring PostgreSQL back online before retrying. Preserve WAL, archives and receipts.

Run `make storage-test` to reproduce [T11 in an isolated container](../acceptance/pressure.md). A full outbox tablespace rolled back the source insert. The same key succeeded after space was released. A full receiver WAL volume then caused a PostgreSQL panic during delivery. After restart, only the earlier transaction and receipt were visible. A second interruption during replay occurred just before commit. Retrying delivered the update, deletion and 2 MiB insert together. The next round was idle in both directions. Both databases agreed on two rows, three versions including a tombstone, two packets and two receipts. Offline checksum checks passed. Independent guest storage pressure and a power cut during recovery remain pending.

## Upgrade from v0.4.0

Test on isolated copies. Pause writers and finish synchronization with the old binary. Check membership, data, row versions and transaction digests across all nodes with no unresolved transactions. If history is already incomplete, pause joins and decisions and preserve all copies. An upgrade cannot reconstruct missing receipts.

Stop old workers and back up every database. Repeat `init` on each database with the original deployment role, node label and a registered table, for example `pgmms init --db @a --node A --table public.items`. Migration locks the packet table, verifies existing history and creates receipts atomically. Allow for disk and lock costs. Resume only after every node has been upgraded and backfilled. Mixed versions and binary-only rollback are unsupported.

## Diagnostics and limits

- `receipts_installed: false` means the local receipt migration needs attention. The development build also [verifies local packets](MONITOR.md#check-local-packets). Preserve the evidence if `invalid_packets` is nonzero. `status` does not inspect archive files or certify other databases.
- For `archive-space`, check blocks and inodes with `df -h -- "$PGMMS_ARCHIVE"` and `df -i -- "$PGMMS_ARCHIVE"`, then check the quota. Keep existing history and retry after adding capacity.
- For `archive-unavailable`, check mounting, permissions, space, integrity and recovery limits. Preserve damaged files. Restore the original archive before retrying.
- For `history-gap`, preserve all databases and archives. Without reliable evidence, keep joins, decisions and pruning paused for affected members.

Files use the original packet SHA-256 followed by `.pgmms` and mode 0600. A packet may be up to 64 MiB. A single database repair is atomic for at most 256 missing packets totaling at most 64 MiB. Recovery requires the original local receipts and matching identities. It never imports arbitrary files into an empty database. Checksums cannot authenticate simultaneous changes to the database and the archive. Maintain independent backups. [Common baselines](BASELINE.md) support read-only comparison and [optional recovery](RECOVERY.md) when the original receipt and required versions survive. Automatic pruning and remote archives are pending.
