# Deployment scope and capacity planning

[中文](../CAPACITY.md) · [Monitoring](MONITOR.md) · [Evidence](../ACCEPTANCE.md)

The lab uses Linux amd64, PostgreSQL 18.7 and three Ubuntu 24.04 VMs sharing one physical host. Managed mode uses three business members and three independent pgactive 2.1.10 transports on one controller. Larger writer groups, controller high availability, regional latency and independent hardware failures remain unverified.

- [Managed partition](../acceptance/managed-network.md) lasted about 25 seconds. The two pairs involving C delivered 45 transactions in 4.856 seconds of combined pair time. From the first successful probe to verified idle took 25 seconds.
- [Early VM tests](../acceptance/managed-t01.md) used two vCPUs and 2304 MiB per guest. The [16-client reconnect test](../acceptance/reconnect.md) used a three-CPU, 1536 MiB container. The concurrency figure counts clients, not writers.
- [Archive pressure tests](../acceptance/pressure.md) measured 75%, 87% and 95% usage on a 16 MiB temporary filesystem. At 95% new archive writes stopped and existing history survived. The development build also checks inode availability. Budget one inode per new packet or baseline.

These observations do not establish production limits, sustained throughput or recovery objectives.

## Catch-up with writes

Three independent container runs started with four rows and three packets per database. Each of three concurrent clients submitted 257 transactions with two rows each. Each row held an integer key and a 128-byte text value. The 257th transaction forced another export beyond the 256-packet page. One transaction sent to two targets counts as two deliveries.

A failed controller connection to C left C writable. The three clients generated 1,542 pending deliveries. A and B exchanged 514 directly. C retained 257 unsealed transactions, accounting for half of the 1,028 deliveries still due. Counting only sealed packets would miss them.

Once C had received A's last batch, A committed an update and a delete together. The test checked that C had yet to receive B's inserts. The first restored round delivered all 1,028 queued copies through pgactive. The next delivered A's new transaction to both peers. All six directions were idle on the third round.

| Run | Load (s) | Isolation window (s) | First round (s) | Caught up (s) | Idle round (s) | Verified (s) | Deliveries/s | Archive bytes |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 1 | 0.53 | 6.94 | 13.30 | 19.46 | 5.73 | 31.84 | 52.9 | 545350 |
| 2 | 0.42 | 5.35 | 13.41 | 18.64 | 7.11 | 31.95 | 55.3 | 545350 |
| 3 | 0.38 | 5.01 | 12.19 | 19.75 | 4.88 | 29.93 | 52.2 | 545350 |

The isolation window includes client runtime, sampling and the direct round. The connection failure was injected only for that round. First round, caught up and verified times all start at reconnection. Catch-up ends with the second round. Verification also includes the idle round and data checks. The median catch-up took 19.46 seconds, or 52.9 deliveries/s including the new write. The net rate was 52.8 deliveries/s using the original backlog of 1,028.

Each run used three PG18.7 business clusters and three pgactive 2.1.10 transports in a fresh Linux amd64 container with a three-CPU quota, 3000 MiB memory limit, 2800 MiB tmpfs and local sockets. The shared host also ran a separate VM soak test. All three databases matched the expected 1,545 rows and agreed on schema, packet, receipt and version digests. Each verified 775 archive files. [Test details and hashes](../acceptance/catchup.md) · [Three-VM partition](../acceptance/managed-network.md)

To reproduce from a source checkout, prepare the [test extension bundle](../../deploy/pgactive/README.md#在隔离容器复现) for the pinned image and run the following command.

```bash
make managed-test PGMMS_SCENARIO=catchup PGACTIVE_BUNDLE=/path/to/pgactive-test.tgz
```

The final `catchup` line reports milliseconds and logical archive bytes. Use a successful exit and the full set of data checks before comparing measurements.

## Measure your workload

Record idle, peak and recovery periods with a fixed sampling interval. On each database, `metadata_bytes` includes regular tables in the `pgmms` schema, their indexes and TOAST. Measure business data, WAL, archive, backups, logs and the three transport directories separately. Allow for overlap between old and new generations, baselines and emergency operations.

Estimate headroom per filesystem from peak net growth. For example, 60 GiB used on a 100 GiB volume growing by 2 GiB per hour leaves roughly five hours until the 70% warning. Use measured rates for deployment.

For each direction divide the fall in backlog by the elapsed time to measure net drain under continued writes. Only a sustained positive drain gives a useful estimate of time to catch up. Check waits, conflicts and receipts afterwards.

Polling scans retained packets and events and sorts digests by origin. Start with one sample per minute and measure CPU, I/O, query times and lock waits. Adjust stale-sample alerts if the interval changes. The monitor never removes history.

Physical restore has covered one direct member. Incompatible DDL can be staged and held for review. Arbitrary narrowing and drops cannot be assumed lossless. The 72-hour test has not yet passed.
