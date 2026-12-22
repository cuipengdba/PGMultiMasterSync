# Common baselines and read-only comparison

[English index](README.md) · [中文](../BASELINE.md) · [Recovery](ARCHIVE.md) · [Three-guest results](../acceptance/baseline.md)

Version 0.8.0 adds `pgmms baseline` for small test groups. The v0.7.0 release does not include this command. Save an agreed state while the group is healthy. A later check can identify differences even when packet bodies are missing. Neither operation seals pending changes, advances counters, resolves conflicts or repairs rows.

## Use

Let all active members catch up first. Use the original deployment account on Linux. Use an absolute, owner-only directory with mode 0700 and no symlinks. Omit `--dir` to use `PGMMS_ARCHIVE`. Managed groups require the current controller identity and generation.

```bash
umask 077
dir="$HOME/pgmms-baselines"
mkdir -p -m 700 "$dir"
pgmms baseline --peers @a,@b,@c --dir "$dir"
```

Keep the returned `baseline` digest and its `.baseline` file in separate protected backups. Set `BASE_ID` to that 64-character lowercase digest when checking the same members later.

```bash
pgmms baseline --peers @a,@b,@c --dir "$dir" --check "$BASE_ID"
```

Creation requires every active member exactly once, matching identity, schema history, receipts, values and row versions, and no gaps, pending changes or unresolved work. Repeating a clean observation produces the same ID. A check verifies the file, endpoints, controller generation, membership, schema and the original receipt prefixes. A newer common state can pass. Investigate any scope change before creating a fresh baseline.

Exit code 0 means creation succeeded or the observed members agree. Code 1 indicates differences or a failed check, including connection issues and an inapplicable baseline. Code 2 indicates invalid arguments.

## Report

- `keys` includes the original `tombstones`. `chunks` counts nonempty buckets across the baseline and current observations. `changed_chunks` counts buckets that changed since the baseline. `advanced_keys` counts changes now agreed across all members.
- `history_gap_nodes` counts members with invalid or incomplete history. `receipts_aligned` compares receipt sequences, which may still agree when bodies are missing. `pending_transactions` counts visible unsealed transactions and `unresolved` counts unapplied receipts across members.
- `insert_candidates`, `update_candidates` and `delete_candidates` require a single advanced writer and its own copy of the branch. A delete also requires an earlier live row and an explicit tombstone. `conflicts` counts distinct competing branches. `unknown` includes unexplained absence. No candidate authorizes overwriting or deleting a row.

Each database supplies a repeatable-read observation of rows, clocks, deletion records, receipts and visible pending events. The observations are sequential and do not form a distributed snapshot. Comparison uses up to 256 primary-key hash buckets per table. It scans all rows and transfers all key summaries before inspecting changed buckets. Files store hashes, clocks and sensitive metadata. They cannot restore original rows.

Each database is limited to 16,384 keys including tombstones, 16,384 receipts, 16,384 packets and 16,384 pending transactions. Observations and files are each limited to 64 MiB. Paged scans are pending. For verified recovery and retry, see [recovery from an agreed baseline](RECOVERY.md).
