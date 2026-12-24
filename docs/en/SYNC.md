# Two writable databases

These direct commands apply to unmanaged groups. Re-run `init` on every existing database when [upgrading to v0.8.0](RECOVERY.md). For a [managed group](MEMBERSHIP.md), use the original controller for all transfers after binding.

Use a disposable PG18.7+ installation, psql and the Linux amd64 preview. Run as a trusted test role.

```bash
set -euo pipefail
createdb demo_a
createdb demo_b
psql -X -v ON_ERROR_STOP=1 -d demo_a -c 'CREATE TABLE public.items(id bigint PRIMARY KEY, name text, stock integer)'
pgmms init --db demo_a --node A --table public.items
# Development builds can run pgmms join --check --db demo_b --from demo_a first.
pgmms invite --db demo_a | pgmms join --db demo_b --node B --from demo_a
psql -X -d demo_a -c "INSERT INTO items VALUES (1,'tea',12)"
psql -X -d demo_b -c "INSERT INTO items VALUES (2,'coffee',20)"
pgmms sync --db demo_a --peer demo_b
pgmms sync --db demo_a --peer demo_b
```

Expect two rows on each side and zero new transactions in both directions on the second pass. The one-use token expires after ten minutes. Supply it through a pipe. Bootstrap requires an empty destination. If bootstrap fails after token redemption, preserve both databases and inspect membership before retrying.

Use [libpq services](../../configs/pg_service.conf.example) with verified TLS and protected PGPASSFILE for remote nodes. Use `@a`, `@b` and `@c` in place of database names. The founder issues all invitations. Start `pgmms run --peers @a,@b,@c` with the founder first. The worker keeps polling other pairs when a connection fails. Use `--once` for a single pass.

## Preflight a new member

On development builds, run `pgmms join --check --db @b --from @a` after registering tables on A. This uses read-only queries on both databases. It needs no node name or invitation. Exit 0 means the checks passed. Exit 1 means a failed check or query. Invalid arguments return 2. The JSON report contains booleans only.

- `source_ok` checks for an active, writable founder with registered tables, no controller binding and database `TEMP` privilege.
- On B, check `empty`, `version_ok`, `utf8`, `writable` and `no_direct_pgactive`. Use an empty, writable PostgreSQL 18.7+ database in the 18.x series with UTF8 and no pgactive extension.
- `database_create` and `temporary` check database `CREATE` and `TEMP` for the deployment role. For existing schemas required by the founder, `schema_usage` and `schema_create` check `USAGE` and `CREATE`. Leave unrelated schemas alone.

Ordinary `join` repeats the checks and verifies the schema list inside the founder's snapshot transaction. If it reports `join preflight failed before invitation redemption`, fix the issue and retry with the same invitation while it remains valid and unused. The standalone check does not reserve a destination.

Ordinary `join` takes the same transaction-level advisory lock as `init` on the target and keeps that connection through installation. If two services point to the same database, a competing join returns `join target busy` before it redeems its invitation. Wait for the other command to finish, then check membership and the target before retrying. Keep the database dedicated to this operation. Arbitrary DDL and older clients can bypass the protection.

The founder and destination commit separately. If you see `join installation unconfirmed after snapshot`, the founder has allocated a member and the target outcome is unknown. [Verify the join](#verify-a-join) before issuing another invitation.

## Verify a join

A timeout or lost reply can follow a successful target commit. Wait for the original command to finish, check both service mappings, then use the original deployment roles and node name. Development builds support this read-only check without an invitation.

```bash
pgmms join --verify --db @b --from @a --node B
```

| `state` | What to do |
|---|---|
| `matched` | The founder redeemed one invitation for B. Both sides agree on the group, founder, labels and active member IDs. Skip rejoining and check `status` and data digests |
| `source_only` | A assigned a member but this destination has no `pgmms` schema. Confirm the original installation stopped and check for a changed service mapping. Preserve the founder's record |
| `unassigned` | A has no such label and B has no `pgmms` schema. Run `join --check` and check invitation validity before retrying |
| `mismatch` | Identity or redemption evidence differs. Check the node name, service selection and backup history before retrying |
| `inactive` | Check for isolation, retirement or an inconsistent local label |
| `unsupported` | Check for controller binding, a retirement marker, recovery, a direct pgactive installation or an inbound subscription on a registered table. Use [membership management](MEMBERSHIP.md) for managed groups |
| `unknown` | Check connectivity, deployment role, installation and version. Preserve the current state |

Only `matched` returns `ok=true` and exits 0. Other states exit 1. Invalid arguments exit 2. The two databases supply independent snapshots. Matching logical identities cannot distinguish an unmanaged clone with identical metadata or establish data convergence. This check never redeems an invitation, changes membership or lifts isolation.

## Retry and verification

For each [duplicate packet](../acceptance/replay.md), the development build recomputes the stored body digest and checks the transaction ID, current local state, reason and event order against the receipt. A mismatch rolls back the receive transaction. Preserve the database and check backups and archives before attempting recovery. Never fabricate a receipt. This check covers only the duplicates in the current delivery.

After a reboot, confirm that PostgreSQL has recovered from the original data directory and accepts connections. Keep the worker running. Check for catch-up followed by idle rounds, then compare node identities, pending transactions and data digests. See the [power loss and credential rotation test](POWER.md).

When noninteractive psql reports a connection failure, `doctor`, `init` and `status` exit with code 1 and print `database connection failed` in the v0.9.0 preview build. After a password rotation, check the worker's protected password file and review server connection logs on a trusted terminal. Keep passwords out of command arguments.

In the v0.9.0 preview build, a continuous `pgmms run` tracks connection failures separately for each pair. A [noninteractive psql connection failure](https://www.postgresql.org/docs/18/app-psql.html#APP-PSQL-EXIT-STATUS) returns `state=retry` and `reason=connection`. Check credentials and service settings as well as reachability. Configure `connect_timeout` per service to limit the time spent waiting for a connection.

The randomized delay starts at 1–2 seconds and doubles up to 30–60 seconds. A skipped pair reports the remaining delay in `retry_after_ms`. It reconnects on its next scheduled poll after that delay. Other pairs and `--interval` also affect the time between attempts. A successful connection or another error resets the delay. One-shot calls, including the managed controller's `--once` calls, keep no retry state across runs.

In the [three-VM network test](../acceptance/network.md), A and B synchronized during a 25-second interruption to C. C kept accepting local writes. Within 15 seconds of the first successful probe, all three databases had 601 matching rows and 33 applied transactions. Three subsequent writes also converged. This test covered one direct worker and up to eight simultaneous status clients.

Run `make reconnect-test` to reproduce a separate [concurrent reconnect test](../acceptance/reconnect.md) inside an isolated container. Sixteen one-shot clients raced to sync the same three databases after a restart. The next 16 clients reported zero new transactions in all 96 directions. This deliberately exercises duplicate requests. Keep a single polling process in normal use.

A repeat exposed an intermittent failure. A deterministic regression test now delivers transactions between the two inventory reads. If the receiver appears to be ahead, the worker rechecks the sender at most once per side. The sender must confirm the position with continuous history, matching identity and schema, and no regression of other receipts. The worker refuses an unconfirmed position.

For managed transport, invite C from A using the same pipeline as for B and change the target service and node label. Run one pass of direct sync to introduce peers. Then start the [managed controller](README.md#transport-tests) as the only polling process.

```bash
pgmms invite --db @a | pgmms join --db @c --node C --from @a
pgmms run --peers @a,@b,@c --once
bash deploy/pgactive/managed.sh run /var/lib/pgmms/relay
```

Since v0.3.0, the worker reports `elapsed_ms` per pair. An interrupted `run --once` returns a failure and attempts to print the pairs it reached. Preserve its output, confirm the process stopped and retry with the same services. Compare per-origin batches and row values ordered by primary key. In the [three-guest trial](../acceptance/three-guests.md), the v0.2.0 run timed out on round six. All nodes had 17 rows and zero pending packets, but different rows were missing. A normal retry delivered three missing copies and the next sent none. All nodes then had 18 matching rows. This run failed the 72-hour gate.

An idle exchange reads each node once. It skips application locks and empty writes when both histories are current and membership needs no update. Gaps inside retained sequences, a receiver ahead of the source or inactive peers cause failure. Keep the history for diagnosis if retries fail. Do not edit positions. Inventory scans grow with retained history and cannot verify row contents.

## History gaps

If v0.4.0 reports missing transaction history, preserve all databases and archives and pause joins and decisions. A snapshot can mistake a previously sealed transaction for new work when the original packet is missing. In a disposable test, the founder had batches 1 and 2. Removing the first and joining C left both A and C with batches 2 and 3. Sync refused to proceed.

Version 0.5.0 checks continuity before issuing invitations and before sealing transactions for snapshots, transfer or decisions. Snapshot creation also verifies packet digests and identifiers. A failed check rolls back ticket redemption. [Local archives](ARCHIVE.md) can restore lost packets with surviving receipts. Baseline repair is still pending. See the [test record](../acceptance/history-gap.md).

## Which changes can merge

Version 0.4.0 tracks the most recent edit by each writer per stable column ID. Suppose A changes quantity from 1 to 2 and back to 1 while offline B changes 1 to 3. A quarantines B's entire transaction with `overlapping edit`. A change to a different column can still merge. Concurrent writes of the same value, including SQL NULL, retain both writers' histories.

Reusing a key after deletion or choosing a whole row in a decision establishes a new row boundary. An update based on an earlier version is quarantined with `row boundary changed`, even on a different column. These cases have no simple decision ID. Preserve the databases and review the original transactions and dependencies before intervening.

## Manual decisions

New groups install the handlers automatically. For v0.5.0, follow the [receipt migration and backfill instructions](ARCHIVE.md#upgrade-from-v040). Test upgrades from v0.3.0 or an earlier development build on isolated copies. Pause writers, finish sync with the old build and verify matching data and row versions with no unresolved transactions. Stop old workers and back up all databases. Run the same new binary's `init` on each database with its original label and a registered table. The migration locks registered tables, sets an initial boundary at each existing row clock and preserves identities and audit records. The new binary refuses exchanges with databases missing this migration. Resume replication and writes only after every node is upgraded. Keep old workers stopped.

Run `pgmms conflicts --db @a` on the founder. The list omits keys and row images. An eligible case has two different writers, one event per transaction and identical parents and old row. Wait for any missing predecessor. Known third contenders or multi-event transactions require further review.

```bash
case_id='replace-with-the-64-character-case-id'
umask 077
review_dir=$(mktemp -d)
pgmms conflicts --db @a --export "$case_id" > "$review_dir/branches.json"
```

Protect this file as business data. It contains both original transactions. Export and decision activity is recorded in the founder's `pgmms.review_log`. After reviewing both versions, use `pgmms resolve --db @a --conflict "$case_id" --keep B` to retain B's **entire row outcome**, including a deletion. Repeating that choice returns the existing decision. A conflicting second choice is refused.

The regular worker propagates the decision. In a manual direct setup, run `pgmms run --peers @a,@b,@c --once`. Check the pending cases and data on each peer. Missing branches cause a wait. A stale decision cannot overwrite a later local revision. Offline writers can still have unseen changes. See the [three-guest test](../acceptance/conflicts.md).

## Export a multi-party or multi-row conflict

In the development build, a receiver lists a `packet_id` for a row conflict that cannot be settled by choosing one of two branches. If A, B and C insert the same key, A can inspect the conflicting transactions from B and C separately once both arrive. Query each receiver for its own IDs.

```bash
pgmms conflicts --db @b
packet_id='replace with the packet_id listed on B'
umask 077
review_dir=$(mktemp -d)
pgmms conflicts --db @b --export "$packet_id" > "$review_dir/packet.json"
```

The default list hides keys and row values. The exported `original` contains every event in one transaction, including old and new values for other rows. The receiver logs successful exports in `pgmms.review_log`. Keep the file private, out of tickets and away from replay tools. Exporting leaves every row and the quarantine unchanged. Only a two-branch `id` on the coordinator supports `resolve --keep`. Schema and conversion holds still use `hold_id`.

Before export, resolution or a repeat of the same choice, the development build verifies the relevant packet digests and receipts, including the order of event IDs. If verification fails, preserve the evidence and check backups and archives. Never edit receipts by hand.

## Preview limits

This preview supports direct transfer and optional pgactive relays. It requires all database credentials on one trusted controller, loads the initial snapshot in memory and retains all history. Use small UTF8 test databases. No defaults, identity, user triggers, RLS, additional unique indexes, foreign keys, partitions, check constraints or unmanaged DDL. Roles, grants and secondary indexes are not cloned. Disjoint updates can merge. Conflicting transactions remain in pgmms.packets and cause a nonzero status. The local status does not certify remote consistency. No automated conflict decisions or production guarantees.
