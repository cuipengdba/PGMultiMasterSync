# Schema changes while a writer is offline

[中文](../MIGRATIONS.md) · [Setup](README.md) · [Test results](../acceptance/migrations.md)

This feature is experimental in **v0.7.0-dev**. Before the first migration, back up each database, archive and configuration, stop old sync processes and upgrade all tools together. On every v0.6.0 database, repeat `init` with its original label and one registered table. For example, run `pgmms init --db @a --node A --table public.items` on A. Check that each database reports `layout_ok`, `migrations_ok` and `history_ok` as true, with `ddl_revision` at zero. Resume the existing controller. Use only upgraded clients thereafter.

The founder A can now submit changes while C is disconnected. For a table with a non-key `note varchar(12)`, prepare clients for the new name and check dependent views first.

```bash
cat >001-items.sql <<'SQL'
ALTER TABLE public.items RENAME COLUMN note TO title;
ALTER TABLE public.items ALTER COLUMN title TYPE varchar(80);
ALTER TABLE public.items ADD COLUMN extra text;
SQL
pgmms migrate --db @a 001-items.sql
pgmms status --db @a
```

A successful receipt confirms the local transaction on A. Repeating the same filename and normalized operations returns the original revision with `applied=false`. Do not reuse the filename for another plan. Direct groups can use `pgmms run --once --peers @a,@b,@c`. Keep using the existing controller for managed groups. Only A can supply missing migrations. B and C can still exchange data at the same revision while A is offline.

On reconnect, C seals its pending writes and applies the entire missing sequence in a single local transaction. Original packets remain intact. Column IDs carry old values through renames and keep a new column with the old name separate. Check the revision, receipts and conflicts on every member. A same-column edit may need [manual resolution](SYNC.md).

## Verification

Three isolated Linux VMs upgraded from v0.6.0, reconciled four revisions and finished with ten packets and ten matching receipts per member. A separate networkless container ran three PostgreSQL business clusters and three pgactive relays. After a stopped member returned, its old edit and the new same-name field both survived. The controller restored a missing legacy packet using its archive and receipt without another delivery. Reproduce the relay test with `make managed-test PGMMS_SCENARIO=ddl PGACTIVE_BUNDLE=/path/to/pgactive-lab-linux-amd64.tar.gz` and a compatible local build.

## Limits

Use one to 32 semicolon-separated `ALTER TABLE schema.table` statements per file, at most 64 KiB. Use simple unquoted ASCII identifiers. Comments, expressions and client commands are rejected. The filename stem starts with a letter or digit and accepts letters, digits, underscores and hyphens up to 63 characters, followed by `.sql`.

- Add nullable columns without defaults using smallint, integer, bigint, text, boolean, uuid, date or varchar(n).
- Rename non-key columns. Widen smallint to integer or bigint, integer to bigint, or a bounded varchar to a longer varchar or text.
- Each local migration takes exclusive locks on all tracked tables with a five-second lock timeout. Type changes can rewrite large tables. Plan a maintenance window. A failed step rolls back the pending sequence locally. Correct the dependency or lock issue and retry. Other databases may already be ahead.
- The table set is fixed after the first migration. There are no compatibility views. Preserve all historical packets and the migration ledger. Dropping columns, narrowing, adding NOT NULL and changing primary keys remain unsupported.

## Local layout changes

On the same registered revision, unexpected physical column changes block writes to that table. The receiver holds the entire affected transaction, including writes to other tables. Dependent edits wait. Independent transactions still move in both directions. A broken trigger, replaced table or invalid ledger still stops the link.

Inspect `layout_ok`, `schema_holds` and the nonzero sync result with `blocked_tables`. Run `pgmms conflicts --db @c` on the affected member. For a sensitive, audited export use `pgmms conflicts --db @c --export "$hold_id"` in a protected environment. The export includes the original transaction and both column layouts. Repair the actual schema after verifying the data. The next round retries repaired tables even with no new packets. A same-name replacement does not qualify. Existing development groups also need to repeat `init` once per member. See the [three-VM test](../acceptance/isolation.md).
