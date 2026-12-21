# Roadmap

[中文](ROADMAP.md) · [Milestones](https://github.com/cuipengdba/PGMultiMasterSync/milestones)

| Version | Acceptance target |
|---|---|
| 0.1 | Register local tables safely and preserve transaction boundaries, rollback, NULL and large values. |
| 0.2 | Bootstrap an empty peer, exchange whole transactions, deduplicate retries and isolate conflicts. |
| 0.3 | Reconnect three writable nodes and catch up 10,000 offline writes. Test the isolated pgactive transport. |
| 0.4 | Merge disjoint edits, preserve both sides of conflicting edits and track deletes. |
| 0.5 | Recover both sides after confirmed WAL loss from durable history and verified archives. |
| 0.6 | Restore unintentional membership loss, fence old instances and respect administrative retirement. |
| 0.7 | Migrate offline writes across schema versions without silent lossy conversions. |
| 0.8 | Compare against a shared baseline and repair proven differences. |
| 0.9 | Test deployment, observability, upgrades, rollback, network partitions and resource pressure. |
| 1.0 | Publish signed artifacts, measured limits and operating procedures after the release gates pass. |

The stable release requires real multi-host Linux tests, 72 hours of continuous operation, the twelve [recovery scenarios](docs/design.md#10-开发与验收) and documented recovery limits. Preview milestones do not establish production readiness.
