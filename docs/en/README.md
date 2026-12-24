# Installation and local capture

[Home](../../README.en.md) · [中文](../README.md) · [Bidirectional sync](SYNC.md) · [Archive and recovery](ARCHIVE.md) · [Baseline comparisons](BASELINE.md)

Download a Linux amd64 preview from [Releases](https://github.com/cuipengdba/PGMultiMasterSync/releases) and verify the archive against SHA256SUMS with `sha256sum -c SHA256SUMS`. Extract it and put the directory containing `pgmms` on PATH. Set PGHOST, PGPORT, PGUSER and PGPASSFILE or use local socket authentication.

```bash
pgmms doctor --db shop --table public.items
pgmms init --node A --db shop --table public.items
pgmms status --db shop
```

Use the same trusted deployment role each time. The table must already exist, be a permanent ordinary table with a primary key and use supported built-in scalar types. Repeat init for each table. The command takes a short table lock. Existing rows stay in place. Inserts, updates and deletes after registration produce JSONB row images. Changes to primary keys and TRUNCATE are blocked. The local event ID is not a commit watermark.

Only grant DML permissions to writers. Protect the event log as you protect business data and budget for its growth. There is no automatic pruning. If status exits with 1, stop writes and investigate. Restoring a trigger cannot recreate missing history. Exit code 2 indicates incorrect arguments.

## Check registration permissions

With the development build, run `pgmms doctor --db @a --table public.items` as the deployment role. On exit 1, use the JSON fields below. Omitting `--table` skips the three table checks and returns `null` for them.

| Field | What to check when false |
|---|---|
| `schema_privileges` | First installation needs [CREATE on the database](https://www.postgresql.org/docs/18/sql-createschema.html). A repeat installation checks `USAGE` and `CREATE` on the existing `pgmms` schema. If `schema_available` is also false, check the original role and schema ownership first |
| `table_schema_usage` | Verify the table name and `USAGE` on its schema |
| `table_lock_privilege` | Registration takes a [SHARE ROW EXCLUSIVE lock](https://www.postgresql.org/docs/18/sql-lock.html). Any one of `UPDATE`, `DELETE`, `MAINTAIN` or `TRUNCATE` on the table suffices for this lock. A role with `UPDATE` needs no extra lock privilege |
| `trigger_ready` | A new registration needs [TRIGGER](https://www.postgresql.org/docs/18/sql-createtrigger.html) on the table. Repeat registration can reuse the existing pair of capture triggers |

This read-only check does not take the registration lock. Use `init` to register the table and `status` to verify existing triggers and column layouts. Synchronization also requires read and write access to the business tables. Check migration and managed mode permissions separately. The [role test](../../tests/roles.sh) uses two direct databases, separate deployment roles and an application writer. It verifies blocked metadata access, login revocation, credential rotation and catch-up.

## Column layout checks

The v0.7.0 preview reports `layout_ok` for each table and the entire database. A column rename, a type or length change, a new column, a nullability change, and dropping and recreating a column under the same name now fail both local status and repeated registration. Preserve the existing mapping and data while investigating. [The regression results](../acceptance/layout.md) cover detection only. Use [coordinator migrations](MIGRATIONS.md) for nullable additions, renames and supported widening while a writer is offline. Check `ddl_revision` and `migrations_ok` on every member. See [local layout changes](MIGRATIONS.md#local-layout-changes) for transaction holds and recovery.

[Release checklist](RELEASE.md) · [Provenance and verification](VERIFY.md) · [v0.9.0 release checks](../acceptance/v0.9.0.md)

## Transport tests

For an existing v0.8.0 or v0.9.0 group, see the [managed upgrade and rollback procedure](UPGRADE.md).

For the v0.9.0 preview package, see [monitoring and alerting](MONITOR.md) and [capacity planning](CAPACITY.md).

See the [managed endurance test](SOAK.md) for the partition, restart and 72-hour workload procedure.

In the [managed network rehearsal](../acceptance/managed-network.md), A and B exchanged 21 transactions directly while C was isolated. C kept writing locally and accepted a TCP write before catching up. All 45 catch-up deliveries and the next six used pgactive. All three databases ended with the same 605 rows, 37 applied packets and one tombstone. This was a single-controller test on three VMs sharing one host.

For direct groups, see [physical backup, restore and divergent histories](BACKUP.md) and the [three-VM rehearsal](../acceptance/backup.md).

For v0.7.0, follow the [migration guide](MIGRATIONS.md) on each existing database. For v0.6.0, follow the [managed membership and upgrade steps](MEMBERSHIP.md) first. Existing groups require `init` on each database. A managed v0.5.0 group must also bind its original controller. If the controller loses the response to an automatic relay detach, it checks the task and its database receipt before continuing. Unexplained removals block recovery. A retired member cannot publish again.

Before starting v0.5.0 with an existing group, [install the receipt table and backfill history](ARCHIVE.md#upgrade-from-v040). Set `PGMMS_ARCHIVE` to a private directory outside the relay tree for automatic recovery. In a [three-VM exercise](../acceptance/archive.md), a relay lost its required WAL while C lost an archived source packet. Rebuilding stayed blocked until the matching file returned. The second generation survived a failed initialization attempt and handled all six directions with 12 matching packets on each business database.

Use this preview in a disposable Linux environment. Keep pgactive out of the three business databases. The [managed controller](../../deploy/pgactive/managed.sh) creates three private PostgreSQL 18.7 clusters on one machine. It needs pgactive 2.1.10, Bash, GNU coreutils, flock and the PG18 binaries on PATH. Use a dedicated unprivileged Linux account. Configure the [service file](../../configs/pg_service.conf.example) and a 0600 password file. Stop the previous polling process first.

```bash
export PGSERVICEFILE=/etc/pgmms/pg_service.conf
export PGPASSFILE=/etc/pgmms/pgpass
export PGMMS_PEERS=@a,@b,@c
bash deploy/pgactive/managed.sh run /var/lib/pgmms/relay
```

The [v1.0.0-dev shutdown fix](../acceptance/managed-stop.md) checks all existing relay directories and system IDs before signaling any instance. On TERM, or when you run `bash deploy/pgactive/managed.sh stop /var/lib/pgmms/relay` after the controller exits, shutdown requests run concurrently. During a rebuild this includes the previous generation. The directory lock stays held until all requests return. A failure produces a nonzero exit code. Each `pg_ctl` waits up to 240 seconds, with extra time possible for filesystem operations. Check logs and storage, then retry with the same directory. Leave PID files intact. Upgrade all controller scripts together.

Use a writable parent and a new private path. Reserve `pgmms_ta`, `pgmms_tb` and `pgmms_tc` for local peer-authenticated Unix sockets. Keep the founder first and the service order stable. Use `once` for one pass with relays left running, `stop` to shut down those instances or TERM to stop the foreground service. The controller locks its directory and pins the three node identities. If one business database is unreachable, the other two can exchange changes directly. A confirmed `lost / wal_removed` slot triggers direct catch-up. The controller checks retained histories, stops the old clusters, rejects connections to the retired sockets and builds a fresh generation. All six paths must pass probes and business histories must agree before cutover.

### Page checks before the first relay start

The development controller runs PostgreSQL 18 [pg_checksums --check](https://www.postgresql.org/docs/18/app-pgchecksums.html) before the first start of a relay. Include it on PATH with the matching `initdb` and `pg_ctl`. When an unfinished installation has the expected system ID and no sign of a prior start, a positive bad-page count allows the controller to move the unpinned directory to a sibling ending in `.damaged`. It initializes a replacement for that relay in the same generation.

An inconclusive scan or uncertain identity blocks cutover. If the scan detects bad pages, an existing identity pin or an occupied quarantine path also blocks cutover. Keep the evidence and investigate storage before retrying. Never start a quarantined directory. This check does not cover corruption in previously running relays or business databases.

Run `make managed-test PGMMS_SCENARIO=damage PGACTIVE_BUNDLE=/path/to/pgactive-test.tgz` on a disposable Linux test host. The [T04 exercise](../acceptance/managed-damage.md) interrupts a replacement and changes one page checksum before its first start. The original three business databases remain separate. After cutover the test restarts the retired relay. Its socket must reject connections through `pg_hba.conf` while the same port in the new socket directory returns the pinned replacement's system identifier. The next six transfers must use pgactive and the following round must be idle.

[The original relay test](../../tests/relay.sh) covers 10,000 inserts while C is offline. The [managed test](../../tests/managed.sh) also checks real WAL removal, an interrupted rebuild, writes during recovery and switching back to six pgactive paths. Run `make managed-test PGACTIVE_BUNDLE=/path/to/pgactive-test.tgz` with a verified extension archive. See the [acceptance record](../acceptance/managed.md). This preview shares one controller, account and storage failure domain. Retired groups stay on disk. Damage to an active data directory, ambiguous removal or missing business history requires investigation. There is no distributed credential revocation or automatic takeover.

The three-VM trial recovered the business data and reached generation 2. A later batch fell back to direct delivery during replication timeouts. The next set of writes used all six pgactive paths without intervention. The intermittent worker failure is still under investigation. The release gate remains open.

## Membership checks

The [v0.7.0 preview](https://github.com/cuipengdba/PGMultiMasterSync/releases/tag/v0.7.0) passed main and tag CI. The anonymous download matched both builds and passed the three-database example. Three isolated Linux guests retained a 52-character value while a proposed limit of 40 was in effect. Revising the limit and withdrawing other proposals released the pending transactions. Staging leaves the original columns intact. If all copies of a packet and its archive are gone, replication still stops. See the [verification record](../acceptance/v0.7.0.md) and [migration guide](MIGRATIONS.md).

The [v0.6.0 release](https://github.com/cuipengdba/PGMultiMasterSync/releases/tag/v0.6.0) passed both CI runs. We verified the upgrade from v0.5.0 and repeated the binding without changing identities. A retirement interrupted after updating C resumed with the same task ID. A and B continued exchanging changes, while C kept its own new writes. A separate unexplained detach remained isolated.

The [three-VM record](../acceptance/membership.md) includes two failed startup attempts and recovery in the original directory. All six directions worked after cutover. Each business database ended with 11 rows and 12 matching receipts. Separate [draft and published download checks](../acceptance/v0.6.0.md) passed. A known v0.6.0 limitation affects unmanaged column changes. Local status and repeated registration can succeed while synchronization refuses the changed layout.

## Archive and recovery checks

In the v0.9.0 preview build, `pgmms status` returns a nonzero exit code with `no_direct_pgactive=false` if pgactive was installed in a registered business database. The check applies to that database, including extensions that have not joined a group yet. Keep native replay separate from the new application path. See the [two-way native replay test](../acceptance/native.md) and the [unattended recovery test](../acceptance/daemon.md).

In the development build, `pgmms doctor --db @a --table public.items` reports `inbound_subscription=true` when the local table is a [logical subscription target](https://www.postgresql.org/docs/18/catalog-pg-subscription-rel.html). A disabled subscription can retain that mapping. Outbound publications and subscriptions to unrelated tables do not trigger this check. After registration, `status` flags the affected tables and sync pauses for the database. Stop writes, back up and reconcile rows and versions before removing an overlap. Export and receive each use a separate `READ COMMITTED` transaction. Before commit, each checks the local database again for pgactive and overlapping subscriptions. A visible overlap rolls back that transaction. Application connections keep their isolation settings. Pause writes and sync before reconfiguration because changes can still commit after the last check. This check cannot reconcile writes already applied by another system. The [subscription test](../../tests/subscription.sh) runs in `make integration`.

The T12 container test now also removes the native group after both databases agree. Registration stays blocked while the local extension is present. Once cleared, A supplies the snapshot to a fresh database on B. The original B database retains both rows. Installing pgactive again on the new B database blocks sync in either argument order. Removing it lets both pending writes through without re-enrollment. Each side ends with 4 matching versions, packets and receipts. The [script](../../tests/native.sh) dismantles its own disposable group. This test covers a single host. Cross-guest validation is pending.

The v0.9.0 preview build adds [archive disk monitoring](ARCHIVE.md#archive-disk-monitoring-and-protection). The [three-VM report](../acceptance/compound.md) covers old-schema writes, loss of relay WAL and automatic removal during maintenance. After a readiness timeout the same controller was invoked again with all three existing relay identities. The later unattended exercise injects a failure while the third replacement instance is being initialized.

The [v0.8.0 release checks](../acceptance/v0.8.0.md) include both CI builds, the three-VM exercise and a replay using the anonymously downloaded Linux package.

The [v0.8.0 preview](ARCHIVE.md#recovery-from-a-peer) restored missing packet bodies from a peer and kept local conflict decisions intact. Three independent Linux guests finished with 43 matching packets and 43 receipts each. When packet copies and source events are absent, [recovery from an agreed baseline](RECOVERY.md) can reproduce ordinary transactions that match intact receipts. See the [three-guest test](../acceptance/repair.md).

The [v0.5.0 Linux amd64 preview](https://github.com/cuipengdba/PGMultiMasterSync/releases/tag/v0.5.0) matched two clean builds and both CI runs. We downloaded the draft and the published files separately. Each passed the checksum, version and commit checks in an offline PostgreSQL 18.7 container. After joining a second database, we removed one sealed packet from the source. Sync restored it from the archive. Both databases kept matching receipts and a stock count of 90.

The [upgrade test](../../tests/archive.sh) rejected a damaged v0.4.0 history, then migrated the repaired history and recovered missing packets. All three databases finished with 35 rows and 43 packets each. The [release record](../acceptance/v0.5.0.md) separates these checks from the three-VM development trials. This unsigned preview requires a matching local receipt and archive for each missing packet. Recovery without either piece of evidence and the 72-hour run remain open.

## Conflict checks

The unsigned [v0.4.0 preview](https://github.com/cuipengdba/PGMultiMasterSync/releases/tag/v0.4.0) was built twice from clean checkouts. Both archives matched the main CI build. The downloaded draft passed the v0.3.0 migration and conflict tests. After publication, a fresh download passed checksum, version, commit and local example checks on PostgreSQL 18.7. See the [release evidence](../acceptance/v0.4.0.md).

The [v0.4.0 tests](../acceptance/conflicts.md) ran on three isolated Ubuntu 24.04 VMs with PostgreSQL 18.7. A 128 KiB edit and a concurrent quantity update merged. Out-of-order changes waited for their predecessors. All three nodes applied four reviewed decisions. In separate negative tests, late updates following a reversion, key reuse or an unseen decision were quarantined. The [operator guide](SYNC.md#manual-decisions) covers upgrades and manual review.

A development run stopped in round 15 after 957 seconds. All three nodes reported zero pending packets despite different data. Retrying in the original group delivered six missing copies. A second pass sent none. All three nodes agreed on 45 rows and 45 packets. The 72-hour gate remains open.

## Three-writer recovery

The [v0.3.0 preview](https://github.com/cuipengdba/PGMultiMasterSync/releases/tag/v0.3.0) was built twice from clean checkouts of [d65f97a](https://github.com/cuipengdba/PGMultiMasterSync/commit/d65f97a4b34b4c2cc785854f6702d6d5ded7a244). The Linux amd64 archives matched byte for byte. A fresh download passed the checksum and local example tests on PostgreSQL 18.7. The release binary also passed the relay and managed tests with stock pgactive 2.1.10. See the [checksums and test record](../acceptance/v0.3.0.md). This preview is unsigned.

In the [three-VM trial](../acceptance/managed-t01.md), the controller delivered six initial transactions across the six directions. Each writer originated one transaction and sent it to two peers. While C was stopped, A and B each inserted 5,000 rows, updated one and deleted another. A and B exchanged the two batches directly. C restarted from its own directory, received both batches through pgactive and reached 10,001 rows within 15 seconds of startup. All three nodes agreed on the expected values, transaction history, schema and 10,003 versions including two tombstones. The VM test used a development build and the optional pgactive patch.

The previous soak stopped at round three because one delivery fell back to direct transport. All rows arrived. The continuous 72-hour test remains open. This preview backs off between incomplete reads for up to ten seconds within the existing twelve-second publish and read budget. Each direction reports `relay_polls` when it polls. Sustained lag can still trigger `direct-lag`.

## Disconnect regression

In v0.4.0 a missing publish acknowledgement triggers one retry of the identical sealed bytes on the same publisher. Each direction has one extra attempt per round across all pages. Successful delivery reports `publish_retries` when used. Each attempt shares a twelve-second window between publication and reads, subject to the original pair and caller deadlines. A second timeout still reports `relay-publish-timeout`. A rejected publication, mismatched packet or caller cancellation does not trigger this retry.

The [optional patch](../../deploy/pgactive/patches/apply.sh) applies to a disposable source export of pgactive commit `c3829ddb81c8c8e927b6e5a0baba3b1a016fcb52`. Run it with Bash and the export directory as its only argument, before building pgactive. The script verifies the file before and after applying the change. Keep the upstream [license](../../deploy/pgactive/patches/LICENSE) and [notice](../../deploy/pgactive/patches/NOTICE). Run `make timeout-reference PGACTIVE_BUNDLE=/path/to/original.tgz` and `make timeout-test PGACTIVE_BUNDLE=/path/to/patched.tgz` in the project root. Both targets use disposable offline containers. See [results and limitations](../acceptance/relay-timeout.md).

The patch checks libpq input errors and the socket before waiting again. A broken connection still requires worker recovery. Relay reads now use a read-only transaction. A confirmed publish followed by a read timeout can use `direct-read-timeout`. An unconfirmed publish reports `relay-publish-timeout` and retries the original batch. Mismatched packets, including partial replies, block delivery.
