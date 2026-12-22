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

## Limits

Use a trusted dedicated account. Protect the controller files and connection configuration. The controller UUID identifies the deployment and is not a secret. The endpoint check cannot distinguish a full physical replacement at an identical endpoint. Cross-controller consensus, automatic certificate revocation, founder retirement, takeover after loss of the controller directory and recovery without trusted history are outside this preview.
