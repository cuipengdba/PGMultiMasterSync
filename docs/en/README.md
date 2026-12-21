# Installation and local capture

[Home](../../README.en.md) · [中文](../README.md) · [Bidirectional sync](SYNC.md)

Download a Linux amd64 preview from [Releases](https://github.com/cuipengdba/PGMultiMasterSync/releases) and verify the archive against SHA256SUMS with `sha256sum -c SHA256SUMS`. Extract it and put the directory containing `pgmms` on PATH. Set PGHOST, PGPORT, PGUSER and PGPASSFILE or use local socket authentication.

```bash
pgmms doctor --db shop --table public.items
pgmms init --node A --db shop --table public.items
pgmms status --db shop
```

Use the same trusted deployment role each time. The table must already exist, be a permanent ordinary table with a primary key and use supported built-in scalar types. Repeat init for each table. The command takes a short table lock. Existing rows stay in place. Inserts, updates and deletes after registration produce JSONB row images. Changes to primary keys and TRUNCATE are blocked. The local event ID is not a commit watermark.

Only grant DML permissions to writers. Protect the event log as you protect business data and budget for its growth. There is no automatic pruning. If status exits with 1, stop writes and investigate. Restoring a trigger cannot recreate missing history. Exit code 2 indicates incorrect arguments.

## Transport tests

The [six-instance test](../../tests/relay.sh) uses three business databases and three pgactive 2.1.10 relays in one isolated Linux container. With C and its relay offline, A and B each inserted 5,000 rows, updated one and deleted one. After restart, the worker delivered the backlog via pgactive with the original C identity. All three nodes had 10,001 rows and matching digests. A separate WAL removal test forced direct recovery, including an insert, an update and a delete originating on C. [Results](../../deploy/pgactive/README.md) cover this container only. Automatic relay rebuild, switching back to pgactive and independent guest testing remain open.
