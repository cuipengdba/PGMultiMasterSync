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

[[ $# == 1 && ( $1 == --lab || $1 == --managed || $1 == --soak ) && $PGMMS == /* && -x $PGMMS ]]
managed=false
process='(pgmms)'
if [[ $1 == --managed || $1 == --soak ]];then
    managed=true
    process='(bash)'
    tests=$(cd "$(dirname "$0")" && pwd -P)
    manager=$tests/../deploy/pgactive/managed.sh
    base=$PWD/relays
    [[ -r $manager && ! -e $base && ! -L $base && -r $tests/network-report.py ]]
    command -v python3 >/dev/null
    export PGMMS_PEERS=@a,@b,@c
    if [[ $1 == --soak ]];then
        python3 -B "$tests/managed-soak.py" --preflight
        sha256sum "$PGMMS" "$tests"/{network.sh,network-report.py,managed-soak.py} \
            "$tests"/../deploy/pgactive/{managed.sh,membership.sh,maintenance.sh,relay.sql} >program.sha
    fi
fi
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
if $managed;then
    bash "$manager" once "$base" >seed.json
    [[ $(cat "$base/state") == 'pgmms-v1 active 1' ]]
    sha256sum "$base"/{identity,control,state} "$base"/g1/t{a,b,c}.pgid vault/*.pgmms >initial.sha
else
    "$PGMMS" run --peers @a,@b,@c --once >seed.json
fi
identity(){
    for n in a b c; do
        sql "$n" 'SELECT system_identifier,node_id,group_id,pgmms.transfer_digest(),generation,
            owner_id IS NOT NULL,pg_postmaster_start_time()
            FROM pg_control_system(),pgmms.node,pgmms.mesh,pgmms.controller'
    done
}
identity >before
for n in a b c; do [[ $(sql "$n" 'SELECT count(*) FROM items') == 2 ]]; done

# Only signal our own child. A dead worker must never count as convergence.
alive(){
    local pid comm state parent rest
    read -r pid comm state parent rest <"/proc/$worker/stat" || return 1
    [[ $pid == "$worker" && $comm == "$process" && $parent == "$$" && $state != Z ]]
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

if $managed;then
    if [[ $1 == --soak ]];then date -u +%FT%TZ >exercise-start;fi
    bash "$manager" run "$base" >rounds.jsonl 2>worker.log &
else
    "$PGMMS" run --peers @a,@b,@c --interval 1s >rounds.jsonl 2>worker.log &
fi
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
if $managed;then
    # A missing business member permits direct sync of the healthy pair only.
    until grep -qx 'relay: incomplete business group, no cutover' worker.log &&
          grep -qx 'relay round failed exit=1, retrying' worker.log &&
          grep -q '"path":"direct"' rounds.jsonl; do guard; done
    sha256sum -c --status initial.sha
else
    until awk '/"left":"@a","right":"@b","state":"ok"/ && gsub(/"reason":"connection"/,"&")==2 {
        if ($0 ~ /"retry_after_ms":/) deferred=1
        else failed=1
    } END {exit !(failed && deferred)}' rounds.jsonl; do guard; done
fi
echo "PASS: A and B each have 402 rows during isolation after $((SECONDS-started))s"
touch offline
until pg_isready -q -d service=c -t 2; do guard; done
restored=$SECONDS
echo "C reachable again after $((restored-started))s from cut marker"
extra=0
if $managed;then
    # The statement snapshot proves a B transaction was still missing on C
    # when C accepted a new write over the restored TCP connection.
    [[ $(sql c "INSERT INTO items SELECT 44,44,'recovering'
        WHERE NOT EXISTS(SELECT FROM items WHERE id=20001) RETURNING id") == 44 ]]
    extra=1
    echo 'PASS: C accepted another write with outstanding B data after reconnect'
fi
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
            AND count(*) FILTER(WHERE id=44 AND qty=44 AND note='recovering')=$extra
            AND count(*) FILTER(WHERE id/10000 IN (1,2,3) AND id%10000 BETWEEN 1 AND 200
                AND qty=id AND note=md5(id::text))=600
            AND (SELECT count(*) FROM pgmms.versions WHERE deleted)=1
            AND (SELECT count(*)=$packets AND bool_and(state='applied' AND digest=pgmms.digest(body)) FROM pgmms.packets)
            AND (SELECT count(*) FROM pgmms.receipts)=$packets
            AND (SELECT count(*) FROM (SELECT origin FROM pgmms.packets GROUP BY origin
                HAVING min(batch)=1 AND count(*)=max(batch)) AS contiguous)=3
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
verify $((601+extra)) $((33+extra))
wc -l <rounds.jsonl >caught-up
echo "PASS: verified catch-up and idle after $((SECONDS-restored))s from first successful probe"
for n in a b c; do sql "$n" "INSERT INTO items VALUES(ascii('$n'),1,'after')"; done
mark=$(wc -l <rounds.jsonl)
for n in a b c; do
    until [[ $(sql "$n" "SELECT count(*) FROM items WHERE id BETWEEN 97 AND 99 AND note='after'") == 3 ]]; do guard; done
done
until idle "$mark"; do guard; done
verify $((604+extra)) $((36+extra))
alive
trap - EXIT
stop
if $managed;then
    [[ ! -e $base/g2 && ! -e $base/g1/maintenance ]]
    for n in ta tb tc; do [[ ! -e $base/g1/$n/postmaster.pid ]]; done
    sha256sum -c --status initial.sha
    [[ $(find vault -name '*.pgmms' -type f | wc -l) == 37 ]]
    python3 "$tests/network-report.py"
fi
echo 'PASS: one uninterrupted worker and three writable nodes after reconnect'
if [[ $1 == --soak ]]; then
    # The first controller and all three relays have exited. Restart the
    # same generation without join, reseed, or a change of endpoint.
    sha256sum -c --status program.sha
    bash "$manager" run "$base" >soak.jsonl 2>soak-worker.log &
    worker=$!
    trap stop EXIT
    python3 -B -u "$tests/managed-soak.py" "$worker"
    alive
    trap - EXIT
    stop
    for n in ta tb tc; do [[ ! -e $base/g1/$n/postmaster.pid ]]; done
    sha256sum -c --status initial.sha program.sha
    date -u +%FT%TZ >exercise-end
    echo 'PASS: planned partition, recovery write, restart and timed checks complete'
fi
