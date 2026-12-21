#!/usr/bin/env bash
# Run from a NEW private lab directory on A. See docs/acceptance/managed-t01.md.
# Never start or stop a business instance here. The lab operator owns C.
set -euo pipefail
umask 077
export PGCONNECT_TIMEOUT=5 PGMMS_PEERS=@a,@b,@c
manager=$(cd "$(dirname "$0")/../deploy/pgactive" && pwd -P)/managed.sh
base=$PWD/relays
[[ $EUID != 0 && $(stat -c %a .) == 700 && -O . ]]
[[ ${T01_DATABASE:-} =~ ^pgmms_t01_[a-z0-9]{1,20}$ ]]
[[ -r ${PGSERVICEFILE:-} && -r ${PGPASSFILE:-} ]]
sql(){ psql -XqAtw -v ON_ERROR_STOP=1 -d "service=$1" -c "$2"; }
identity(){
    sql "$1" "SELECT current_database(),system_identifier,node_id,group_id
              FROM pg_control_system(),pgmms.node,pgmms.mesh"
}
check(){
    local n
    for n in "$@"; do
        [[ $(identity "$n") == "$(cat "identity.$n")" ]]
        [[ $(cat "identity.$n") == "$T01_DATABASE|"* ]]
    done
    [[ $(cat relays/state) == 'pgmms-v1 active 1' ]]
}
controller(){
    local pid
    pid=$(cat controller.pid)
    [[ $pid =~ ^[1-9][0-9]*$ && -O /proc/$pid ]]
    [[ $(tr '\0' ' ' <"/proc/$pid/cmdline") == "bash $manager run $base " ]]
}
prepare(){
    local n i=0 id seen=' '
    [[ ! -e relays && ! -e controller.pid && ! -e identity.a ]]
    for n in a b c; do
        # Check the PG runtime before admitting any node. Minimal lab
        # images may have JIT enabled but lack the matching LLVM library.
        [[ $(sql "$n" "SELECT current_setting('jit')='off' OR pg_jit_available()") == t ]]
        id=$(sql "$n" "SELECT system_identifier FROM pg_control_system()
              WHERE current_database()='$T01_DATABASE' AND current_setting('server_version_num')::int BETWEEN 180007 AND 189999
                AND to_regnamespace('pgmms') IS NULL
                AND NOT EXISTS(SELECT FROM pg_class WHERE relnamespace='public'::regnamespace AND relkind IN ('r','p','f','v','m'))")
        [[ $id =~ ^[0-9]+$ && $seen != *" $id "* ]]
        seen+="$id "
    done
    sql a 'CREATE TABLE t01_items(id integer PRIMARY KEY,note text NOT NULL)'
    pgmms init --db @a --node A --table public.t01_items
    for n in b c; do pgmms invite --db @a | pgmms join --from @a --db "@$n" --node "${n^^}"; done
    bash "$manager" once "$base" >provision.json
    for n in a b c; do
        identity "$n" | tee "identity.$n"
        i=$((i+1))
        sql "$n" "INSERT INTO t01_items VALUES($i,'$n')"
    done
    check a b c
    bash "$manager" once "$base" >initial.json
    [[ $(grep -o '"path":"pgactive"' initial.json | wc -l) == 6 ]]
    for n in a b c; do [[ $(sql "$n" 'SELECT count(*) FROM t01_items') == 3 ]]; done
    nohup bash "$manager" run "$base" >rounds.jsonl 2>controller.log </dev/null &
    echo $! >controller.pid
    echo "ready $(date -u +%FT%TZ) controller=$!"
}
await_rows(){
    local n=$1 expected=$2 deadline=$((SECONDS+420))
    until [[ $(sql "$n" 'SELECT count(*) FROM t01_items') == "$expected" ]]; do
        controller
        ((SECONDS<deadline)) || return 1
        sleep 2
    done
    echo "utc=$(date -u +%FT%TZ) node=$n rows=$expected"
}
offline(){
    controller
    check a b
    if sql c 'SELECT 1' >/dev/null 2>&1; then echo 'expected C offline'; exit 1; fi
    local n first=10001
    for n in a b; do
        sql "$n" "BEGIN;
           INSERT INTO t01_items SELECT i,'$n' FROM generate_series($first,$first+4999) AS i;
           UPDATE t01_items SET note='updated-$n' WHERE id=$first;
           DELETE FROM t01_items WHERE id=$first+1;
           COMMIT;"
        first=$((first+5000))
    done
    await_rows a 10001
    await_rows b 10001
    if sql c 'SELECT 1' >/dev/null 2>&1; then exit 1; fi
    controller
    echo "A and B caught up while C was offline"
}
verify(){
    controller
    check a b c
    await_rows c 10001
    local n result snapshot='' expected
    for n in a b c; do
        result=$(sql "$n" "WITH expected AS (
            SELECT * FROM (VALUES(1,'a'),(2,'b'),(3,'c')) x(id,note)
            UNION ALL SELECT i,CASE WHEN i=10001 THEN 'updated-a' WHEN i=15001 THEN 'updated-b'
                      WHEN i<15001 THEN 'a' ELSE 'b' END
            FROM generate_series(10001,20000) i WHERE i NOT IN (10002,15002))
            SELECT count(*),
              (SELECT count(*) FROM (SELECT * FROM expected EXCEPT SELECT * FROM t01_items) q),
              (SELECT count(*) FROM pgmms.packets),
              (SELECT count(*) FROM pgmms.packets WHERE state<>'applied' OR digest<>pgmms.digest(body)),
              (SELECT count(*) FROM pgmms.versions),
              (SELECT count(*) FROM pgmms.versions WHERE deleted),
              (SELECT count(*) FROM (SELECT origin FROM pgmms.packets GROUP BY origin HAVING min(batch)=1 AND max(batch)=count(*)) q),
              md5(string_agg(to_jsonb(i)::text,chr(10) ORDER BY id)),
              (SELECT md5(string_agg(digest,',' ORDER BY origin,batch)) FROM pgmms.packets),
              (SELECT md5(string_agg(to_jsonb(v)::text,',' ORDER BY entity_id,row_key)) FROM pgmms.versions v),
              pgmms.digest(pgmms.manifest()) FROM t01_items i")
        echo "guest=$n state=$result"
        [[ $result == '10001|0|5|0|10003|2|3|'* && ( -z $snapshot || $snapshot == "$result" ) ]]
        snapshot=$result
        expected=5003
        if [[ $n == c ]]; then expected=1; fi
        [[ $(sql "$n" 'SELECT count(*) FROM pgmms.outbox') == "$expected" ]]
    done
    check a b c
    controller
    echo "PASS: C automatically caught up, original identities, values, histories, tombstones and schema agree"
}
case ${1:-} in
    prepare) prepare ;;
    offline) offline ;;
    verify) verify ;;
    stop) controller; kill -TERM "$(cat controller.pid)" ;;
    *) echo 'usage: managed-offline.sh prepare|offline|verify|stop' >&2; exit 2 ;;
esac
