#!/usr/bin/env bash
# Disposable PG18 databases. Lab mode requires a private, freshly provisioned
# database on each of three distinct clusters and never stops any server.
set -Eeuo pipefail
trap 'echo "test failed at line $LINENO (caller ${BASH_LINENO[0]:-main})" >&2' ERR
umask 077
bin=${PGMMS:-/opt/pgmms}
sql(){ psql -XqAtw -v ON_ERROR_STOP=1 -d "service=$1" -c "$2"; }
check(){ [[ $(sql "$1" "$2") == t ]] || { echo "check failed node=$1 line=${BASH_LINENO[0]}"; exit 1; }; }
reject(){ if "$@" >rejected.log 2>&1; then echo "expected refusal line=${BASH_LINENO[0]}"; exit 1; fi; }
if [[ ${1:-} == --lab ]]; then
    [[ $EUID != 0 && $# == 1 && ${CASE_DATABASE:-} =~ ^pgmms_conflict_[a-z0-9]{1,16}$ ]]
    [[ -z ${PGMMS_PREVIOUS:-} && ! -e branches.json && ! -e summary.json && ! -e report.json ]]
    [[ -O . && $(stat -c %a .) == 700 && -r ${PGPASSFILE:-} && -r ${PGSERVICEFILE:-} ]]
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
    root=$(mktemp -d /tmp/cases.XXXXXXXX)
    cd "$root"
    install -m 700 "$bin" "$root/pgmms"
    bin=$root/pgmms
    export PGHOST="$root" PGUSER=postgres PGSERVICEFILE="$root/services"
    initdb -D db --no-locale -E UTF8 --auth-local=peer --auth-host=reject >/dev/null
    pg_ctl -D db -o "-k $root -c listen_addresses=" -l "$root/server.log" -w start >/dev/null
    trap 'pg_ctl -D db -m fast -w stop >/dev/null' EXIT
    for n in a b c; do
        createdb "$n"
        printf '[%s]\nhost=%s\ndbname=%s\n' "$n" "$root" "$n" >>"$PGSERVICEFILE"
    done
fi
round(){ "$bin" run --peers @a,@b,@c --once >report.json; }
sync(){ "$bin" sync --db "@$1" --peer "@$2" >pair.json; }
identical(){
    local n data previous=''
    for n in a b c; do
        data=$(sql "$n" "SELECT count(*),
            md5(string_agg(to_jsonb(i)::text,chr(10) ORDER BY id)),
            (SELECT count(*) FROM pgmms.packets),
            (SELECT count(*) FROM pgmms.packets WHERE state<>'applied' OR digest<>pgmms.digest(body)),
            (SELECT md5(string_agg(digest||coalesce(reason,''),',' ORDER BY origin,batch)) FROM pgmms.packets),
            (SELECT md5(string_agg(to_jsonb(v)::text,',' ORDER BY entity_id,row_key)) FROM pgmms.versions v),
            (SELECT count(*) FROM pgmms.versions WHERE deleted),
            pgmms.digest(pgmms.manifest()) FROM items i")
        echo "stage=$1 node=$n state=$data"
        [[ $(cut -d'|' -f4 <<<"$data") == 0 && ( -z $previous || $data == "$previous" ) ]]
        previous=$data
        check "$n" "SELECT NOT EXISTS(SELECT FROM pgmms.replaying)"
    done
}
open_case(){
    local found
    "$bin" conflicts --db @a >summary.json
    if grep -Eq 'private-|raw-|"(old|new|parents|row_key|body)"' summary.json; then exit 1; fi
    found=$(grep -oE '"id": *"[a-f0-9]{64}"' summary.json | cut -d'"' -f4)
    [[ $found =~ ^[a-f0-9]{64}$ ]]
    printf '%s' "$found"
}
resolve(){ "$bin" resolve --db @a --conflict "$1" --keep "$2"; }
date -u
"$bin" version
candidate=$bin
if [[ -n ${PGMMS_PREVIOUS:-} ]]; then
    bin=$PGMMS_PREVIOUS
    [[ $("$bin" version) == 'pgmms 0.3.0' ]]
fi
sql a "CREATE TABLE items(id integer PRIMARY KEY,note text,qty integer,payload text);
       INSERT INTO items VALUES(1,'seed',1,NULL),(2,'row',2,NULL),(3,'delete',3,NULL)"
"$bin" init --db @a --node A --table public.items
for n in b c;do "$bin" invite --db @a | "$bin" join --db "@$n" --node "${n^^}" --from @a;done
round
before=$(sql a "SELECT node_id,group_id,pgmms.digest(pgmms.manifest()) FROM pgmms.node,pgmms.mesh")
if [[ -n ${PGMMS_PREVIOUS:-} ]]; then
    check a "SELECT to_regclass('pgmms.review_log') IS NULL"
    reject "$candidate" conflicts --db @a
    reject "$candidate" init --db @a --node Wrong --table public.items
    check a "SELECT to_regclass('pgmms.review_log') IS NULL"
fi
bin=$candidate
for n in a b c; do
    sql "$n" "ALTER TABLE items ALTER COLUMN payload SET STORAGE EXTERNAL"
    "$bin" init --db "@$n" --node "${n^^}" --table public.items >/dev/null
    check "$n" "SELECT to_regclass('pgmms.review_log') IS NOT NULL"
done
[[ $(sql a "SELECT node_id,group_id,pgmms.digest(pgmms.manifest()) FROM pgmms.node,pgmms.mesh") == "$before" ]]
echo 'PASS: repeat registration preserved identities and manifest'

# T09, independent writes to an out-of-line field and numeric column.
sql a "UPDATE items SET payload=(SELECT string_agg(md5(g::text),'' ORDER BY g) FROM generate_series(1,4096) g) WHERE id=1"
sql b "UPDATE items SET qty=42 WHERE id=1"
round
for n in a b c; do
    check "$n" "SELECT qty=42 AND length(payload)=131072 AND payload=(SELECT string_agg(md5(g::text),'' ORDER BY g) FROM generate_series(1,4096) g) FROM items WHERE id=1"
    check "$n" "SELECT pg_relation_size(reltoastrelid)>0 FROM pg_class WHERE oid='items'::regclass"
done
identical toast
# The C inbox first receives B's update about a key it has never seen.
sql a "INSERT INTO items VALUES(4,'created',0,NULL)"
sync a b
sql b "UPDATE items SET note='followup' WHERE id=4"
reject sync b c
check c "SELECT NOT EXISTS(SELECT FROM items WHERE id=4) AND (SELECT count(*) FROM pgmms.packets WHERE state='waiting' AND reason='predecessor')=1"
sync a c
round
for n in a b c;do check "$n" "SELECT note='followup' FROM items WHERE id=4";done
identical reorder
echo 'PASS T09: 128 KiB out-of-line update merged and missing predecessor drained'

# B wins. C receives A's decision before B's original branch.
sql a "UPDATE items SET note='private-alpha' WHERE id=2"
sql b "UPDATE items SET note='private-bravo' WHERE id=2"
reject sync a b
case1=$(open_case)
"$bin" conflicts --db @b >b.json
grep -q "$case1" b.json
reject "$bin" resolve --db @b --conflict "$case1" --keep B
reject "$bin" conflicts --db @b --export "$case1"
reject resolve "$case1" C
reject resolve "$(printf %064d 0)" B
"$bin" conflicts --db @a --export "$case1" >branches.json
grep -q 'private-alpha' branches.json
grep -q 'private-bravo' branches.json
resolve "$case1" B | grep -Eq '"created": *true'
resolve "$case1" B | grep -Eq '"created": *false'
reject resolve "$case1" A
check a "SELECT count(*)=2 AND count(DISTINCT action)=2 FROM pgmms.review_log"
reject sync a c
check c "SELECT count(*)=1 FROM pgmms.packets WHERE state='waiting' AND body ? 'decision'"
reject sync b c
check c "SELECT note='private-bravo' FROM items WHERE id=2"
check b "SELECT count(*)=1 FROM pgmms.packets WHERE state='conflict'"
round
round
[[ $(grep -o '"transactions":0' report.json | wc -l) == 6 ]]
for n in a b c;do
    check "$n" "SELECT note='private-bravo' FROM items WHERE id=2"
    check "$n" "SELECT count(*)=1 FROM pgmms.packets WHERE reason='resolved-superseded' AND body::text LIKE '%private-alpha%'"
    check "$n" "SELECT count(*)=1 FROM pgmms.packets WHERE body ? 'decision'"
    check "$n" "SELECT count(*)=0 FROM pgmms.outbox WHERE new_row->>'note'='private-bravo' AND (SELECT node_name FROM pgmms.node)<>'B'"
done
identical resolved
echo 'PASS: redacted listing, audited export, coordinator-only decision, replay and decision-before-branch'

# A decision is valid on a node which applied the other sibling first.
sql b "DELETE FROM items WHERE id=3"
sql c "UPDATE items SET note='raw-c' WHERE id=3"
sync a b
reject sync a c
reject sync b c
case2=$(open_case)
resolve "$case2" C >/dev/null
round || round
for n in a b c;do check "$n" "SELECT note='raw-c' FROM items WHERE id=3";done
identical restored
sql a "UPDATE items SET qty=77 WHERE id=3"
sql c "DELETE FROM items WHERE id=3"
reject round
case3=$(open_case)
resolve "$case3" C >/dev/null
round || round
for n in a b c;do
    check "$n" "SELECT NOT EXISTS(SELECT FROM items WHERE id=3)"
    check "$n" "SELECT deleted FROM pgmms.versions WHERE row_key=jsonb_build_object('id',3)"
done
identical deleted
echo 'PASS: update versus delete, restore and tombstone converge'

sql a "INSERT INTO items VALUES(8,'raw-winner',1,NULL)"
sql c "INSERT INTO items VALUES(8,'raw-other',2,NULL)"
reject round
insert_case=$(open_case)
resolve "$insert_case" A >/dev/null
round || round
for n in a b c;do check "$n" "SELECT note='raw-winner' AND qty=1 FROM items WHERE id=8";done
identical inserted
echo 'PASS: duplicate insert retained the selected coordinator branch'

# Same primary key inserted on two nodes. A third writer's competing
# insertion must invalidate the old case without discarding any packet.
sql a "INSERT INTO items VALUES(6,'raw-left',1,NULL)"
sql b "INSERT INTO items VALUES(6,'raw-right',2,NULL)"
sql c "INSERT INTO items VALUES(6,'raw-third',3,NULL)"
reject sync a b
three=$(open_case)
reject sync a c
reject resolve "$three" B
reject "$bin" conflicts --db @a --export "$three"
check a "SELECT count(*)=2 FROM pgmms.packets WHERE state='conflict'"
echo 'PASS: a third known competing insert blocks binary resolution'

# An extra change on another key must not be silently discarded.
sql a "BEGIN; INSERT INTO items VALUES(7,'raw-atomic',1,NULL); UPDATE items SET qty=10 WHERE id=2; COMMIT"
sql b "UPDATE items SET qty=20 WHERE id=2"
reject sync a b
check b 'SELECT NOT EXISTS(SELECT FROM items WHERE id=7)'
"$bin" conflicts --db @a >summary.json
if grep -Eq '"id":|raw-|private-' summary.json; then exit 1; fi
echo 'PASS: multi-event transaction stays quarantined with no partial decision'

# A local write invalidates the token.
sql a "INSERT INTO items VALUES(5,'private-left',1,NULL)"
sql b "INSERT INTO items VALUES(5,'private-right',2,NULL)"
reject sync a b
stale=$(open_case)
sql a "UPDATE items SET qty=3 WHERE id=5"
reject resolve "$stale" B
check a "SELECT qty=3 FROM items WHERE id=5"
check a "SELECT count(*)=4 FROM pgmms.review_log WHERE action='resolve'"
echo 'PASS: stale decision refused without overwriting later local work'
date -u
