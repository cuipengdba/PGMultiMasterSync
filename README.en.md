# PGMultiMasterSync

[简体中文](README.md) | **English**

[![Version](https://img.shields.io/badge/version-v0.9.0-blue)](CHANGELOG.en.md)
[![PostgreSQL](https://img.shields.io/badge/PostgreSQL-18.7+-336791)](docs/en/README.md)
[![Go](https://img.shields.io/badge/Go-1.25+-00ADD8)](go.mod)
[![CI](https://github.com/cuipengdba/PGMultiMasterSync/actions/workflows/ci.yml/badge.svg)](https://github.com/cuipengdba/PGMultiMasterSync/actions/workflows/ci.yml)

**Multi-master synchronization for PostgreSQL 18 on Linux.** The project aims to preserve writes across network partitions, recover missing transactions and retain both sides of ambiguous conflicts.

[Downloads](https://github.com/cuipengdba/PGMultiMasterSync/releases) · [Documentation](docs/en/README.md) · [Roadmap](ROADMAP.en.md)

## [v0.9.0](https://github.com/cuipengdba/PGMultiMasterSync/releases/tag/v0.9.0) · Deployment and recovery preview

Run `pgmms-monitor --peers @a,@b,@c` on the controller with your existing connection settings to check delivery backlog by direction and outstanding conflicts. Set `PGMMS_ARCHIVE` to include archive space. [Monitoring and alerts](docs/en/MONITOR.md) · [Three-VM outage test](docs/acceptance/managed-network.md) · [Capacity planning](docs/en/CAPACITY.md)

**For a v0.8.0 or v0.9.0 managed group, follow the [upgrade and rollback guide](docs/en/UPGRADE.md).** From v0.7.0, first [upgrade every member](docs/en/RECOVERY.md). Capture a common baseline with `pgmms baseline --peers @a,@b,@c` in your private archive directory while the group is healthy. Set `PGMMS_BASELINE` to its digest to enable automatic recovery when packets, archive copies and source events are missing. The required row versions and original receipts must survive. [Configuration and limits](docs/en/RECOVERY.md) · [Three-guest test](docs/acceptance/repair.md)

The founder can add nullable columns, rename columns and widen supported types with `pgmms migrate`. Returning peers catch up by column ID. Narrowing, retirement and NOT NULL can be [staged and withdrawn](docs/en/MIGRATIONS.md#stage-incompatible-changes). Original columns stay in place.

Write independently to three PostgreSQL databases. One Linux controller manages three local pgactive relay instances. If a business database goes offline, the other two can exchange changes directly. Once the original database returns, the controller replays missing transactions. Use isolated test databases. The 72-hour test is still outstanding.

[Set up writers](docs/en/SYNC.md) · [Configure transport](docs/en/README.md#transport-tests) · [Recovery results](docs/en/README.md#three-writer-recovery) · [Release history](CHANGELOG.en.md)

## Managed transport

Install pgactive 2.1.10 separately on the controller. The archive includes the controller script and an optional source patch. With all three writers enrolled and libpq services configured, run a single controller.

```bash
bash deploy/pgactive/managed.sh run /var/lib/pgmms/relay
```

The controller can rebuild relay clusters after confirmed WAL removal if the members and business histories agree. Unknown memberships or incompatible schemas need investigation.

## Concurrent writes to a row

> **v0.4.0 advisory**　If the worker reports missing transaction history, pause joins and decisions and preserve all databases. Joining with a gap can renumber an old transaction. See the [reproduction](docs/en/SYNC.md#history-gaps).

Disjoint edits can merge. The [history checks](docs/en/SYNC.md#which-changes-can-merge) protect deliberate reversions, reused keys and whole-row decisions from late writes. Run `pgmms conflicts --db @a` to inspect quarantined transactions.

For two single-event writes with a shared base, the founder can select one complete row version. Peers receive that decision through replication. Multi-event transactions and known three-way conflicts stay quarantined. Read the [upgrade instructions](docs/en/ARCHIVE.md#upgrade-from-v040) before changing an existing group.

## Recovering missing transactions

Set `PGMMS_ARCHIVE` to a private directory to [archive packets before transfer](docs/en/ARCHIVE.md). Sync restores a missing packet when its original bytes match the local receipt. Existing groups need a migration and backfill. Incomplete evidence blocks repair.

## Quick start

Install PostgreSQL 18.7 or a later 18.x version, psql, Go 1.25+ and Make. Use a test role with permission to create a database.

```bash
make build
export PATH="$PWD/bin:$PATH"
bash examples/local.sh
```

The local example creates a new `pgmms_demo` database and refuses to reuse it. See the [command guide](docs/en/README.md) for registration, verification and limits.

## Community

[Releases](https://github.com/cuipengdba/PGMultiMasterSync/releases) · [Changelog](CHANGELOG.en.md) · [Security](SECURITY.en.md) · [Contributing](CONTRIBUTING.en.md) · [Code of conduct](CODE_OF_CONDUCT.en.md)
