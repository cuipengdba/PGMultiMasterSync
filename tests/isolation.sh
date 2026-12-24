#!/usr/bin/env bash
# Only the networkless container or three strictly empty dedicated lab DBs.
# Verify table isolation and full-transaction replay without fresh writes.
set -Eeuo pipefail
trap 'echo "schema test failed line=$LINENO caller=${BASH_LINENO[0]:-main}" >&2' ERR
umask 077
unset PGMMS_ARCHIVE PGMMS_CONTROL
lab=false
bin=${PGMMS:-/opt/pgmms}
sql(){ psql -XqAtw -v ON_ERROR_STOP=1 -d "service=$1" -c "$2"; }
check(){ [[ $(sql "$1" "$2") == t ]] || { echo "failed node=$1 line=${BASH_LINENO[0]}"; exit 1; }; }
reject(){ if "$@" >rejected.log 2>&1; then echo "unexpected success line=${BASH_LINENO[0]}"; exit 1; fi; }
if [[ ${1:-} == --lab ]];then
    [[ $# == 1 && $EUID != 0 && ${CASE_DATABASE:-} =~ ^pgmms_isolation_[a-z0-9]{1,16}$ ]]
    [[ -O . && $(stat -c %a .) == 700 && -r ${PGPASSFILE:-} && -r ${PGSERVICEFILE:-} ]]
    [[ ! -e vault && ! -e report.json && ! -e rejected.log && -z ${PGMMS_PREVIOUS:-} ]]
    lab=true
    seen=' '
    for n in a b c;do
        id=$(sql "$n" "SELECT system_identifier FROM pg_control_system()
           WHERE current_database()='$CASE_DATABASE' AND to_regnamespace('pgmms') IS NULL
           AND NOT EXISTS(SELECT FROM pg_class WHERE relnamespace='public'::regnamespace AND relkind IN ('r','p','v','m','f','S'))")
        [[ $id =~ ^[0-9]+$ && $seen != *" $id "* ]]
        seen+="$id "
        echo "node=$n cluster=$id"
    done
else
    [[ $# == 0 && -f /.dockerenv && $(id -un) == postgres && $(ls /sys/class/net) == lo ]] || exit 64
    root=$(mktemp -d /tmp/isolate.XXXXXXXX)
    cd "$root"
    install -m700 "$bin" pgmms
    bin="$root/pgmms"
    export PGHOST="$root" PGUSER=postgres PGSERVICEFILE="$root/services"
    initdb -D db --no-locale -E UTF8 --auth-local=peer --auth-host=reject >/dev/null
    pg_ctl -D db -o "-k $root -c listen_addresses=" -l "$root/server.log" -w start >/dev/null
    stop(){
        rc=$?
        trap - ERR EXIT
        pg_ctl -D db -m fast -w stop >/dev/null || rc=1
        if ((rc)); then grep -E 'ERROR|FATAL|CONTEXT' server.log | cut -c1-140 | tail -14; fi
        exit "$rc"
    }
    trap stop EXIT
    for n in a b c;do
        createdb "$n"
        printf '[%s]\nhost=%s\ndbname=%s\n' "$n" "$root" "$n" >>"$PGSERVICEFILE"
    done
fi
run(){ "$bin" run --once --peers @a,@b,@c >report.json; }

prior=${PGMMS_PREVIOUS:-$bin}
sql a "CREATE TABLE items(id integer PRIMARY KEY,note varchar(100));
    CREATE TABLE counts(id integer PRIMARY KEY,qty integer);
    CREATE TABLE tags(id integer PRIMARY KEY,note text);
    INSERT INTO items VALUES(1,'initial'),(2,'other');
    INSERT INTO counts VALUES(1,1);"
for t in items counts tags; do "$prior" init --db @a --node A --table "public.$t" >/dev/null; done
for n in b c;do "$prior" invite --db @a | "$prior" join --db "@$n" --node "${n^^}" --from @a >/dev/null;done
"$prior" run --once --peers @a,@b,@c >/dev/null
for n in a b c;do "$bin" init --db "@$n" --node "${n^^}" --table public.items >/dev/null;done
run
sql c "ALTER TABLE items ALTER COLUMN note SET NOT NULL; ALTER TABLE tags RENAME COLUMN note TO local_note"
reject run
[[ $(grep -o '"blocked_tables":2' report.json | wc -l) == 2 ]]
reject sql c "UPDATE items SET note='blocked' WHERE id=1"
sql a "UPDATE counts SET qty=2 WHERE id=1; UPDATE items SET note='sensitive-example' WHERE id=1"
sql a "UPDATE counts SET qty=3 WHERE id=1"
sql a "INSERT INTO counts VALUES(2,20)"
sql b "INSERT INTO tags VALUES(3,'another-example')"
sql c "INSERT INTO counts VALUES(4,40)"
reject run
reject run
for n in a b c;do check "$n" "SELECT count(*)=2 FROM counts WHERE (id,qty) IN ((2,20),(4,40))";done
check c "SELECT qty=1 AND (SELECT note='initial' FROM items WHERE id=1) FROM counts WHERE id=1"
check c "SELECT count(*)=2 FROM pgmms.packets WHERE state='waiting' AND reason='schema'"
check c "SELECT count(*)=1 FROM pgmms.packets WHERE state='waiting' AND reason='predecessor'"
check c "SELECT count(*)=2 AND pgmms.receipts_match() FROM pgmms.schema_holds"
reject "$bin" status --db @c
grep -Eq '"schema_holds": *2' rejected.log
"$bin" conflicts --db @c >summary.json
if grep -q 'sensitive-example\|another-example' summary.json;then exit 1;fi
hold=$(sql c "SELECT h.digest FROM pgmms.schema_holds h JOIN pgmms.members m ON h.origin=m.member_id WHERE m.label='A'")
[[ ${#hold} == 64 ]]
grep -q "$hold" summary.json
reject "$bin" resolve --db @c --conflict "$hold" --keep A
if ! $lab; then
    sql c "UPDATE pgmms.receipts SET event_ids=ARRAY[0]::bigint[] WHERE digest='$hold'"
    reject "$bin" conflicts --db @c --export "$hold"
    if grep -q 'sensitive-example' rejected.log; then exit 1; fi
    check c "SELECT NOT EXISTS(SELECT FROM pgmms.review_log WHERE case_id='$hold')"
    sql c "UPDATE pgmms.receipts r SET event_ids=pgmms.packet_event_ids(p.body)
        FROM pgmms.packets p WHERE (r.origin,r.batch)=(p.origin,p.batch) AND p.digest='$hold'"
    echo 'PASS T07: held transaction export required matching event IDs'
fi
"$bin" conflicts --db @c --export "$hold" >private.json
grep -q 'sensitive-example' private.json
grep -q '"registered"' private.json
grep -q '"observed"' private.json
check c "SELECT count(*)=1 FROM pgmms.review_log WHERE action='export' AND case_id='$hold'"
echo 'PASS: two unknown layouts held whole packets, a dependent edit waited, unrelated writes moved both ways'
if ! $lab; then
    pg_ctl -D db -m fast -w restart -l "$root/server.log" >/dev/null
    reject run
    check c "SELECT count(*)=2 FROM pgmms.schema_holds"
fi
sql c "ALTER TABLE items ALTER COLUMN note DROP NOT NULL"
# C is the first endpoint. B has no new packets or membership list. C must
# still drain its repaired table, and must leave the tags packet on hold.
reject "$bin" sync --db @c --peer @b
grep -q '"blocked_tables":1' rejected.log
[[ $(grep -o '"transactions":0' rejected.log|wc -l) == 2 ]]
check c "SELECT qty=3 AND (SELECT note='sensitive-example' FROM items WHERE id=1) FROM counts WHERE id=1"
check c "SELECT count(*)=1 AND bool_and(reason='schema') FROM pgmms.packets WHERE state<>'applied'"
check c "SELECT count(*)=0 FROM tags"
sql c "ALTER TABLE tags RENAME COLUMN local_note TO note"
run
[[ $(grep -o '"transactions":0' report.json | wc -l) == 6 ]]
ref=''
for n in a b c;do
    "$bin" status --db "@$n" >status.json
    check "$n" "SELECT note='another-example' FROM tags WHERE id=3"
    check "$n" "SELECT pgmms.receipts_match() AND NOT EXISTS (SELECT FROM pgmms.packets WHERE digest<>pgmms.digest(body) OR state<>'applied')"
    stamp=$(sql "$n" "SELECT pgmms.sync_digest(),pgmms.digest(jsonb_agg(to_jsonb(p) ORDER BY origin,batch)),
        (SELECT pgmms.digest(jsonb_agg(to_jsonb(v) ORDER BY entity_id,row_key)) FROM pgmms.versions v),
        (SELECT pgmms.digest(jsonb_agg(to_jsonb(i) ORDER BY id)) FROM items i),
        (SELECT pgmms.digest(jsonb_agg(to_jsonb(c) ORDER BY id)) FROM counts c)
        FROM pgmms.packets p")
    echo "restored=$n stamp=$stamp"
    [[ -z $ref || $ref == "$stamp" ]]
    ref=$stamp
done
echo 'PASS: repaired tables retried independently on idle links, histories and versions converged'
if ! $lab; then
    sql c "ALTER TABLE items DROP COLUMN note; ALTER TABLE items ADD COLUMN note varchar(100)"
    sql a "UPDATE items SET note='must not cross' WHERE id=2"
    reject run
    check c "SELECT note IS NULL FROM items WHERE id=2"
    check c "SELECT count(*)=1 FROM pgmms.packets WHERE reason='schema'"
    sql c "ALTER TABLE items DISABLE TRIGGER pgmms_capture"
    sql b "INSERT INTO counts VALUES(90,90)"
    reject run
    check c "SELECT count(*)=0 FROM counts WHERE id=90"
    [[ $(grep -o '"state":"retry"' report.json |wc -l) == 2 ]]
    echo 'PASS: same-name replacement stayed isolated, disabled capture stopped the link'
fi
