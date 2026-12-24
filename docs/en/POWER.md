# Power loss before the receiver commits

[中文版及完整记录](../acceptance/power.md) · [Sync guide](SYNC.md) · [Lab script](../../tests/power.sh)

On 2026-12-22 a single direct worker on A survived a hard power cut to C. All three Ubuntu 24.04 guests ran PostgreSQL 18.7 on one physical host. Each database instance had a distinct system identifier. The test used checksums, synchronous commits, full page writes and fsync. C used a disposable cluster with a temporary systemd unit. The first setup attempts encountered a missing shared memory segment and an unavailable LLVM library. The successful run used three fresh databases, mmap for dynamic shared memory on C, and JIT disabled on all three instances.

C committed a local update, delete and insert. A changed a different column of the same row, updated a second row and inserted another row in one transaction. A deferred test trigger in C verified all three effects and the receipt inside the receiving transaction, then paused before commit. A separate connection still saw only the earlier committed state. After a checkpoint and a second check, the operator powered off C. A and B continued writing and synchronizing.

The operator powered C back on. PostgreSQL recovered from WAL, and the original polling process finished replay without a new invitation. All three databases matched 50 seconds after the first successful connection probe. This interval includes retry delays and an idle round. After one more write on C, each node had seven rows, six applied transactions, twelve events and six receipts. The data, version and packet digests matched. Offline checksum verification found zero bad checksums in 4,955 blocks.

A separate password rotation test rejected new connections using C's old credentials. A and B remained reachable. The replacement credentials restored all six directions with no additional transactions. When psql reports a connection failure, `doctor`, `init` and `status` now omit the server address and port.

## Interrupting recovery a second time

On 2026-12-24 a network-isolated container ran three PostgreSQL 18.7 instances. The controller on A used a separate 16 MiB tmpfs. Making its archive directory read-only stopped both deliveries from A with `archive-unavailable`. At 95% usage the two links reported `archive-space`. The original archive was unchanged. Neither B nor C acknowledged A's new transaction.

After removing only the filler, the same packet reached C three times. A deferred trigger checked the packet digest, row changes and receipt before each commit. On the first two attempts, an independent connection confirmed that the changes and receipt were still invisible after a checkpoint. Each time the harness stopped C immediately. A and B inserted new rows during the first outage. During the second, B updated row 8 and A confirmed it before C restarted.

The worker stayed up throughout both outages. After recovery and another write from C, all three instances had seven rows, one tombstone, seven packets, thirteen events and seven receipts. The original transaction ID and ordered event IDs from C matched every copy. Row, version, packet and receipt digests matched across the group. The test checked all seven archive files against the packet digests and verified offline page checksums on each instance. The final row digest was `d173775c39a93a13c97814cf49fceb4b6298024a2581162b48e5bb6e9f2ffee8`.

The repeat test used immediate PostgreSQL stops. A second VM power cut during recovery is pending. For that test, follow the single-cut prerequisites below and set `POWER_VOLUME` on A to the absolute path of a fresh, empty 16 MiB tmpfs mount with 4096-byte blocks. Keep the work directory on a separate filesystem. Run `bash /path/to/tests/power.sh --lab --repeat`. At both `armed` and `armed-again`, independently check the disposable guest's identity, boot ID and paused receiver before interrupting it. Wait for `offline` and `offline-again`, respectively, before starting C. Collect evidence for both recoveries and the final successful replay before releasing the test volume. A stays online throughout the exercise.

## Check the paused transaction

The PostgreSQL system identifier survives a restart. After each checkpoint the lab script also records a transaction digest next to the signal. Use a second terminal on A with the same test account, directory and environment. Run the matching command immediately before each planned interruption.

| Signal | Read-only check | Wait for this file before starting C |
|---|---|---|
| `armed` | `bash /path/to/tests/power-gate.sh --check armed` | `offline` |
| `armed-again` | `bash /path/to/tests/power-gate.sh --check armed-again` | `offline-again` |

The [check](../../tests/power-gate.sh) matches the instance, node, group, schema fingerprint, postmaster start time, backend and transaction on C. The probe takes a transaction lock only after checking the changes and receipt inside the transaction. An independent reader must still see the old state. The check rejects transactions older than 90 seconds and other active clients. It records only a point-in-time observation. Skip the interruption and preserve the evidence if the check fails, there is a delay, or independent verification of the guest and OS boot ID is unavailable.

The container rehearsal rejects a fabricated digest at the first pause and the previous digest at the second. After catch-up and again after the new write it checks all six distinct directions, rejects a duplicate direction and runs [read-only archive verification](ARCHIVE.md) against each writer.

A separate TCP and SCRAM test used three PostgreSQL 18.7 instances under different Linux accounts in one isolated container. We cancelled the paused statement with `pg_cancel_backend` and left PostgreSQL and the worker running. The retry had the same cluster, postmaster and stage but a different backend and transaction ID. The old digest failed twice, with a successful check of a fresh observation in between. This exercise covered stale signals only.

## Reproduction

Run `make integration` for the isolated [container rehearsal](../../tests/power-rehearsal.sh). It stops PostgreSQL on C twice at the same transaction boundary. A full VM run requires a dedicated disposable guest C with PostgreSQL configured to start at boot. Copy the complete `tests` directory from a single commit to A and use a separate empty working directory. Follow the [lab steps](../acceptance/power.md#复现范围). The lab script never powers off a machine itself.

This test covers one direct worker. Managed transport across hosts, failure of the physical host, full data or WAL volumes, and the 72-hour endurance test remain separate checks.
