# Managed membership and recovery

[Transport](README.md#transport-tests) · [中文](../MEMBERSHIP.md) · [Archives](ARCHIVE.md)

Three business databases keep the original changes. A single Linux controller runs three dedicated pgactive relays. The controller can rejoin a relay after a verified maintenance operation. A pgactive `k` flag alone provides no evidence of the operator's intent.

| Condition | Controller action |
|---|---|
| One business database is offline | Check relay membership and the other endpoints, exchange their changes directly, then catch up the original member when it returns |
| A relay has stopped with its files intact | Restart the same private instance |
| A slot reports `lost / wal_removed` | Reconcile both sides, check the receipts and packet histories, and record a maintenance task for the affected destination |
| The controller lost the acknowledgment of its own detach | Check the task, the local receipt committed with the detach, the member identities and the generation before resuming the same rebuild |
| A detach has no matching proof | Preserve local writes and stop automatic rebuilding. Investigate the original instance and operator records |
| A member was explicitly retired | Exclude that member permanently. The two survivors continue exchanging changes directly |

### Distinguish disconnection from an unrecorded detach

When a known relay has status `k` and the active generation has no maintenance record, the development controller logs `detached member without maintenance record, synchronization paused`. A and B pause direct exchange even if business database C also becomes unreachable. Local writes continue. Watch pending changes and available disk space.

Preserve the original controller directory, logs and backups. Check operator records and instance identities. A restart cannot establish why a member was removed. Avoid editing `pgactive_nodes`, deleting state or issuing another invitation. Controller-initiated recovery from WAL loss still uses the original maintenance record and receipt.

## Initial setup

[Enroll three writers](SYNC.md), with the founder first. Use stable libpq services and a deployment role that can execute `pg_catalog.pg_control_system()`. Configure `PGSERVICEFILE` and `PGPASSFILE`, then run the following command from the extracted package.

```bash
export PGMMS_PEERS=@a,@b,@c
bash deploy/pgactive/managed.sh run /var/lib/pgmms/relay
```

The controller pins the service order, group UUID, business UUIDs and an endpoint fingerprint derived from the PostgreSQL system identifier, database OID, database name, server address or socket directories, and port. Each transfer checks the local controller binding and generation in its own transaction. Run only this controller for the group. Use `pgmms status --db @c` to inspect `local_state`, `identity_ok` and `generation`. A direct database starts at generation zero.

## Upgrade from v0.5.0

Pause writers, finish syncing on the old release, check for unresolved transactions, and stop the previous controller. Back up all three databases, the archive and the relay directory. Upgrade all members together. Run `init` on each database with the original node name, deployment role and registered table. For example, use `pgmms init --node A --db @a --table public.items` on A. Backfill the archive if needed.

For an existing healthy managed group, run the following once with the original service order, account and directory. Wait for all six slots to become active before retrying a pending bind. New groups bind automatically.

```bash
bash deploy/pgactive/managed.sh bind /var/lib/pgmms/relay
```

Verify all three identities and the generation before resuming the controller and writers. Preserve the same directory after interruptions. Investigate any identity mismatch before proceeding.

## Permanent retirement

Use only for a deliberate permanent removal of a non-founder. Stop writes, wait for convergence, shut down the foreground controller and back up the group. All three databases must be available. The following example permanently retires `@c`.

```bash
bash deploy/pgactive/managed.sh once /var/lib/pgmms/relay
bash deploy/pgactive/managed.sh retire /var/lib/pgmms/relay @c
bash deploy/pgactive/managed.sh run /var/lib/pgmms/relay
```

The controller records an intent, fences the old sockets, and persists the same retirement ID in all three databases. After interruption, use `once` or `run` in the original directory to finish the job. Keep all three service names configured. Once retirement completes, only the two survivors are contacted. C retains its history and any subsequent local writes. Disable its application writers and revoke its old credentials separately.

### Retired writer history

For a new retirement, the development controller checks the packets and receipts for C on all three databases. The batches must be contiguous, agree on all three copies and match C's counter. Before fencing the group, the controller saves the batch count and a digest of the ordered receipts in a `retire-v2` record in its private `retirement` file. Protect and back up the directory independently. Retries use the original record.

Each `once` or `run` round compares both surviving copies with that record automatically. Both directions pause even if A and B lose the same final packet and receipt or replace them with identical incorrect copies. To check the history while the controller runs, use the existing account, service order and directory.

```bash
bash deploy/pgactive/managed.sh verify-retirement /var/lib/pgmms/relay
```

This read-only check contacts only A and B. A successful check returns a result such as `{"ok":true,"survivors":2,"retired_batches":2}`. It requires all packets and performs no repairs. Older `retire` records still allow synchronization. They lack the original digest, so this check fails. Verify those groups against independent backups.

After C retires, A and B should hold the same final batch from C. The development build checks both copies before sealing and sending new transactions. A missing packet can still be [restored from the archive](ARCHIVE.md) against a matching receipt. If the receipt disappeared too, both local histories can look contiguous.

| Sync result | Meaning |
| --- | --- |
| `retired history does not match retirement audit` | A surviving copy differs from the controller record or a packet is missing during read-only verification. Check receipts and archives. |
| `retirement-mismatch` | Retirement target, task or surviving membership differs. The controller can also stop earlier with `retirement proof mismatch` when checking its own record. |
| `retired-history-gap` | The surviving copies have different batch counts for the retired writer. One side may have no batches left. |
| `history-diverged` | A shared history digest differs, including equal-length histories from the retired writer. |

Pause application writes and preserve both databases, the controller directory, backups and archives. On isolated copies, reconcile the final batch at retirement with the packets and receipts. Keep retired relays fenced. Avoid editing receipts or resetting counters. After restoring consistent history, check both directions and [monitor the survivors](MONITOR.md#monitor-after-retirement). Database comparisons alone miss identical losses. Keep independent backups for recovery even when the controller holds a digest.

## T05 clone and reconnect test

Run this test only on disposable databases. The [test script](../../tests/membership-clone.sh) copies C into another database on the same server. The copy has the same logical member, group, controller and generation, but a different database OID. The controller and direct sync in both directions reject the copy before it can publish. When the original C writes a different value under the same key, all six pgactive paths resume. The three original databases agree on 7 rows, 7 versions, 6 packets and 6 receipts. A second attempt with the copy still fails. Both container setups passed, including the lab entry point. Validation across three guests is pending.

```bash
make managed-test PGMMS_SCENARIO=clone PGACTIVE_BUNDLE=/private/pgactive-lab-linux-amd64.tar.gz
```

For `--lab`, prepare three fresh instances with empty databases named `pgmms_recovery_demo`. Set `CASE_DATABASE` to this name and configure services a, b and c in `PGSERVICEFILE`. Prepare a separate service file owned by the test account, mode 0600, with only the database name for c changed to `pgmms_recovery_demo_copy`. Set `PGMMS_CLONE_SERVICEFILE` to its absolute path. Allow the test account to connect to the copy and create databases on C. The copy must be absent and the source must have no other sessions.

With PostgreSQL 18 tools, pgactive, the absolute paths to `PGMMS` and `PGPASSFILE`, and a fresh private working directory ready, run `PGMMS_SCENARIO=clone bash "$script" --lab` where `script` points to [tests/managed.sh](../../tests/managed.sh) in the checkout. The test leaves the databases and copy for inspection. Remove the test resources and revoke temporary access after review. See the [recorded results](../acceptance/membership.md).

## Limits

Use a trusted dedicated account. Protect the controller files and connection configuration. The controller UUID identifies the deployment and is not a secret. The endpoint check cannot distinguish a full physical replacement at an identical endpoint. Cross-controller consensus, automatic certificate revocation, founder retirement, takeover after loss of the controller directory and recovery without trusted history are outside this preview.
