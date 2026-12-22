#!/usr/bin/env bash
# Only the networkless container or three empty, dedicated lab databases.
set -Eeuo pipefail
trap 'echo "outbox recovery failed line=$LINENO" >&2' ERR
umask 077
bin=${PGMMS:-/opt/pgmms}
unset PGMMS_ARCHIVE PGMMS_CONTROL
sql(){ psql -XqAtw -v ON_ERROR_STOP=1 -d "service=$1" -c "$2"; }
if [[ ${1:-} == --lab ]]; then
    [[ $# == 1 && $EUID != 0 && ${CASE_DATABASE:-} =~ ^pgmms_rebuild_[a-z0-9]{1,16}$ ]]
    [[ -O . && $(stat -c %a .) == 700 && -r ${PGPASSFILE:-} && -r ${PGSERVICEFILE:-} ]]
    [[ ! -e archive && ! -e report && ! -e 001.sql && ! -e 002.sql && ! -e rejected ]]
    seen=' '
    for n in a b c; do
        id=$(sql "$n" "SELECT system_identifier FROM pg_control_system()
           WHERE current_database()='$CASE_DATABASE' AND to_regnamespace('pgmms') IS NULL
           AND NOT EXISTS(SELECT FROM pg_class WHERE relnamespace='public'::regnamespace AND relkind IN ('r','p','v','m','f','S'))")
        [[ $id =~ ^[0-9]+$ && $seen != *" $id "* ]]
        seen+="$id "
        echo "node=$n cluster=$id"
    done
else
    [[ $# == 0 && -f /.dockerenv && $(id -un) == postgres && $(ls /sys/class/net) == lo ]] || exit 64
    export PGUSER=postgres
    PGHOST=$(mktemp -d /tmp/rebuild.XXXXXXXX)
    export PGHOST
    cd "$PGHOST"
    export PGPORT=15888 PGSERVICEFILE="$PWD/services" PGCONNECT_TIMEOUT=4
    initdb -D db --no-locale -E UTF8 --auth-local=peer --auth-host=reject >/dev/null
    pg_ctl -D db -o "-k $PGHOST -p $PGPORT -c listen_addresses=" -l "$PGHOST/server.log" -w start >/dev/null
    trap 'pg_ctl -D db -m fast -w stop >/dev/null' EXIT
    for n in a b c; do
        createdb "$n"
        printf '[%s]\nhost=%s\nport=%s\ndbname=%s\n' "$n" "$PGHOST" "$PGPORT" "$n" >>"$PGSERVICEFILE"
    done
fi
pg(){ "$bin" "$@"; }
run(){ pg run --once --peers @a,@b,@c >report; }
reject(){ if "$@" >rejected 2>&1; then echo "unexpected success line=${BASH_LINENO[0]}"; exit 1; fi; }
pg version
sql a "CREATE TABLE items(id int PRIMARY KEY,note text); INSERT INTO items VALUES(1,'old'),(2,'remove')"
pg init --db @a --node A --table public.items >/dev/null
pg invite --db @a|pg join --db @b --from @a --node B >/dev/null
pg invite --db @a|pg join --db @c --from @a --node C >/dev/null
run
sql c "INSERT INTO items VALUES(3,'pending'); DELETE FROM items WHERE id=2"
sql a "UPDATE items SET note='private-remote' WHERE id=1; INSERT INTO items VALUES(4,'four')"
pg sync --db @a --peer @b >/dev/null
ref=$(sql a 'SELECT digest FROM pgmms.packets')
[[ $ref =~ ^[a-f0-9]{64}$ && $(sql b 'SELECT digest FROM pgmms.packets') == "$ref" ]]
for n in a b; do sql "$n" "DELETE FROM pgmms.packets WHERE digest='$ref'"; done
# The outbox alone must never invent a new receipt or batch.
sql a "CREATE TABLE saved_receipt AS WITH moved AS (
    DELETE FROM pgmms.receipts WHERE digest='$ref' RETURNING *) SELECT * FROM moved"
reject pg sync --db @a --peer @b
[[ $(sql a "SELECT next_batch=2 AND NOT EXISTS(SELECT FROM pgmms.packets) FROM pgmms.mesh") == t ]]
sql a "INSERT INTO pgmms.receipts TABLE saved_receipt; DROP TABLE saved_receipt"
echo 'PASS: missing writer receipt prevented resealing even with intact source events'
# Corrupt the second event without changing its transaction identity.
sql a "UPDATE pgmms.outbox SET new_row=jsonb_set(new_row,'{note}',to_jsonb('private-corrupt'::text)) WHERE op='INSERT'"
reject pg sync --db @a --peer @b
if grep -q 'private-' rejected; then exit 1; fi
[[ $(sql a "SELECT next_batch=2 AND NOT EXISTS(SELECT FROM pgmms.packets) FROM pgmms.mesh") == t ]]
[[ $(sql b 'SELECT count(*) FROM pgmms.packets') == 0 ]]
sql a "UPDATE pgmms.outbox SET new_row=jsonb_set(new_row,'{note}',to_jsonb('four'::text)) WHERE op='INSERT'"
echo 'PASS: altered event prevented reconstruction of the entire original transaction'
# A receiver asks the writer for a reconstruction. No archive is configured.
pg sync --db @b --peer @a >report
grep -q '"restored":2' report
grep -q '"from_outbox":1' report
grep -q '"from_peer":1' report
run
for n in a b c; do
    [[ $(sql "$n" "SELECT pgmms.receipts_match() AND count(*)=3 AND bool_and((id=1 AND note='private-remote') OR (id=3 AND note='pending') OR (id=4 AND note='four')) AND (SELECT count(*) FROM pgmms.versions WHERE deleted)=1 FROM items") == t ]]
    [[ $(sql "$n" "SELECT count(*)=1 AND bool_and(jsonb_array_length(body->'events')=2 AND digest=pgmms.digest(body)) FROM pgmms.packets WHERE digest='$ref'") == t ]]
done
echo 'PASS: all packet copies missing, exact outbox recovery preserved offline insert and delete'
# Reconstruct a prior revision on the source itself, retaining new work
# committed while packet history is incomplete.
printf '%s\n' 'ALTER TABLE public.items RENAME COLUMN note TO label;' >001.sql
pg migrate --db @a 001.sql >/dev/null
run
sql a "UPDATE items SET label='previous' WHERE id=4"
run
previous=$(sql a "SELECT digest FROM pgmms.packets,pgmms.node WHERE origin=node_id AND batch=2")
[[ $previous =~ ^[a-f0-9]{64}$ ]]
printf '%s\n' 'ALTER TABLE public.items ADD COLUMN extra text;' >002.sql
pg migrate --db @a 002.sql >/dev/null
run
for n in a b c; do sql "$n" "DELETE FROM pgmms.packets WHERE digest='$previous'"; done
sql a "UPDATE items SET extra='after' WHERE id=4"
mkdir -m700 archive
export PGMMS_ARCHIVE="$PWD/archive"
run
grep -q '"from_outbox":1' report
[[ $(sha256sum "archive/$previous.pgmms"|cut -d' ' -f1) == "$previous" ]]
for n in a b c; do
    [[ $(sql "$n" "SELECT pgmms.receipts_match() AND label='previous' AND extra='after' FROM items WHERE id=4") == t ]]
    [[ $(sql "$n" "SELECT count(*)=1 AND bool_and(body->'events'->0->>'revision'='1') FROM pgmms.packets WHERE digest='$previous'") == t ]]
done
run
if grep -Eq 'from_outbox|restored|private-' report; then exit 1; fi
echo 'PASS: exact prior-revision body archived and later edits replicated once'
