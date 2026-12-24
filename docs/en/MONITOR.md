# Read-only monitoring and alerts

[中文](../MONITOR.md) · [Capacity and limits](CAPACITY.md)

The development monitor reports `native-replication` when a business database contains pgactive or a registered table is a built-in subscription target. If identities match, both directions involving that peer report the same state and omit `missing_deliveries` and the corresponding Prometheus gauge. Other pairs keep their own backlog estimates. When pgactive is present, the monitor skips the transfer manifest for that database to [keep peer statistics readable](../acceptance/native.md#业务库新增-pgactive-后的巡检). Check `inbound_subscription` in the table list from `pgmms status --db @a`. The monitor omits subscription names and connection strings.

The v0.9.0 preview package adds a separate `pgmms-monitor` binary. Put it next to `pgmms` on PATH. Use the same services and database registration role. Both direct and managed groups are supported. No controller token is needed. The monitor never seals, delivers, resolves, migrates or repairs data.

```bash
export PGSERVICEFILE=/etc/pgmms/pg_service.conf
export PGPASSFILE=/etc/pgmms/pgpass
export PGMMS_PEERS=@a,@b,@c
pgmms-monitor
pgmms-monitor --format prometheus
```

List every active member. The default is `@a,@b,@c`. Use `--peers` to override it with simple database or service names. Set `PGMMS_ARCHIVE` on the controller under the archive owner's account to include filesystem capacity. Without this setting the archive state is `disabled`. Polls use up to four concurrent connections with a shared database deadline of 15 seconds. Override with `--timeout 30s`.

| Exit | Meaning |
| --- | --- |
| 0 | No alerts in this sample |
| 1 | Alert or incomplete sample. Keep the report, including readable members |
| 2 | Invalid arguments. See `pgmms-monitor --help` |

## Check local packets

In the development build, `pgmms status --db @b` and `pgmms-monitor` recompute the digest of each stored packet in a read-only snapshot. Each check covers the group, origin, batch, transaction ID, receipt state, reason and ordered event IDs. No configuration change is needed. After a restore, check the restored node first, then sample all peers.

| Field | Meaning |
| --- | --- |
| `missing_packets` | Receipts without a local packet |
| `invalid_packets` | Stored packets that fail verification, including packets with a missing receipt |
| `history_ok` | Both counts are zero, the local sequence is contiguous, and the receipt trigger and local batch counter pass their checks |

Either nonzero count causes exit 1. For matching identities and schemas, directions involving the affected member report `history-gap` and omit backlog counts. Prometheus exposes `pgmms_invalid_packets{peer="2"}`. A legacy installation without ordered receipt IDs reports `invalid_packets` as `null` and omits the gauge for that peer. Check its upgrade history.

Each poll reads the retained packet bodies. Measure sampling time with representative history and large fields before setting the interval and `--timeout`. Preserve the evidence and [distinguish missing from inconsistent packets](../acceptance/replay.md#read-only-packet-checks). Never edit receipts, replay files directly or reset counters.

## Monitor after retirement

In the development build, `pgmms status` reports `membership_ok` for the local membership record. The local writer and founder must be active. Member states must agree with the recorded retirement. A managed group retains all three entries.

After completing [permanent retirement](MEMBERSHIP.md#permanent-retirement) of C, keep the controller's three services configured. Select the two survivors for this check.

```bash
pgmms-monitor --peers @a,@b
```

The monitor contacts A and B only. Inconsistent active sets, retirement targets or task IDs produce `identity-mismatch`. Different counts for C's batches produce `history-gap`. Equal counts with different digests produce `history-diverged`. Both directions report the failure, omit backlog counts and return an overall exit code of 1. JSON and Prometheus output omit the retired ID and task ID.

An identical loss on A and B can leave this report healthy. For retirements performed with the development controller, run [`verify-retirement`](MEMBERSHIP.md#retired-writer-history) to check each copy against the recorded digest. The controller also checks the digest before each round.

Keep all active writers in the list during an outage or an unexplained removal. The monitor reads the business databases. Consult the controller logs for the cause of a relay removal.

## Read a report

Members are numbered from 1 in configuration order. Keep the order stable. The output omits connection details, database and service names, UUIDs, row values and filesystem paths.

- A member with `readable=false` has no usable sample. Check connectivity, timeout, client installation and role privileges. Treat missing metrics as unknown.
- `unsealed_transactions` counts distinct committed local transactions awaiting sealing. Age starts at capture time, including any time before commit. `outbox_events` includes retained events and is not a queue depth.
- `missing_deliveries` counts sealed batches missing at each target. Check `waiting` and `conflicts` separately for received but unapplied packets.
- For `history-gap` or `history-diverged`, preserve both histories. Review [receipt recovery](RECOVERY.md) and [stale restores](BACKUP.md). For `receiver-ahead` or `identity-mismatch`, resample and check endpoints, group, founder, owner and generation.
- Review [migrations](MIGRATIONS.md) on a schema mismatch, schema hold or conversion hold. Inspect unresolved cases with `pgmms conflicts --db @a`.
- The development build uses the higher of block and inode usage for `archive_state`. When the filesystem reports an inode total, `pgmms_archive_available_inodes` and `pgmms_archive_inode_used_percent` show file capacity. `pgmms_archive_used_percent` still measures blocks.
- Archive usage at 70%, 85% and 95% enters `warning`, `high` and `protected` respectively. All three raise alerts. Restore the mount or permissions for `unavailable`. Preserve the original files.

Each database supplies one read-only repeatable-read snapshot. Independent sampling can briefly show lag or a receiver ahead of its source. The development build checks the stored digests of the batches shared by each source and receiver. When positions differ and both histories are nonempty, it makes one more read-only query per member holding a longer history. All comparisons on that member share the query and the original deadline. The monitor verifies the longer history up to the first snapshot, ignoring newer appends. A changed identity or history, a timeout, or a missing proof during this check leaves the direction `unknown` without a backlog count.

For example, a restored C might reuse batch 2 and publish batch 3 while A still has the original batch 2. The monitor then reports `history-diverged` for C to A and omits the lag metric. See the [physical restore rehearsal](../acceptance/backup.md). Cross-node comparisons use stored digests. Check the actual business rows separately. Monitor the worker process independently, especially when idle. A nonzero exit never authorizes a rebuild.

## Optional one-minute polling

For Linux systemd with an existing node_exporter, run from the extracted package after configuring the dedicated `pgmms` account. Check the target files first. Give the exporter read access only to the metrics directory and files, never the password file.

```bash
sudo install -m 0755 pgmms-monitor /usr/local/bin/
sudo install -D -m 0755 deploy/monitor/collect.sh /usr/local/lib/pgmms/collect.sh
sudo install -d -m 0750 -o pgmms -g pgmms /var/lib/pgmms/metrics
sudo install -m 0644 deploy/systemd/pgmms-monitor.{service,timer} /etc/systemd/system/
sudo systemctl daemon-reload
sudo systemctl enable --now pgmms-monitor.timer
```

The collector validates a temporary file before atomically replacing `pgmms.prom`. It publishes alerts even on exit 1, which systemd records as a failure. Invalid samples leave the last file in place. Set [node_exporter's textfile directory](https://github.com/prometheus/node_exporter#textfile-collector) to this path. Adapt the `pgmms` scrape job name and wait times in the [example rules](../../deploy/monitor/alerts.yml), then validate the [alerting rules](https://prometheus.io/docs/prometheus/latest/configuration/alerting_rules/) before loading them. Always check for stale or missing samples.

## Test alert delivery and recovery locally

From a source checkout on Linux amd64, use Go, Docker, a verified package built from the same revision and a directory containing trusted Linux amd64 executables named `prometheus`, `promtool`, `node_exporter` and `alertmanager`. The container's `postgres` user needs read access to the package and permission to execute the tools.

```bash
make alert-test PGMMS_PACKAGE=/path/to/package.tar.gz ALERT_TOOLS=/path/to/tools
```

The test creates two PostgreSQL 18 databases in a disposable container with external networking disabled. It uses the binaries, collector and rules from the package. After Prometheus reads a healthy sample, the test moves an empty archive directory aside. The collector must exit 1 and publish the failed sample. The test waits for a local webhook to receive `PGMMSArchiveUnavailable`, restores the directory and checks for a healthy sample and a resolution with the same fingerprint.

The development test also fills a separate inode pool while block usage stays at 0%. At 95% inode usage it expects a distinct `protected` alert. Releasing the placeholder files must resolve the same fingerprint.

The final case removes the metrics file while node_exporter is running. The target still reports `up=1`. The test waits for the two-minute interval in the packaged rule, checks for `PGMMSSampleUnavailable`, collects a fresh sample and verifies the resolution. All listeners use loopback. No one is paged. Check timers, access permissions and notification routing separately in your deployment.

Two runs passed on 2026-12-22 UTC using the [70c2220](https://github.com/cuipengdba/PGMultiMasterSync/commit/70c22203368d1af219f5976bd84acda979c09369) development package with PostgreSQL 18.7, node_exporter 1.12.1, Prometheus 3.13.5 and Alertmanager 0.35.1. In both runs the missing-sample notification arrived about 123 seconds after file removal. The test groups notifications by alert name, job and instance and expects one alert per message. With resolution notifications disabled, the test timed out and exited 1 as expected even though the metrics returned to normal.
