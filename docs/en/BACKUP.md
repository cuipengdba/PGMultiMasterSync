# Physical backup and restore of a writable member

[中文](../BACKUP.md) · [Three-VM rehearsal](../acceptance/backup.md) · [Missing packets](RECOVERY.md)

This procedure covers the v0.9 development build, PostgreSQL 18.7 and direct synchronization. Releases through v0.8.0 lack these cross-node history checks. See [managed recovery](../../deploy/pgactive/README.md) for transport instances.

**Keep the original database for ordinary restarts.** If it is intact, let the worker resume. Restore a backup only when necessary. A stale backup can lose commits that never left that member.

## Back up each writable member

Use PostgreSQL 18 tools and private connection settings. This example assumes a fresh directory outside the data directory, no external tablespaces, replication privileges and two available WAL sender slots.

```sh
umask 077
pg_basebackup -D "$BACKUP_DIR" -X stream --manifest-checksums=SHA256
pg_verifybackup "$BACKUP_DIR"
```

Secure the backups and manifests, continuous WAL archive, packet archive, controller state and service configuration separately. Record the recovery point, evidence of subsequent commits and these identifiers for each node.

```sql
SELECT system_identifier, node_id, group_id, pgmms.transfer_digest()
FROM pg_control_system(), pgmms.node, pgmms.mesh;
```

[`pg_basebackup`](https://www.postgresql.org/docs/18/app-pgbasebackup.html) streams the WAL needed for the backup. Cover later local commits independently with [continuous archiving and point-in-time recovery](https://www.postgresql.org/docs/18/continuous-archiving.html). Rehearse restores regularly. [`pg_verifybackup`](https://www.postgresql.org/docs/18/app-pgverifybackup.html) alone cannot establish application readiness.

## Restore C while A and B remain available

1. Fence the original C, disable automatic restarts and suspend writes and replication involving C. Keep the old data directory and every branch. A and B can continue synchronizing with each other.
2. Verify a fresh copy with `pg_verifybackup` in isolation before starting it. Review absolute paths, tablespaces, archive commands and access rules to prevent shared storage or accidental exposure. Start only the copy and recover to the chosen point. Check all four identifiers above.
3. Account for all C-only commits, including unsealed transactions. If evidence is incomplete, keep C isolated and locate a more complete backup and WAL. Matching sealed history cannot rule out lost unsealed work.
4. Only after confirming the recovery point and exclusive ownership of the original endpoint, keep application writes fenced and run `pgmms run --once --peers @a,@b,@c` with the development build. **This writes to databases.** Rehearse on isolated copies first. Check each pair's `state` and `reason`.
5. Once all three pairs report `ok`, repeat during a brief write pause. Check that all six directions are idle and reconcile origin positions, receipts, rows, tombstones, versions and unresolved conflicts. Resume writes on C and restart the regular worker only after these checks pass.

| Reason | Action |
| --- | --- |
| `history-regressed` | A fresh inventory could not confirm progress or history moved backwards. Verify endpoints, fence stale copies and check the recovery point. |
| `history-diverged` | Transaction digests differ over a shared range for one origin. Freeze affected writers and retain both branches for reconciliation against independent evidence. Never clear receipts, reset counters or add writes to catch up a stale copy. |
| `history-gap` | Local history or evidence is incomplete. Check [recovery requirements](RECOVERY.md). |

Checks cover the shared prefix of every common origin on each pair. They cannot detect a previously unseen tail, unsealed losses, out-of-band data edits or prevent two live copies from claiming one identity. Validate the entire group. Managed groups require separate controller, endpoint and generation checks. Do not use this direct procedure on a bound group.
