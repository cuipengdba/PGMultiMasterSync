# Managed endurance test

[中文](../SOAK.md) · [Network rehearsal](../acceptance/managed-network.md) · [Acceptance matrix](../ACCEPTANCE.md)

Use three disposable PostgreSQL 18.7 databases on separate Linux hosts or isolated VMs. A also runs three local pgactive 2.1.10 transport instances. Never run this test against business databases.

## Run

Follow the [network rehearsal](../acceptance/managed-network.md) to prepare the dedicated network, services, connection timeouts and new private directories. Install Python 3 and GNU tools on A. Match the binary and scripts to the candidate commit. Check free space and arrange an independent management channel and cleanup for temporary network rules.

Start in a persistent session on A. Use one controller only. The default workload interval is 120 seconds and the minimum duration is 259200 seconds.

```bash
umask 077
bash "$SOURCE_DIR/tests/network.sh" --soak >run.log 2>&1
```

When A writes `ready`, block only database traffic from A and B to C's lab port. Create `cut` on A. Confirm that B gets no response from `pg_isready`. In C's private directory, set the same `CASE_DATABASE`, local socket and port. Set `C_SYSTEM_ID` from A's `ready` file and run `bash "$SOURCE_DIR/tests/network.sh" --isolated "$C_SYSTEM_ID"`. Restore connectivity immediately after C succeeds and A creates `offline`. Always remove temporary rules on failure.

Leave the harness running. It checks writes during recovery and all six directions. It then stops the controller and relays, restarts the original generation from the same directory and verifies an idle round and the initial state. The full 72-hour clock starts after these checks.

## Three-VM rehearsal on 2026-12-22

The first attempt stopped before timing began. PostgreSQL accepted connections before the replication slots became active. The controller now polls briefly when it has just started a transport instance and the complete group is verified. It stops polling on loss or an unknown state.

The second run used three fresh databases and the same PostgreSQL 18.7 and pgactive 2.1.10 versions. After the partition and restart, three samples completed 18 pgactive deliveries over 84 seconds. Each member had 614 rows, 46 applied packets and 10 tombstones. This short run does not count toward 72 hours.

## Evidence

Keep `rounds.jsonl` and `worker.log` from the partition, plus `soak.jsonl` and `soak-worker.log` from the timed phase. Each sample in `run.log` includes UTC, elapsed time, time to idle, free space on A and data, version and packet digests.

Each node inserts two rows, updates one and deletes the other in one transaction per sample. Require exactly one archived pgactive delivery per direction and a subsequent full idle round. After sample `n`, each member must have `605 + 3n` rows, `37 + 3n` applied packets and `1 + 3n` tombstones. The harness checks every key and value, event counts, packet bodies, receipts, versions, membership and migration ledger.

An unexpected route, duplicate, disconnection, controller exit, digest mismatch, a 120-second idle deadline breach or a sampling gap over the interval plus 120 seconds fails the run. Less than 1 GiB free on the controller filesystem also stops this experiment.

Preserve original reports, timestamps, exit status and checksums. Require an uninterrupted run, unchanged software, a successful exit and the full duration. Revoke temporary access and credentials at the end. Short runs with `SOAK_SECONDS` and `SOAK_INTERVAL` (30–300 seconds for the interval) are rehearsals only. The original [steady-state harness](../../tests/soak.sh) remains available separately.

## Interrupted run and recovery

The [three-guest incident record](../acceptance/soak-recovery.md) covers a controller report timeout on sample 37. All three guests experienced high I/O pressure. A received 148 packets. B and C each received 147. Local ledgers and receipts were valid on every member even though the business rows differed. The run exited with code 1 and contributed no time to release acceptance.

After clean shutdown, the original disks were retained and the same guests booted from three standalone SSD copies. Nine identity and data checks matched each guest's own pre-shutdown state. The operator restarted the original controller. It sent one missing transaction in each direction between B and C over pgactive. The next round was idle. All members matched at 716 rows, 112 tombstones, 148 packets, 148 receipts and 1,053 events.

A fresh group started timing at 2026-12-22 16:36:56 UTC using [70c2220](https://github.com/cuipengdba/PGMultiMasterSync/commit/70c22203368d1af219f5976bd84acda979c09369). The restart and first sample passed. Full acceptance requires the complete 72-hour record.
