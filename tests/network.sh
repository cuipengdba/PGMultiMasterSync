#!/usr/bin/env bash
# Three disposable Linux PostgreSQL 18 clusters. An external lab operator
# isolates C's database port and restores it. This script never alters networking.
set -Eeuo pipefail
trap 'echo "network test failed line=$LINENO" >&2' ERR
umask 077
export LC_ALL=C TZ=UTC PGCONNECT_TIMEOUT=2
[[ $EUID != 0 && ${CASE_DATABASE:-} =~ ^pgmms_network_[a-z0-9]{1,16}$ ]]
[[ -O . && $(stat -c %a .) == 700 && -z ${PGHOSTADDR:-} && -z ${PGSERVICE:-} ]]

sql(){ psql -XqAtw -v ON_ERROR_STOP=1 -d "service=$1" -c "$2"; }
# Ten separate commits of twenty rows on each writer.
batch(){
    local start=$1
    psql -XqAtw -v ON_ERROR_STOP=1 -d "$2" <<SQL
SELECT format('INSERT INTO items SELECT i,i,md5(i::text) FROM generate_series(%s,%s) i',
              $start+20*n+1,$start+20*n+20) FROM generate_series(0,9) n
\gexec
SQL
}

if [[ ${1:-} == --isolated ]]; then
    # Use only a local Unix socket on C, and check the system ID seen by A.
    [[ $# == 2 && $2 =~ ^[0-9]+$ && $PGHOST == /* ]]
    local_c(){ psql -XqAtw -v ON_ERROR_STOP=1 -h "$PGHOST" -d "$CASE_DATABASE" -c "$1"; }
    [[ $(local_c "SELECT system_identifier FROM pg_control_system(),pgmms.node
        WHERE node_name='C' AND current_database()='$CASE_DATABASE'
          AND (SELECT count(*) FROM items)=2") == "$2" ]]
    local_c 'BEGIN; UPDATE items SET qty=7 WHERE id=1; DELETE FROM items WHERE id=2; COMMIT'
    batch 30000 "$CASE_DATABASE"
    [[ $(local_c "SELECT count(*) FROM items WHERE id>30000 OR (id=1 AND qty=7 AND note='old')") == 201 ]]
    [[ $(local_c 'SELECT count(*) FROM items') == 201 ]]
    echo 'PASS: C committed a concurrent update, a delete and 200 inserts locally'
    exit 0
fi

[[ $# == 1 && $1 == --lab && $PGMMS == /* && -x $PGMMS ]]
[[ $PGSERVICEFILE == /* && -r $PGSERVICEFILE && $PGPASSFILE == /* && -r $PGPASSFILE ]]
[[ -z ${PGMMS_BASELINE:-} && ! -e ready && ! -e cut && ! -e offline && ! -e rounds.jsonl ]]
export PGMMS_ARCHIVE="$PWD/vault"
mkdir -m700 "$PGMMS_ARCHIVE"
seen=' '
for n in a b c; do
    id=$(sql "$n" "SELECT system_identifier FROM pg_control_system()
        WHERE current_database()='$CASE_DATABASE' AND current_setting('server_version_num')::int/10000=18
        AND to_regnamespace('pgmms') IS NULL AND NOT EXISTS(
            SELECT FROM pg_class WHERE relnamespace='public'::regnamespace AND relkind IN ('r','p','v','m','f','S'))")
    [[ $id =~ ^[0-9]+$ && $seen != *" $id "* ]]
    seen+="$id "
done
c_id=$id
sql a 'CREATE TABLE items (id integer PRIMARY KEY,qty integer,note text)'
"$PGMMS" init --db @a --node A --table public.items >/dev/null
"$PGMMS" invite --db @a | "$PGMMS" join --db @b --node B --from @a >/dev/null
"$PGMMS" invite --db @a | "$PGMMS" join --db @c --node C --from @a >/dev/null
sql a "INSERT INTO items VALUES(1,0,'old'),(2,0,'remove')"
"$PGMMS" run --peers @a,@b,@c --once >seed.json
identity(){
    for n in a b c; do
        sql "$n" 'SELECT system_identifier,node_id,group_id FROM pg_control_system(),pgmms.node,pgmms.mesh'
    done
}
identity >before
for n in a b c; do [[ $(sql "$n" 'SELECT count(*) FROM items') == 2 ]]; done

# Only signal our own child. A dead worker must never count as convergence.
alive(){
    local pid comm state parent rest
    read -r pid comm state parent rest <"/proc/$worker/stat" || return 1
    [[ $pid == "$worker" && $comm == '(pgmms)' && $parent == "$$" && $state != Z ]]
}
stop(){
    if alive; then kill -TERM "$worker"; fi
    wait "$worker"
}
guard(){ alive && (( SECONDS < deadline )) || exit 1; sleep 1; }
idle(){
    awk -v from="$1" 'NR>from && gsub(/"state":"ok"/,"&")==3 &&
        gsub(/"transactions":0/,"&")==6 {reached=1} END {exit !reached}' rounds.jsonl
}
burst(){
    local expected=$1 i child rc
    local -a clients=()
    for i in {1..8}; do
        "$PGMMS" status --db @c >/dev/null 2>&1 &
        clients+=("$!")
    done
    local failures=0
    for child in "${clients[@]}"; do
        rc=0
        wait "$child" || rc=$?
        if ((rc!=expected)); then failures=$((failures+1)); fi
    done
    [[ $failures == 0 ]]
    echo "PASS: 8 concurrent status clients returned exit=$expected"
}

"$PGMMS" run --peers @a,@b,@c --interval 1s >rounds.jsonl 2>worker.log &
worker=$!
trap stop EXIT
deadline=$((SECONDS+300))
until idle 0; do guard; done
echo "$c_id" >ready
until [[ -f cut ]]; do guard; done
started=$SECONDS
rc=0
pg_isready -q -d service=c -t 2 || rc=$?
[[ $rc == 2 ]]
burst 1
sql a "UPDATE items SET note='edited' WHERE id=1"
batch 10000 service=a
batch 20000 service=b
# A and B must make progress while both links to C are failing.
deadline=$((SECONDS+180))
for n in a b; do
    until [[ $(sql "$n" "SELECT count(*)=402 AND count(*) FILTER(WHERE id=1 AND qty=0 AND note='edited')=1
        AND max(id)=20200 FROM items") == t ]]; do guard; done
done
until awk '/"left":"@a","right":"@b","state":"ok"/ && gsub(/"reason":"connection"/,"&")==2 {
    if ($0 ~ /"retry_after_ms":/) deferred=1
    else failed=1
} END {exit !(failed && deferred)}' rounds.jsonl; do guard; done
echo "PASS: A and B each have 402 rows during isolation, failed and deferred links observed after $((SECONDS-started))s"
touch offline
until pg_isready -q -d service=c -t 2; do guard; done
restored=$SECONDS
echo "C reachable again after $((restored-started))s from cut marker"
mark=$(wc -l <rounds.jsonl)
for wave in 1 2 3; do burst 0; done

verify(){
    local expected=$1 packets=$2 reference='' proof n
    for n in a b c; do
        proof=$(sql "$n" "SELECT pgmms.digest(jsonb_agg(to_jsonb(i) ORDER BY id)),
            (SELECT pgmms.digest(jsonb_agg(to_jsonb(v) ORDER BY entity_id,row_key)) FROM pgmms.versions v),
            (SELECT pgmms.digest(jsonb_agg(to_jsonb(p) ORDER BY origin,batch)) FROM pgmms.packets p)
            FROM items i HAVING count(*)=$expected AND count(*) FILTER(WHERE id=1 AND qty=7 AND note='edited')=1
            AND count(*) FILTER(WHERE id=2)=0
            AND count(*) FILTER(WHERE id/10000 IN (1,2,3) AND id%10000 BETWEEN 1 AND 200
                AND qty=id AND note=md5(id::text))=600
            AND (SELECT count(*) FROM pgmms.versions WHERE deleted)=1
            AND (SELECT count(*)=$packets AND bool_and(state='applied') FROM pgmms.packets)
            AND pgmms.ledger_ok() AND pgmms.receipts_match()")
        [[ -n $proof && ( -z $reference || $reference == "$proof" ) ]]
        reference=$proof
        "$PGMMS" status --db "@$n" >/dev/null
    done
    identity >after
    cmp before after
    echo "PASS: $expected rows, $packets applied transactions, one tombstone, equal data/version/packet digests $reference"
}
deadline=$((SECONDS+300))
until idle "$mark"; do guard; done
verify 601 33
echo "PASS: verified catch-up and idle after $((SECONDS-restored))s from first successful probe"
for n in a b c; do sql "$n" "INSERT INTO items VALUES(ascii('$n'),1,'after')"; done
mark=$(wc -l <rounds.jsonl)
for n in a b c; do
    until [[ $(sql "$n" "SELECT count(*) FROM items WHERE id BETWEEN 97 AND 99 AND note='after'") == 3 ]]; do guard; done
done
until idle "$mark"; do guard; done
verify 604 36
alive
trap - EXIT
stop
echo 'PASS: one uninterrupted worker and three writable nodes after reconnect'
