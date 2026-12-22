#!/usr/bin/env bash
# Only the networkless container or three empty, dedicated lab databases.
set -Eeuo pipefail
trap 'echo "baseline failed line=$LINENO" >&2' ERR
umask 077
bin=${PGMMS:-/opt/pgmms}
unset PGMMS_ARCHIVE PGMMS_CONTROL
sql(){ psql -XqAtw -v ON_ERROR_STOP=1 -d "service=$1" -c "$2"; }
if [[ ${1:-} == --lab ]]; then
    [[ $# == 1 && $EUID != 0 && ${CASE_DATABASE:-} =~ ^pgmms_baseline_[a-z0-9]{1,16}$ ]]
    [[ -O . && $(stat -c %a .) == 700 && -r ${PGPASSFILE:-} && -r ${PGSERVICEFILE:-} ]]
    [[ ! -e archive && ! -e report && ! -e previous && ! -e old && ! -e rejected ]]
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
    PGHOST=$(mktemp -d /tmp/baseline.XXXXXXXX)
    export PGHOST
    cd "$PGHOST"
    export PGPORT=15889 PGSERVICEFILE="$PWD/services" PGCONNECT_TIMEOUT=4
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
sql a "CREATE TABLE items(id integer PRIMARY KEY,note text);
       INSERT INTO items VALUES(7,'private-seed');
       CREATE TABLE tags(tenant int,label text,qty numeric(22,5),PRIMARY KEY(tenant,label))"
for t in items tags; do pg init --db @a --node A --table "public.$t" >/dev/null; done
sql a "INSERT INTO items SELECT i,'private-value' FROM generate_series(1,4) i;
       INSERT INTO items VALUES(8,'private-remove'); DELETE FROM items WHERE id=8;
       INSERT INTO tags SELECT i,'private-compound',i+0.12345 FROM generate_series(1,300) i"
for n in b c; do pg invite --db @a|pg join --db "@$n" --node "${n^^}" --from @a >/dev/null; done
run
mkdir -m700 archive
baseline(){ pg baseline --peers @a,@b,@c --dir "$PWD/archive" "$@"; }
capture(){ baseline |grep -oE '"baseline":"[0-9a-f]{64}"'|cut -d'"' -f4; }
id=$(capture)
[[ $id =~ ^[0-9a-f]{64}$ ]]
file=archive/$id.baseline
[[ $(stat -c %a "$file") == 600 && $(sha256sum "$file"|cut -d' ' -f1) == "$id" ]]
if grep -q 'private-' "$file";then exit 1;fi
export PGMMS_ARCHIVE="$PWD/archive"
pg baseline --peers @c,@a,@b >report
grep -q "\"baseline\":\"$id\"" report
grep -q '"keys":306,"tombstones":1' report
[[ $(find archive -name '*.baseline'|wc -l) == 1 ]]
baseline --check "$id" >report
grep -q '"changed_chunks":0' report
reject pg baseline --peers @a,@b
reject pg baseline --peers @a,@b,@a
reject baseline --check ''
mv "$file" previous
ln -s ../previous "$file"
reject baseline --check "$id"
reject baseline
unlink "$file"
printf 'corrupt' >"$file"
reject baseline --check "$id"
reject baseline
[[ $(cat "$file") == corrupt ]]
mv previous "$file"
unset PGMMS_ARCHIVE
echo 'PASS: common baseline with composite keys and a tombstone, reordered members, missing members and damaged files checked'

# A new transaction must not be sealed by either observation.
sql c "UPDATE tags SET qty=1.25 WHERE tenant=4"
before=$(sql c 'SELECT next_batch FROM pgmms.mesh')
reject baseline
reject baseline --check "$id"
grep -q '"pending_transactions":1' rejected
grep -q '"update_candidates":1' rejected
[[ $(sql c 'SELECT next_batch FROM pgmms.mesh') == "$before" ]]
run
baseline --check "$id" >report
grep -q '"advanced_keys":1' report
id=$(capture)
[[ $(find archive -name '*.baseline'|wc -l) == 2 ]]
echo 'PASS: pending capture refused a new baseline, unchanged sequence and one later common key'

# Conflicting edits, one genuine delete and one unexplained disappearance.
sql a "UPDATE items SET note='private-new' WHERE id=1;
       UPDATE items SET note='private-A' WHERE id=3; INSERT INTO items VALUES(5,'private-new-row')"
pg sync --db @a --peer @b >/dev/null
ref=$(sql a 'SELECT digest FROM pgmms.packets,pgmms.node WHERE origin=node_id ORDER BY batch DESC LIMIT 1')
[[ $ref =~ ^[0-9a-f]{64}$ ]]
for n in a b; do
    sql "$n" "CREATE TABLE lost AS WITH moved AS (DELETE FROM pgmms.packets WHERE digest='$ref' RETURNING *) SELECT * FROM moved"
done
sql a "CREATE TABLE captured AS WITH moved AS (
    DELETE FROM pgmms.outbox WHERE txid::text=(SELECT tx FROM pgmms.receipts WHERE digest='$ref') RETURNING *) SELECT * FROM moved"
sql c "DELETE FROM items WHERE id=2; UPDATE items SET note='private-C' WHERE id=3"
sql b "DELETE FROM items WHERE id=4"
sql b "CREATE TABLE held AS WITH moved AS (
    DELETE FROM pgmms.versions WHERE row_key=jsonb_build_object('id',4) RETURNING *) SELECT * FROM moved"
reject baseline
reject baseline --check "$id"
cat rejected
grep -q '"history_gap_nodes":2' rejected
grep -q '"pending_transactions":2' rejected
grep -q '"insert_candidates":1,"update_candidates":1,"delete_candidates":1,"conflicts":1,"unknown":1' rejected
if grep -q 'private-' rejected;then exit 1;fi
for n in a b; do [[ $(sql "$n" "SELECT count(*) FROM pgmms.packets WHERE digest='$ref'") == 0 ]];done
[[ $(sql c "SELECT count(*) FROM items WHERE id=4") == 1 ]]
echo 'PASS: two gaps, independent insert and update, tombstone, conflict and unsupported absence distinguished'

# An edit followed by a return to the original value still changed the clock.
sql c "UPDATE items SET note='private-intermediate' WHERE id=1; UPDATE items SET note='private-value' WHERE id=1"
reject baseline --check "$id"
grep -q '"update_candidates":0,"delete_candidates":1,"conflicts":2,"unknown":1' rejected
sql b "INSERT INTO pgmms.versions TABLE held; DROP TABLE held"
sql a "INSERT INTO pgmms.outbox OVERRIDING SYSTEM VALUE TABLE captured; DROP TABLE captured"
for n in a b; do sql "$n" "INSERT INTO pgmms.packets TABLE lost; DROP TABLE lost"; done
reject baseline --check "$id"
grep -q '"history_gap_nodes":0' rejected
grep -q '"delete_candidates":2,"conflicts":2,"unknown":0' rejected
[[ $(find archive -name '*.baseline'|wc -l) == 2 ]]
for n in a b c;do [[ $(sql "$n" 'SELECT pgmms.receipts_match()') == t ]];done
echo 'PASS: equal-value rewrite remained a distinct branch, evidence restored, no repair writes'
