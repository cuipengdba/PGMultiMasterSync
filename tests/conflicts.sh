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
    [[ ! -e packet.json && ! -L packet.json && ! -e pending.json && ! -L pending.json ]]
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
        # Include legitimate empty-event decision packets in the history check.
        "$bin" status --db "@$n" >/dev/null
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
packet_id(){
    local endpoint=$1 sender=$2 events=$3
    "$bin" conflicts --db "@$endpoint" >pending.json
    if grep -Eq 'private-|raw-|"(old|new|parents|row_key|body|original)"' pending.json; then exit 1; fi
    psql -XqAtw -d "service=$endpoint" -v ON_ERROR_STOP=1 -v report="$(<pending.json)" -v sender="$sender" -v size="$events" <<'SQL'
SELECT min(item->>'packet_id') FROM jsonb_array_elements(:'report'::jsonb->'pending') AS e(item)
WHERE item->>'source'=:'sender' AND item->>'events'=:'size' AND item->>'state'='conflict'
  AND NOT item ? 'id' AND NOT item ? 'hold_id' HAVING count(*)=1;
SQL
}
check_export(){
    local target=$1 token=$2 source=$3
    [[ $token =~ ^[0-9a-f]{64}$ ]]
    "$bin" conflicts --db "@$target" --export "$token" >packet.json
    [[ $(stat -c %a packet.json) == 600 ]]
    # Keep row data out of process arguments. Compare the complete export,
    # including old images and event order, with the still-quarantined body.
    [[ $({
        printf "WITH doc AS (SELECT convert_from(decode('"
        base64 -w0 <packet.json
        cat <<'SQL'
','base64'),'UTF8')::jsonb AS j)
SELECT count(*)=1 FROM doc,pgmms.packets p JOIN pgmms.members m ON m.member_id=p.origin
WHERE m.label=:'sender' AND p.state='conflict'
  AND j=jsonb_build_object('packet_id',:'token','state',p.state,'original',p.body,'batch',p.batch,'source',m.label)
  AND EXISTS(SELECT FROM pgmms.review_log WHERE case_id=:'token' AND action='export' AND actor=session_user);
SQL
    } |psql -XqAtw -v ON_ERROR_STOP=1 -v token="$token" -v sender="$source" -d "service=$target") == t ]]
}
resolve(){ "$bin" resolve --db @a --conflict "$1" --keep "$2"; }
date -u
"$bin" version
candidate=$bin
if [[ -n ${PGMMS_PREVIOUS:-} ]]; then
    bin=$PGMMS_PREVIOUS
    old=$("$bin" version)
    [[ $old == 'pgmms 0.3.0' || $old == 'pgmms 0.4.0-dev' ]]
fi
sql a "CREATE TABLE items(id integer PRIMARY KEY,note text,qty integer,payload text);
       INSERT INTO items VALUES(1,'seed',1,NULL),(2,'row',2,NULL),(3,'delete',3,NULL)"
"$bin" init --db @a --node A --table public.items
for n in b c;do "$bin" invite --db @a | "$bin" join --db "@$n" --node "${n^^}" --from @a;done
if [[ -n ${PGMMS_PREVIOUS:-} ]]; then
    sql a "UPDATE items SET qty=5 WHERE id=2"
    if [[ $old == 'pgmms 0.4.0-dev' ]]; then
        sql c "INSERT INTO pgmms.review_log(case_id,action) VALUES('prior-audit','export')"
    fi
fi
round
before=$(sql a "SELECT node_id,group_id,pgmms.digest(pgmms.manifest()) FROM pgmms.node,pgmms.mesh")
if [[ -n ${PGMMS_PREVIOUS:-} ]]; then
    check a "SELECT NOT EXISTS(SELECT FROM pg_attribute WHERE attrelid='pgmms.versions'::regclass AND attname='barrier')"
    reject "$candidate" conflicts --db @a
    reject "$candidate" sync --db @a --peer @b
    reject "$candidate" init --db @a --node Wrong --table public.items
    check a "SELECT NOT EXISTS(SELECT FROM pg_attribute WHERE attrelid='pgmms.versions'::regclass AND attname='barrier')"
fi
bin=$candidate
for n in a b c; do
    sql "$n" "ALTER TABLE items ALTER COLUMN payload SET STORAGE EXTERNAL"
    "$bin" init --db "@$n" --node "${n^^}" --table public.items >/dev/null
    check "$n" "SELECT to_regclass('pgmms.review_log') IS NOT NULL"
    if [[ -n ${PGMMS_PREVIOUS:-} ]]; then
        check "$n" "SELECT clock<>'{}' AND barrier=clock AND edits='{}' FROM pgmms.versions WHERE row_key=jsonb_build_object('id',2)"
    fi
done
if [[ ${old:-} == 'pgmms 0.4.0-dev' ]]; then
    check c "SELECT count(*)=1 FROM pgmms.review_log WHERE case_id='prior-audit'"
fi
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
if [[ $# == 0 ]]; then
    # Disposable databases only. An unchanged packet digest cannot prove
    # that the local receipt still has the same event positions.
    sql a "UPDATE pgmms.receipts SET event_ids=ARRAY[0]::bigint[] WHERE state='conflict'"
    check a "SELECT count(*)=1 FROM pgmms.receipts WHERE event_ids=ARRAY[0]::bigint[]"
    reject "$bin" conflicts --db @a --export "$case1"
    if grep -Eq 'private-|originals' rejected.log; then exit 1; fi
    reject resolve "$case1" B
    check a "SELECT NOT EXISTS(SELECT FROM pgmms.review_log) AND NOT EXISTS(SELECT FROM pgmms.packets WHERE body ? 'decision')
        AND (SELECT note='private-alpha' FROM items WHERE id=2)"
    sql a "UPDATE pgmms.receipts r SET event_ids=pgmms.packet_event_ids(p.body)
        FROM pgmms.packets p WHERE (r.origin,r.batch)=(p.origin,p.batch) AND p.state='conflict'"
    echo 'PASS T09: invalid event receipt blocked export and resolution without a decision or audit'
fi
"$bin" conflicts --db @a --export "$case1" >branches.json
grep -q 'private-alpha' branches.json
grep -q 'private-bravo' branches.json
if [[ $# == 0 ]]; then
    # In the disposable container only, remove an unrelated sealed batch.
    # A decision must not reseal its events under a new batch number.
    next=$(sql a 'SELECT next_batch FROM pgmms.mesh')
    sql a "CREATE TABLE saved_packet AS SELECT * FROM pgmms.packets WHERE origin=(SELECT node_id FROM pgmms.node) AND batch=1;
           DELETE FROM pgmms.packets WHERE origin=(SELECT node_id FROM pgmms.node) AND batch=1"
    check a "SELECT count(*)=1 FROM saved_packet"
    reject resolve "$case1" B
    check a "SELECT next_batch=$next AND NOT EXISTS(SELECT FROM pgmms.packets WHERE body ? 'decision')
             AND NOT EXISTS(SELECT FROM pgmms.review_log WHERE action='resolve') FROM pgmms.mesh"
    sql a "INSERT INTO pgmms.packets TABLE saved_packet; DROP TABLE saved_packet"
    echo 'PASS: history gap prevents sealing a decision without changing the local counter'
fi
resolve "$case1" B | grep -Eq '"created": *true'
if [[ $# == 0 ]]; then
    sql a "UPDATE pgmms.receipts SET event_ids=ARRAY[123]::bigint[] WHERE tx='decision/$case1'"
    reject resolve "$case1" B
    sql a "UPDATE pgmms.receipts SET event_ids=ARRAY[]::bigint[] WHERE tx='decision/$case1'"
    echo 'PASS T09: repeated resolution required an intact decision receipt'
fi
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
from_c=$(packet_id a C 1)
from_b=$(packet_id a B 1)
[[ $from_c != "$from_b" ]]
check_export a "$from_b" B
check_export a "$from_c" C
reject resolve "$from_c" C
reject sync b c
on_b=$(packet_id b C 1)
[[ $on_b != "$from_c" ]]
reject "$bin" conflicts --db @b --export "$from_c"
check_export b "$on_b" C
check a "SELECT count(*)=2 FROM pgmms.packets WHERE state='conflict'"
echo 'PASS T09: three contenders retained, exports bound to the receiver and no binary decision'

# An extra change on another key must not be silently discarded.
sql a "BEGIN; INSERT INTO items VALUES(7,'raw-atomic',1,NULL); UPDATE items SET qty=10 WHERE id=2; COMMIT"
sql b "UPDATE items SET qty=20 WHERE id=2"
reject sync a b
check b 'SELECT NOT EXISTS(SELECT FROM items WHERE id=7)'
"$bin" conflicts --db @a >summary.json
if grep -Eq '"id":|raw-|private-' summary.json; then exit 1; fi
echo 'PASS: multi-event transaction stays quarantined with no partial decision'
atomic=$(packet_id b A 2)
[[ $atomic =~ ^[0-9a-f]{64}$ ]]
if [[ $# == 0 ]]; then
    sql b "UPDATE pgmms.receipts SET event_ids=array_reverse(event_ids)
        WHERE state='conflict' AND cardinality(event_ids)=2"
    check b "SELECT count(*)=1 FROM pgmms.receipts r JOIN pgmms.packets p USING(origin,batch)
        WHERE r.event_ids<>pgmms.packet_event_ids(p.body)"
    reject "$bin" conflicts --db @b --export "$atomic"
    if grep -Eq 'raw-|private-|original' rejected.log; then exit 1; fi
    check b "SELECT NOT EXISTS(SELECT FROM pgmms.review_log WHERE case_id='$atomic')"
    sql b "UPDATE pgmms.receipts SET event_ids=array_reverse(event_ids)
        WHERE state='conflict' AND cardinality(event_ids)=2"
fi
check_export b "$atomic" A
grep -q 'raw-atomic' packet.json
check b "SELECT (SELECT qty=20 FROM items WHERE id=2) AND NOT EXISTS(SELECT FROM items WHERE id=7)"
echo 'PASS T09: receiver exported the complete two-event transaction without applying either row'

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

# A visible value alone cannot tell whether the row was replaced or a
# writer deliberately restored that value. Keep B offline during a decision.
sql a "INSERT INTO items SELECT g,'seed',1,NULL FROM generate_series(10,15) g"
reject sync a b  # Earlier negative cases are still pending.
sql a "UPDATE items SET note='chosen' WHERE id=14"
sql b "UPDATE items SET note='superseded' WHERE id=14"
reject sync a b
final_case=$(open_case)
resolve "$final_case" A >/dev/null
sql b "UPDATE items SET qty=3 WHERE id=14"
sql a "BEGIN; UPDATE items SET qty=2 WHERE id=10;
       UPDATE items SET qty=1,note='reverted' WHERE id=10; COMMIT"
sql a "BEGIN; DELETE FROM items WHERE id=11;
       INSERT INTO items VALUES(11,'replacement',1,NULL); COMMIT"
sql b "BEGIN; UPDATE items SET note='must-roll-back' WHERE id=15;
       UPDATE items SET qty=3 WHERE id=10; COMMIT"
sql b "UPDATE items SET qty=3 WHERE id=11"
sql a "BEGIN; UPDATE items SET note=NULL WHERE id=12;
       UPDATE items SET note='seed' WHERE id=12; COMMIT"
sql b "UPDATE items SET qty=4 WHERE id=12"
for n in a b;do sql "$n" "UPDATE items SET note=NULL WHERE id=13";done
reject sync a b
values=$(sql a "SELECT string_agg(id||'='||qty,',' ORDER BY id) FROM items WHERE id IN (10,11,14)")
echo "A after late writes: $values"
[[ $values == '10=1,11=1,14=1' ]]
check a "SELECT note='seed' FROM items WHERE id=15"
check a "SELECT count(*)=1 FROM pgmms.packets WHERE state='conflict' AND reason='overlapping edit'
           AND body->'events'->1->'new'->>'id'='10'"
check a "SELECT count(*)=2 FROM pgmms.packets WHERE state='conflict' AND reason='row boundary changed'
           AND body->'events'->0->'new'->>'id' IN ('11','14')"
check b "SELECT count(*)=3 FROM items WHERE id IN (10,11,14) AND qty=3"
"$bin" conflicts --db @a >summary.json
grep -q 'row boundary changed' summary.json
if grep -Eq '"id":|must-roll-back|replacement|reverted|superseded' summary.json; then exit 1; fi
echo 'PASS: stale edits after field reversion, key reuse and decision quarantined atomically'
for n in a b;do
    check "$n" "SELECT note='seed' AND qty=4 FROM items WHERE id=12"
    check "$n" "SELECT note IS NULL FROM items WHERE id=13"
    check "$n" "SELECT count(*)=2 FROM pgmms.versions v CROSS JOIN LATERAL jsonb_each(v.edits) f
                CROSS JOIN LATERAL jsonb_each(f.value) e WHERE row_key=jsonb_build_object('id',13)"
done
history="SELECT jsonb_agg(to_jsonb(v) ORDER BY row_key) FROM pgmms.versions v WHERE row_key->>'id' IN ('12','13')"
[[ $(sql a "$history") == "$(sql b "$history")" ]]
echo 'PASS: disjoint edits after reversion and concurrent identical NULLs retain both histories'
date -u
