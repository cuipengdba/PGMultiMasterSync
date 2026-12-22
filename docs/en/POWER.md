# Power loss before the receiver commits

[中文版及完整记录](../acceptance/power.md) · [Sync guide](SYNC.md) · [Lab script](../../tests/power.sh)

On 2026-12-22 a single direct worker on A survived a hard power cut to C. All three Ubuntu 24.04 guests ran PostgreSQL 18.7 on one physical host. Each database instance had a distinct system identifier. The test used checksums, synchronous commits, full page writes and fsync. C used a disposable cluster with a temporary systemd unit. The first setup attempts encountered a missing shared memory segment and an unavailable LLVM library. The successful run used three fresh databases, mmap for dynamic shared memory on C, and JIT disabled on all three instances.

C committed a local update, delete and insert. A changed a different column of the same row, updated a second row and inserted another row in one transaction. A deferred test trigger in C verified all three effects and the receipt inside the receiving transaction, then paused before commit. A separate connection still saw only the earlier committed state. After a checkpoint and a second check, the operator powered off C. A and B continued writing and synchronizing.

The operator powered C back on. PostgreSQL recovered from WAL, and the original polling process finished replay without a new invitation. All three databases matched 50 seconds after the first successful connection probe. This interval includes retry delays and an idle round. After one more write on C, each node had seven rows, six applied transactions, twelve events and six receipts. The data, version and packet digests matched. Offline checksum verification found zero bad checksums in 4,955 blocks.

A separate password rotation test rejected new connections using C's old credentials. A and B remained reachable. The replacement credentials restored all six directions with no additional transactions. When psql reports a connection failure, `doctor`, `init` and `status` now omit the server address and port.

## Reproduction

Run `make integration` for the isolated [container rehearsal](../../tests/power-rehearsal.sh). It forces an immediate PostgreSQL stop on C at the same transaction boundary. A full VM run requires a dedicated disposable guest C with PostgreSQL configured to start at boot. Follow the [lab steps](../acceptance/power.md#复现范围). The lab script never powers off a machine itself.

This test covers one direct worker. Managed transport across hosts, failure of the physical host, full data or WAL volumes, and the 72-hour endurance test remain separate checks.
