#!/usr/bin/env bash
# Only the networkless container or three strictly empty dedicated lab DBs.
# Damage packet storage only in this test's own newly created schema.
set -Eeuo pipefail
trap 'echo "archive test failed line=$LINENO caller=${BASH_LINENO[0]:-main}" >&2' ERR
umask 077
unset PGMMS_ARCHIVE
bin=${PGMMS:-/opt/pgmms}
sql(){ psql -XqAtw -v ON_ERROR_STOP=1 -d "service=$1" -c "$2"; }
check(){ [[ $(sql "$1" "$2") == t ]] || { echo "failed node=$1 line=${BASH_LINENO[0]}"; exit 1; }; }
reject(){ if "$@" >rejected.log 2>&1; then echo "unexpected success line=${BASH_LINENO[0]}"; exit 1; fi; }
if [[ ${1:-} == --lab ]];then
    [[ $# == 1 && $EUID != 0 && ${CASE_DATABASE:-} =~ ^pgmms_archive_[a-z0-9]{1,16}$ ]]
    [[ -O . && $(stat -c %a .) == 700 && -r ${PGPASSFILE:-} && -r ${PGSERVICEFILE:-} ]]
    [[ ! -e vault && ! -e report.json && ! -e rejected.log && -z ${PGMMS_PREVIOUS:-} ]]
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
    root=$(mktemp -d /tmp/archive.XXXXXXXX)
    cd "$root"
    install -m700 "$bin" pgmms
    bin="$root/pgmms"
    export PGHOST="$root" PGUSER=postgres PGSERVICEFILE="$root/services"
    initdb -D db --no-locale -E UTF8 --auth-local=peer --auth-host=reject >/dev/null
    pg_ctl -D db -o "-k $root -c listen_addresses=" -l "$root/server.log" -w start >/dev/null
    trap 'pg_ctl -D db -m fast -w stop >/dev/null' EXIT
    for n in a b c;do
        createdb "$n"
        printf '[%s]\nhost=%s\ndbname=%s\n' "$n" "$root" "$n" >>"$PGSERVICEFILE"
    done
fi
run(){ "$bin" run --once --peers @a,@b,@c >report.json; }
# Check the complete public report, including the distinction between a
# missing local packet and a missing archive file. Keep the DB read-only.
verify_vault(){
    local node=$1 receipts=$2 missing=$3 invalid=$4 gaps=$5 bad=$6 pending=$7
    local rc=0 ok=true history=true expected=0
    if ((gaps+bad)); then history=false; fi
    if ((missing+invalid+gaps+bad)) || [[ $pending == true ]]; then ok=false; expected=1; fi
    PGOPTIONS='-c default_transaction_read_only=on' "$bin" archive --db "@$node" --verify >report.json 2>rejected.log || rc=$?
    [[ $rc == "$expected" && ! -s rejected.log ]]
    printf '{"ok":%s,"receipts":%d,"verified":%d,"missing_files":%d,"invalid_files":%d,"history_ok":%s,"missing_packets":%d,"invalid_packets":%d,"unsealed":%s}\n' \
        "$ok" "$receipts" "$((receipts-missing-invalid))" "$missing" "$invalid" "$history" "$gaps" "$bad" "$pending" | cmp -s - report.json
}
state(){
    sql "$1" "SELECT count(*),pgmms.digest(jsonb_agg(to_jsonb(i) ORDER BY id)),
        (SELECT count(*) FROM pgmms.packets),
        (SELECT pgmms.digest(jsonb_agg(to_jsonb(p) ORDER BY origin,batch)) FROM pgmms.packets p),
        (SELECT pgmms.digest(jsonb_agg(to_jsonb(r) ORDER BY origin,batch)) FROM pgmms.receipts r),
        (SELECT pgmms.digest(jsonb_agg(to_jsonb(v) ORDER BY entity_id,row_key)) FROM pgmms.versions v),
        (SELECT count(*) FROM pgmms.packets WHERE state<>'applied') FROM items i"
}
identity(){
    sql "$1" "SELECT node_id,group_id,next_batch,(SELECT count(*) FROM pgmms.outbox),
        (SELECT count(*) FROM pgmms.review_log) FROM pgmms.node,pgmms.mesh"
}
equal(){
    local n s ref=''
    for n in a b c;do
        check "$n" "SELECT pgmms.receipts_match() AND NOT EXISTS(SELECT FROM pgmms.replaying)
            AND NOT EXISTS(SELECT FROM pgmms.packets WHERE state<>'applied' OR digest<>pgmms.digest(body))"
        s=$(state "$n")
        echo "stage=$1 node=$n $s"
        [[ -z $ref || $ref == "$s" ]]
        ref=$s
    done
}
date -u
"$bin" version
candidate=$bin
if [[ -n ${PGMMS_PREVIOUS:-} ]];then
    bin=$PGMMS_PREVIOUS
    [[ $("$bin" version) == 'pgmms 0.4.0' ]]
fi
sql a 'CREATE TABLE items(id integer PRIMARY KEY,qty numeric(26,6),note text)'
"$bin" init --db @a --node A --table public.items >/dev/null
psql -XqAtw -v ON_ERROR_STOP=1 -d service=a <<'SQL'
SELECT format('INSERT INTO items VALUES(%s,123456789123456789.123400,%L)',g,'private-'||g)
FROM generate_series(1,35) g ORDER BY g \gexec
SQL
for n in b c; do "$bin" invite --db @a | "$bin" join --db "@$n" --node "${n^^}" --from @a >/dev/null; done
run
mkdir -m 700 vault
export PGMMS_ARCHIVE="$PWD/vault"
bin=$candidate
if [[ -n ${PGMMS_PREVIOUS:-} ]];then
    reject "$bin" archive --db @a
    reject "$bin" status --db @a
    grep -Eq '"receipts_installed" *: *false' rejected.log
    sql a "UPDATE pgmms.packets SET digest='broken' WHERE batch=1"
    reject "$bin" init --db @a --node A --table public.items
    check a "SELECT to_regclass('pgmms.receipts') IS NULL"
    sql a "UPDATE pgmms.packets SET digest=pgmms.digest(body) WHERE batch=1"
    for n in a b c; do
        "$bin" init --db "@$n" --node "${n^^}" --table public.items >/dev/null
    done
    echo 'PASS: v0.4.0 history upgraded, damaged history rolled back the migration'
fi
equal initial
check a "SELECT count(*)=35 FROM pgmms.receipts"
verify_vault a 35 35 0 0 0 false
[[ -z $(find vault -mindepth 1 -print -quit) ]]
sql a "UPDATE items SET note=repeat('private-field',10000) WHERE id=1"
"$bin" archive --db @a >report.json
grep -q '"verified":35,"restored":0,"unsealed":true' report.json
pending=$(identity a)
verify_vault a 35 0 0 0 0 true
[[ $(identity a) == "$pending" ]]
PGMMS_ARCHIVE="$PWD/absent" "$bin" archive --verify --db @b --dir "$PWD/vault" >report.json
grep -q '"verified":35' report.json
[[ ! -e absent ]]
echo 'PASS T02: read-only verification counted missing files and unsealed work without backfill or sealing'
[[ $(find vault -name '*.pgmms' |wc -l) == 35 ]]
"$bin" archive --db @b --dir "$PGMMS_ARCHIVE" >report.json
grep -q '"verified":35,"restored":0,"unsealed":false' report.json
[[ $(find vault -name '*.pgmms' |wc -l) == 35 ]]
echo 'PASS: 35 sealed transactions backfilled in two pages, no re-sealing or duplicate files'
sql b "UPDATE items SET qty=3 WHERE id=1"
sql c "DELETE FROM items WHERE id=2"
run
grep -q '"archived":1' report.json
equal live
for n in a b c;do check "$n" "SELECT qty=3 AND length(note)=130000 FROM items WHERE id=1";done
[[ $(find vault -name '*.pgmms' |wc -l) == 38 ]]
echo 'PASS: disjoint edits, numeric precision, TOAST and deletion archived before transfer'

# A remote tail can disappear even while count(*)=max(batch). Restore
# the original conflict state from C's receipt without executing it.
sql b "UPDATE items SET note='private-b' WHERE id=3"
sql c "UPDATE items SET note='private-c' WHERE id=3"
reject run
check c "SELECT count(*)=1 FROM pgmms.packets WHERE state='conflict'"
conflict=$(state c)
sql c "DELETE FROM pgmms.packets WHERE state='conflict'"
unset PGMMS_ARCHIVE
reject "$bin" sync --db @c --peer @b
grep -q '"from_peer":1' rejected.log
[[ $(state c) == "$conflict" ]]
# The donor applied its own transaction. Its receipt must never resolve C's conflict.
sql c "DELETE FROM pgmms.packets WHERE state='conflict'"
export PGMMS_ARCHIVE="$PWD/vault"
"$bin" archive --db @c >report.json
grep -q '"restored":1' report.json
[[ $(state c) == "$conflict" ]]
id=$("$bin" conflicts --db @a |grep -oE '"id": *"[a-f0-9]{64}"' |cut -d'"' -f4)
"$bin" resolve --db @a --conflict "$id" --keep B >/dev/null
run
equal decision
# Includes the decision with zero events and the original 130 kB field.
verify_vault a 41 0 0 0 0 false
verify_vault c 41 0 0 0 0 false
echo 'PASS T02: all 41 archived transactions verified against two independent receipt sets'
echo 'PASS: both peer and archive recovery preserved the receiver conflict before resolution'

# Damage a body without changing its digest in the donor. A valid local
# receipt cannot make that copy trustworthy. A partially available set
# must not change the local database or publish a replacement file.
origin=$(sql a "SELECT node_id FROM pgmms.node")
head=$(sql a "SELECT digest FROM pgmms.packets WHERE origin='$origin' AND batch=1")
second=$(sql a "SELECT digest FROM pgmms.packets WHERE origin='$origin' AND batch=2")
[[ $head =~ ^[a-f0-9]{64}$ && $second =~ ^[a-f0-9]{64}$ ]]
before=$(state a)
sql a "DELETE FROM pgmms.packets WHERE digest IN ('$head','$second')"
after=$(state a)
mv "vault/$head.pgmms" first
mv "vault/$second.pgmms" second
sql b "UPDATE pgmms.packets SET body=body||jsonb_build_object('bad',true) WHERE digest='$second'"
reject "$bin" sync --db @a --peer @b
[[ $(state a) == "$after" && ! -e vault/$head.pgmms && ! -e vault/$second.pgmms ]]
sql b "UPDATE pgmms.packets SET body=body-'bad' WHERE digest='$second'"
# An intact peer must never mask an existing invalid archive entry.
printf 'private-broken' >"vault/$head.pgmms"
reject "$bin" sync --db @a --peer @b
[[ $(state a) == "$after" && $(cat "vault/$head.pgmms") == private-broken ]]
rm "vault/$head.pgmms"
ln -s ../first "vault/$head.pgmms"
reject "$bin" sync --db @a --peer @b
[[ $(state a) == "$after" && -L vault/$head.pgmms ]]
unlink "vault/$head.pgmms"
"$bin" sync --db @a --peer @b >report.json
grep -q '"restored":2,"from_peer":2' report.json
cmp first "vault/$head.pgmms"
cmp second "vault/$second.pgmms"
[[ $(state a) == "$before" ]]
echo 'PASS: two exact peer bodies repopulated missing files, corrupt copies and redirects refused'

# Missing source head, own decision tail, remote tombstone and the same
# decision on a receiver. No complete proof means no partial repair.
last=$(sql a "SELECT next_batch-1 FROM pgmms.mesh")
digest=$(sql a "SELECT digest FROM pgmms.packets WHERE origin='$origin' AND batch=$last AND body ? 'decision'")
[[ $digest =~ ^[a-f0-9]{64}$ ]]
expected=$(state a)
ia=$(identity a)
ib=$(identity b)
sql a "DELETE FROM pgmms.packets WHERE (origin='$origin' AND batch IN (1,$last))
       OR body->'events'->0->>'op'='DELETE'"
sql b "DELETE FROM pgmms.packets WHERE origin='$origin' AND batch=$last"
check a "SELECT (SELECT count(*) FROM pgmms.receipts)-count(*)=3 FROM pgmms.packets"
reject "$bin" status --db @a
grep -Eq '"missing_packets" *: *3' rejected.log
grep -Eq '"history_ok" *: *false' rejected.log
damaged=$(state a)
verify_vault a 41 0 0 3 0 false
[[ $(state a) == "$damaged" && $(identity a) == "$ia" ]]
mv "vault/$digest.pgmms" kept
verify_vault a 41 1 0 3 0 false
[[ ! -e vault/$digest.pgmms && $(state a) == "$damaged" ]]
reject "$bin" sync --db @a --peer @b
[[ $(state a) == "$damaged" ]]
printf 'private-broken' >"vault/$digest.pgmms"
verify_vault a 41 0 1 3 0 false
reject run
grep -q '"reason":"archive-unavailable"' report.json
if grep -q 'private-' report.json;then exit 1;fi
[[ $(state a) == "$damaged" && $(cat "vault/$digest.pgmms") == private-broken ]]
rm "vault/$digest.pgmms"
ln -s ../kept "vault/$digest.pgmms"
verify_vault a 41 0 1 3 0 false
[[ -L vault/$digest.pgmms && $(state a) == "$damaged" ]]
echo 'PASS T02: read-only verification separated three database gaps from absent, damaged and redirected files'
reject "$bin" archive --db @a
[[ $(state a) == "$damaged" ]]
unlink "vault/$digest.pgmms"
mv kept "vault/$digest.pgmms"
mv "vault/$head.pgmms" checked
echo 'PASS: missing, corrupted and redirected files leave all gaps and business rows untouched'
"$bin" sync --db @a --peer @b >report.json
grep -q '"restored":4,"from_peer":1' report.json
cmp checked "vault/$head.pgmms"
[[ $(state a) == "$expected" && $(state b) == "$expected" ]]
[[ $(identity a) == "$ia" && $(identity b) == "$ib" ]]
equal restored
"$bin" status --db @a >report.json
grep -Eq '"missing_packets" *: *0' report.json
grep -Eq '"history_ok" *: *true' report.json
run
[[ $(grep -o '"transactions":0' report.json |wc -l) == 6 ]]
echo 'PASS: sync restored four bodies with exact receipts, no new events, decisions or row changes'

# Restoration with a local unsealed write must preserve that write and
# must not assign a replacement batch to an earlier transaction.
sql a "DELETE FROM pgmms.packets WHERE origin='$origin' AND batch=1"
mv "vault/$head.pgmms" pending
sql a "INSERT INTO items VALUES(99,42,'private-after-gap')"
sql c "UPDATE items SET qty=100 WHERE id=4"
run
grep -q '"restored":1,"from_peer":1' report.json
cmp pending "vault/$head.pgmms"
equal resumed
for n in a b c;do
    check "$n" "SELECT (SELECT count(*) FROM items)=35
      AND NOT EXISTS(SELECT FROM items WHERE id=2)
      AND (SELECT note='private-b' FROM items WHERE id=3)
      AND (SELECT qty=100 FROM items WHERE id=4)
      AND (SELECT qty=42 FROM items WHERE id=99)
      AND (SELECT count(*) FROM pgmms.packets)=43"
done
[[ $(find vault -type f |wc -l) == 43 ]]
for f in vault/*.pgmms;do
    [[ $(stat -c %a "$f") == 600 && $(sha256sum "$f"|cut -d' ' -f1).pgmms == "$(basename "$f")" ]]
done
echo 'PASS: run repaired history before sealing new writes, all three nodes reached 43 packets'
if [[ ${1:-} != --lab ]]; then
    # Exercise the business-side fence in standard CI without a pgactive
    # build. The full controller tests use real, isolated relay clusters.
    # Mutate only disposable container receipts. Archive content stays exact.
    sql a "UPDATE pgmms.receipts SET event_ids=ARRAY[0]::bigint[] WHERE digest='$head'"
    verify_vault a 43 0 1 0 1 false
    sql a "UPDATE pgmms.receipts r SET event_ids=pgmms.packet_event_ids(p.body)
           FROM pgmms.packets p WHERE (r.origin,r.batch)=(p.origin,p.batch) AND p.digest='$head'"
    verify_vault a 43 0 0 0 0 false
    echo 'PASS T02: an intact file failed verification against inconsistent event positions'
    owner=$(sql a 'SELECT gen_random_uuid()')
    for n in a b c; do
        sql "$n" "UPDATE pgmms.controller SET owner_id='$owner',member_id=node_id,
            cluster_id=group_id,endpoint=pgmms.endpoint(),generation=2 FROM pgmms.node,pgmms.mesh"
    done
    reject "$bin" invite --db @a
    reject "$bin" sync --db @a --peer @c
    PGMMS_CONTROL="$owner/1" reject "$bin" sync --db @a --peer @c
    "$bin" archive --db @a |grep -q '"verified":43'
    verify_vault a 43 0 0 0 0 false
    PGMMS_CONTROL="$owner/2" run
    sql a 'CREATE DATABASE duplicate TEMPLATE c'
    PGMMS_CONTROL="$owner/2" reject "$bin" sync --db @a --peer duplicate
    reject "$bin" archive --verify --db duplicate
    if grep -Eq 'private-|duplicate|[0-9a-f]{64}|"verified"' rejected.log; then exit 1; fi
    reject "$bin" status --db duplicate
    grep -q '"identity_ok": false' rejected.log
    sql c "UPDATE pgmms.members SET state='retired' WHERE member_id=(SELECT node_id FROM pgmms.node)"
    PGMMS_CONTROL="$owner/2" reject "$bin" sync --db @a --peer @c
    reject "$bin" archive --verify --db @c
    if grep -Eq 'private-|@c|[0-9a-f]{64}|"verified"' rejected.log; then exit 1; fi
    reject "$bin" status --db @c
    grep -q '"local_state": "retired"' rejected.log
    echo 'PASS: controller generation, archive access, database clone and retired member checks'
fi
date -u
