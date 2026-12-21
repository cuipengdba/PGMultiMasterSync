# Two writable databases

Use a disposable PG18.7+ installation, psql and the Linux amd64 preview. Run as a trusted test role.

```bash
set -euo pipefail
createdb demo_a
createdb demo_b
psql -X -v ON_ERROR_STOP=1 -d demo_a -c 'CREATE TABLE public.items(id bigint PRIMARY KEY, name text, stock integer)'
pgmms init --db demo_a --node A --table public.items
pgmms invite --db demo_a | pgmms join --db demo_b --node B --from demo_a
psql -X -d demo_a -c "INSERT INTO items VALUES (1,'tea',12)"
psql -X -d demo_b -c "INSERT INTO items VALUES (2,'coffee',20)"
pgmms sync --db demo_a --peer demo_b
pgmms sync --db demo_a --peer demo_b
```

Expect two rows on each side and zero new transactions in both directions on the second pass. The one-use token expires after ten minutes. Supply it through a pipe. Bootstrap requires an empty destination. If bootstrap fails after token redemption, preserve both databases and inspect membership before retrying.

Use [libpq services](../../configs/pg_service.conf.example) with verified TLS and protected PGPASSFILE for remote nodes. Use `@a`, `@b` and `@c` in place of database names. The founder issues all invitations. Start `pgmms run --peers @a,@b,@c` with the founder first. The worker retries a failed pair after the round while the remaining pairs continue. Use `--once` for a single pass.

## Retry and verification

For managed transport, invite C from A using the same pipeline as for B and change the target service and node label. Run one pass of direct sync to introduce peers. Then start the [managed controller](README.md#transport-tests) as the only polling process.

```bash
pgmms invite --db @a | pgmms join --db @c --node C --from @a
pgmms run --peers @a,@b,@c --once
bash deploy/pgactive/managed.sh run /var/lib/pgmms/relay
```

Version 0.3.0 reports `elapsed_ms` per pair. An interrupted `run --once` returns a failure and attempts to print the pairs it reached. Preserve its output, confirm the process stopped and retry with the same services. Compare per-origin batches and row values ordered by primary key. In the [three-guest trial](../acceptance/three-guests.md), the v0.2.0 run timed out on round six. All nodes had 17 rows and zero pending packets, but different rows were missing. A normal retry delivered three missing copies and the next sent none. All nodes then had 18 matching rows. This run failed the 72-hour gate.

An idle exchange reads each node once. It skips application locks and empty writes when both histories are current and membership needs no update. Gaps inside retained sequences, a receiver ahead of the source or inactive peers cause failure. Keep the history for diagnosis if retries fail. Do not edit positions. Inventory scans grow with retained history and cannot verify row contents.

## Manual decisions

Use the v0.4 development build in a private lab. Back up v0.3.0 databases, stop older workers and repeat `init` on every node with its original label and an existing registered table. This installs the handlers and local audit table without replacing the identity. Start the new worker after all nodes are upgraded. An older binary cannot consume decisions.

Run `pgmms conflicts --db @a` on the founder. The list omits keys and row images. An eligible case has two different writers, one event per transaction and identical parents and old row. Wait for any missing predecessor. Known third contenders or multi-event transactions require further review.

```bash
case_id='replace-with-the-64-character-case-id'
umask 077
review_dir=$(mktemp -d)
pgmms conflicts --db @a --export "$case_id" > "$review_dir/branches.json"
```

Protect this file as business data. It contains both original transactions. Export and decision activity is recorded in the founder's `pgmms.review_log`. After reviewing both versions, use `pgmms resolve --db @a --conflict "$case_id" --keep B` to retain B's **entire row outcome**, including a deletion. Repeating that choice returns the existing decision. A conflicting second choice is refused.

The regular worker propagates the decision. In a manual direct setup, run `pgmms run --peers @a,@b,@c --once`. Check the pending cases and data on each peer. Missing branches cause a wait. A stale decision cannot overwrite a later local revision. Offline writers can still have unseen changes. See the [three-guest test](../acceptance/conflicts.md).

## Preview limits

This preview supports direct transfer and optional pgactive relays. It requires all database credentials on one trusted controller, loads the initial snapshot in memory and retains all history. Use small UTF8 test databases. No defaults, identity, user triggers, RLS, additional unique indexes, foreign keys, partitions, check constraints or unmanaged DDL. Roles, grants and secondary indexes are not cloned. Disjoint updates can merge. Conflicting transactions remain in pgmms.packets and cause a nonzero status. The local status does not certify remote consistency. No automated conflict decisions or production guarantees.
