#!/usr/bin/env bash
# Run as postgres in an isolated PostgreSQL 18 Linux container with --network none.
set -euo pipefail
umask 077

fail() {
    printf 'FAIL: %s\n' "$*" >&2
    exit 1
}

[[ -f /.dockerenv && $(id -un) == postgres && $(ls /sys/class/net) == lo ]] ||
    fail 'Use a disposable Docker container as postgres with --network none.'
bin=${PGMMS:-/opt/pgmms}
[[ -x "$bin" ]] || fail "Missing executable: $bin"

# Never use the image's PGDATA or an inherited remote connection.
unset PGHOSTADDR PGSERVICE PGSERVICEFILE PGOPTIONS
work=$(mktemp -d /tmp/pgmms-test.XXXXXXXX)
export PGDATA="$work/data" PGHOST="$work" PGPORT=15432 PGUSER=postgres PGDATABASE=shop
export PGCONNECT_TIMEOUT=5
cleanup() {
    local rc=$?
    trap - EXIT
    set +e
    if [[ -s "$PGDATA/postmaster.pid" ]]; then
        pg_ctl -D "$PGDATA" -m fast -w stop >/dev/null || rc=1
    fi
    if (( rc != 0 )) && [[ -f "$work/server.log" ]]; then
        tail -n 20 "$work/server.log" >&2
    fi
    if [[ "$work" == /tmp/pgmms-test.???????? && ! -e "$PGDATA/postmaster.pid" ]]; then
        rm -rf -- "$work"
    fi
    exit "$rc"
}
trap cleanup EXIT

sql() { psql -XqAt -v ON_ERROR_STOP=1 -d shop "$@"; }
check() {
    local result
    result=$(sql -c "$2")
    [[ "$result" == t ]] || fail "$1 (got ${result:-no result})"
}
reject() {
    local reason=$1
    shift
    if "$@" >"$work/rejected.log" 2>&1; then
        fail "Unexpected success: $reason"
    fi
}
register() { "$bin" init --db shop --node "$1" --table "$2"; }

initdb -D "$PGDATA" --no-locale -E UTF8 --auth-host=reject --auth-local=trust >/dev/null
cat >>"$PGDATA/postgresql.conf" <<EOF
listen_addresses = ''
unix_socket_directories = '$PGHOST'
port = $PGPORT
wal_level = logical
track_commit_timestamp = on
EOF
pg_ctl -D "$PGDATA" -l "$work/server.log" -w start >/dev/null
createdb --maintenance-db=postgres shop
sql <<'SQL'
CREATE TABLE public.items (id bigint PRIMARY KEY, payload text, note text);
ALTER TABLE public.items ALTER COLUMN payload SET STORAGE EXTERNAL;
INSERT INTO public.items VALUES (1, 'existing', NULL);
CREATE TABLE public.positions (warehouse int, sku int, PRIMARY KEY (sku, warehouse));
CREATE TABLE public.no_key (id bigint);
CREATE ROLE app_writer LOGIN;
GRANT USAGE ON SCHEMA public TO app_writer;
GRANT SELECT, INSERT, UPDATE, DELETE, TRUNCATE ON public.items, public.positions TO app_writer;
SQL

"$bin" doctor --db shop --table public.items >/dev/null
reject 'table without a primary key' register A public.no_key
check 'failed initialization left metadata' "SELECT to_regnamespace('pgmms') IS NULL"
register A public.items >/dev/null
node_id=$(sql -c 'SELECT node_id FROM pgmms.node')
[[ -n "$node_id" ]] || fail 'Missing node identity'
register A public.items >/dev/null
register A public.positions >/dev/null
reject 'implicit node rename' register B public.items
check 'stable node identity' "SELECT count(*) = 1 AND bool_and(node_id = '$node_id' AND node_name = 'A' AND schema_version = 1) FROM pgmms.node"
check 'exactly two tables registered' 'SELECT count(*) = 2 FROM pgmms.tables'
check 'composite primary key order' "SELECT pk_columns = ARRAY['sku','warehouse']::text[] FROM pgmms.tables WHERE relid = 'public.positions'::regclass"
check 'existing rows not captured on init' 'SELECT count(*) = 0 FROM pgmms.outbox'
printf 'PASS: preflight, atomic registration, idempotency and primary keys\n'

sql -U app_writer <<'SQL'
BEGIN;
INSERT INTO public.items VALUES (2, 'rolled back', NULL);
UPDATE public.items SET note = 'discard' WHERE id = 1;
ROLLBACK;
SQL
check 'rolled-back writes leaked' 'SELECT count(*) = 0 FROM pgmms.outbox'
reject 'outbox read by application' sql -U app_writer -c 'SELECT * FROM pgmms.outbox'
reject 'outbox write by application' sql -U app_writer -c 'DELETE FROM pgmms.outbox WHERE false'
reject 'primary key update' sql -U app_writer -c 'UPDATE public.items SET id = 9 WHERE id = 1'
reject 'truncate' sql -U app_writer -c 'TRUNCATE public.items'
check 'blocked changes altered business data' 'SELECT count(*) = 1 AND min(id) = 1 FROM public.items'
check 'blocked changes emitted events' 'SELECT count(*) = 0 FROM pgmms.outbox'
printf 'PASS: rollback, access control and rejected changes\n'

sql -U app_writer <<'SQL'
BEGIN;
INSERT INTO public.items VALUES (2, repeat('x', 10000), NULL);
INSERT INTO public.positions VALUES (7, 2);
COMMIT;
UPDATE public.items SET note = 'ready' WHERE id = 2;
DELETE FROM public.items WHERE id = 2;
SQL
check 'one event per change' 'SELECT count(*) = 4 AND count(DISTINCT txid) = 3 FROM pgmms.outbox'
check 'cross-table transaction' "SELECT count(*) = 2 AND count(DISTINCT txid) = 1 AND count(DISTINCT relid) = 2 FROM pgmms.outbox WHERE op = 'INSERT'"
check 'insert image' "SELECT old_row IS NULL AND new_row = jsonb_build_object('id',2,'payload',repeat('x',10000),'note',NULL)
    FROM pgmms.outbox WHERE op = 'INSERT' AND relid = 'public.items'::regclass"
check 'update retained unchanged external payload and explicit null' "SELECT old_row = jsonb_build_object('id',2,'payload',repeat('x',10000),'note',NULL)
    AND new_row = jsonb_build_object('id',2,'payload',repeat('x',10000),'note','ready')
    FROM pgmms.outbox WHERE op = 'UPDATE' AND relid = 'public.items'::regclass"
check 'delete image' "SELECT new_row IS NULL AND old_row = jsonb_build_object('id',2,'payload',repeat('x',10000),'note','ready')
    FROM pgmms.outbox WHERE op = 'DELETE' AND relid = 'public.items'::regclass"
"$bin" status --db shop >/dev/null
printf 'PASS: ordinary writer, transaction grouping, complete JSONB images and status\n'

reject 'missing database metadata in status' "$bin" status --db postgres
reject 'doctor on missing primary key' "$bin" doctor --db shop --table public.no_key
sql -c 'CREATE TABLE public.unhandled (id int PRIMARY KEY, note jsonb)'
reject 'unsupported JSON null semantics' register A public.unhandled
reject 'doctor on unsupported type' "$bin" doctor --db shop --table public.unhandled
sql -c 'ALTER TABLE public.items DISABLE TRIGGER pgmms_capture'
reject 'disabled trigger should not pass registration' register A public.items
reject 'disabled trigger should not report healthy' "$bin" status --db shop
sql -c 'ALTER TABLE public.items ENABLE TRIGGER pgmms_capture'
"$bin" status --db shop
printf 'PASS: unsupported columns, unhealthy registrations and disabled triggers\n'

original=$(sql -c "SELECT pgmms.digest(physical||wire) FROM pgmms.tables WHERE table_name='items'")
drift(){
    reject 'unexpected column change passed status' "$bin" status --db shop
    # Match each table by name, regardless of JSON key order or new fields.
    local valid
    valid=$(sql -v report="$(<"$work/rejected.log")" <<'SQL'
SELECT :'report'::jsonb @> '{"ok":false,"layout_ok":false,"inbound_subscription":false,
    "tables":[{"name":"public.items","layout_ok":false,"healthy":false},
              {"name":"public.positions","layout_ok":true,"healthy":true}]}';
SQL
)
    [[ $valid == t ]] || fail 'incorrect per-table layout or health report'
    reject 'unexpected layout admitted an unversioned write' sql -c "UPDATE items SET payload='blocked' WHERE id=1"
    reject 'repeat registration adopted a changed column' register A public.items
    check 'recorded column mapping changed' "SELECT pgmms.digest(physical||wire)='$original' FROM pgmms.tables WHERE table_name='items'"
}
sql -c 'ALTER TABLE items RENAME COLUMN note TO remarks'
drift
sql -c 'ALTER TABLE items RENAME COLUMN remarks TO note; ALTER TABLE items ALTER COLUMN note TYPE varchar(50)'
drift
sql -c 'ALTER TABLE items ALTER COLUMN note TYPE text; ALTER TABLE items ADD COLUMN extra text'
drift
sql -c 'ALTER TABLE items DROP COLUMN extra; ALTER TABLE items ALTER COLUMN payload SET NOT NULL'
drift
sql -c 'ALTER TABLE items ALTER COLUMN payload DROP NOT NULL'
"$bin" status --db shop >/dev/null
register A public.items >/dev/null
sql -c 'ALTER TABLE items DROP COLUMN note; ALTER TABLE items ADD COLUMN note text'
drift
echo 'PASS: status and registration reject changed layouts and same-name column replacement'
