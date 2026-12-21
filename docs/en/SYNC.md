# Two writable databases

Use a disposable PG18.7+ installation, psql and the Linux amd64 preview. Run as a trusted test role.

```bash
set -euo pipefail
createdb demo_a
createdb demo_b
psql -X -v ON_ERROR_STOP=1 -d demo_a -c 'CREATE TABLE public.items(id bigint PRIMARY KEY, name text, stock integer)'
pgmms init --db demo_a --node A --table public.items
pgmms invite --db demo_a | pgmms join --db demo_b --node B --from demo_a
psql -X -d demo_a -c "INSERT INTO items VALUES (1,'tea',12)"
psql -X -d demo_b -c "INSERT INTO items VALUES (2,'coffee',20)"
pgmms sync --db demo_a --peer demo_b
pgmms sync --db demo_a --peer demo_b
```

Expect two rows on each side and zero new transactions in both directions on the second pass. The one-use token expires after ten minutes. Supply it through a pipe. Bootstrap requires an empty destination. If bootstrap fails after token redemption, preserve both databases and inspect membership before retrying.

Use [libpq services](../../configs/pg_service.conf.example) with verified TLS and protected PGPASSFILE for remote nodes. Use `@a`, `@b` and `@c` in place of database names. The founder issues all invitations. Start `pgmms run --peers @a,@b,@c` with the founder first. The worker retries a failed pair after the round while the remaining pairs continue. Use `--once` for a single pass.

This preview uses direct psql transport, requires all database credentials on a trusted controller, loads the initial snapshot in memory and retains all history. Use small UTF8 test databases. No defaults, identity, user triggers, RLS, additional unique indexes, foreign keys, partitions, check constraints or unmanaged DDL. Roles, grants and secondary indexes are not cloned. Disjoint updates can merge. Conflicting transactions remain in pgmms.packets and cause a nonzero status. The local status does not certify remote consistency. No automated conflict decisions or production guarantees.
