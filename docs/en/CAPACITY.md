# Deployment scope and capacity planning

[中文](../CAPACITY.md) · [Monitoring](MONITOR.md) · [Evidence](../ACCEPTANCE.md)

The lab uses Linux amd64, PostgreSQL 18.7 and three Ubuntu 24.04 VMs sharing one physical host. Managed mode uses three business members and three independent pgactive 2.1.10 transports on one controller. Larger writer groups, controller high availability, regional latency and independent hardware failures remain unverified.

- [Managed partition](../acceptance/managed-network.md) lasted about 25 seconds. The two pairs involving C delivered 45 transactions in 4.856 seconds of combined pair time. From the first successful probe to verified idle took 25 seconds.
- [Early VM tests](../acceptance/managed-t01.md) used two vCPUs and 2304 MiB per guest. The [16-client reconnect test](../acceptance/reconnect.md) used a three-CPU, 1536 MiB container. The concurrency figure counts clients, not writers.
- [Archive pressure tests](../acceptance/pressure.md) measured 75%, 87% and 95% usage on a 16 MiB temporary filesystem. At 95% new archive writes stopped and existing history survived. The development build also checks inode availability. Budget one inode per new packet or baseline.

These observations do not establish production limits, sustained throughput or recovery objectives.

## Measure your workload

Record idle, peak and recovery periods with a fixed sampling interval. On each database, `metadata_bytes` includes regular tables in the `pgmms` schema, their indexes and TOAST. Measure business data, WAL, archive, backups, logs and the three transport directories separately. Allow for overlap between old and new generations, baselines and emergency operations.

Estimate headroom per filesystem from peak net growth. For example, 60 GiB used on a 100 GiB volume growing by 2 GiB per hour leaves roughly five hours until the 70% warning. Use measured rates for deployment.

For each direction divide the fall in backlog by the elapsed time to measure net drain under continued writes. Only a sustained positive drain gives a useful estimate of time to catch up. Check waits, conflicts and receipts afterwards.

Polling scans retained packets and events and sorts digests by origin. Start with one sample per minute and measure CPU, I/O, query times and lock waits. Adjust stale-sample alerts if the interval changes. The monitor never removes history.

Physical restore has covered one direct member. Incompatible DDL can be staged and held for review. Arbitrary narrowing and drops cannot be assumed lossless. The 72-hour test has not yet passed.
