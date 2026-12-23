#!/usr/bin/env bash
# Use disposable clusters only. A runs these checks, C owns the physical
# copies. For the VM rehearsal, invoke individual phases from the lab host.
set -euo pipefail
umask 077
trap 'echo "backup check failed at line $LINENO" >&2' ERR
sql(){ psql -XqAtw -v ON_ERROR_STOP=1 -d "service=$1" -c "$2"; }
round(){ "$PGMMS" run --once --peers "${2:-@a,@b,@c}" >"$1.json"; }
identity(){
    for n in a b c; do
        sql "$n" 'SELECT system_identifier,node_id,group_id,pgmms.transfer_digest()
            FROM pg_control_system(),pgmms.node,pgmms.mesh'
    done
}
seed(){
    local n id seen=' '
    for n in a b c; do
        id=$(sql "$n" "SELECT system_identifier FROM pg_control_system()
            WHERE current_database()='$CASE_DATABASE' AND current_setting('server_version_num')::int BETWEEN 180007 AND 189999
            AND current_setting('fsync')='on' AND current_setting('data_checksums')='on'
            AND to_regnamespace('pgmms') IS NULL AND NOT EXISTS(
              SELECT FROM pg_class WHERE relnamespace='public'::regnamespace AND relkind IN ('r','p','v','m','f','S'))")
        [[ $id =~ ^[0-9]+$ && $seen != *" $id "* ]]
        seen+="$id "
    done
    sql a 'CREATE TABLE items(id int PRIMARY KEY,qty int)'
    "$PGMMS" init --db @a --node A --table public.items >/dev/null
    "$PGMMS" invite --db @a | "$PGMMS" join --db @b --node B --from @a >/dev/null
    "$PGMMS" invite --db @a | "$PGMMS" join --db @c --node C --from @a >/dev/null
    sql a 'INSERT INTO items VALUES(1,1)'
    sql b 'INSERT INTO items VALUES(2,2)'
    sql c 'INSERT INTO items VALUES(3,3)'
    round seed
    identity >before
    [[ $(sql c 'SELECT count(*) FROM pgmms.packets') == 3 ]]
    echo 'PASS: three origins, three distinct database systems'
}
advance(){
    identity | cmp - before
    sql c 'BEGIN; UPDATE items SET qty=11 WHERE id=1; DELETE FROM items WHERE id=2;
           INSERT INTO items VALUES(4,4); COMMIT'
    round sealed
    for n in a b c;do
        [[ $(sql "$n" 'SELECT count(*) FROM pgmms.packets') == 4 ]]
    done
    # In the new backup, this commit is still only in the local outbox.
    sql c 'INSERT INTO items VALUES(5,5)'
    [[ $(sql c 'SELECT next_batch FROM pgmms.mesh') == 3 ]]
    echo 'PASS: C batch 2 replicated, another committed transaction still unsealed'
}
offline(){
    if sql c 'SELECT 1' >/dev/null 2>&1; then exit 1; fi
    sql a 'INSERT INTO items VALUES(6,6)'
    sql b 'INSERT INTO items VALUES(7,7)'
    round offline @a,@b
    echo 'PASS: A and B continue writing with C offline'
}
reject(){
    local rc=0
    round "$1" || rc=$?
    if ((rc==0));then
        if [[ $1 == equal && $(sql a 'SELECT count(*) FROM items WHERE id=4') == 1 &&
              $(sql c 'SELECT count(*) FROM items WHERE id=4') == 0 ]];then
            echo 'FAIL: equal watermarks returned success for different committed rows' >&2
        fi
        exit 1
    fi
    [[ $rc == 1 ]]
    awk -v code="$2" 'gsub(/"state":"ok"/,"&")==1 && gsub(/"state":"retry"/,"&")==2 &&
        gsub("\"reason\":\""code"\"","&")==2 {ok=1} END {exit !ok}' "$1.json"
    [[ $(sql c 'SELECT count(*) FROM items WHERE id IN (6,7,8)') == 0 ]]
    for n in a b;do
        [[ $(sql "$n" 'SELECT count(*) FROM items WHERE id IN (40,50)') == 0 ]]
    done
    echo "PASS: $1 rejected twice ($2), no exchange with C"
}
# Compare diagnostics with the transfer guard using real physical restores.
# The lab can opt in by providing the separately verified monitor binary.
monitor_fork(){
    [[ -n ${PGMMS_MONITOR:-} ]] || return 0
    local stage=$1 expected=$2 rc=0 target line
    PGOPTIONS='-c default_transaction_read_only=on' "$PGMMS_MONITOR" --peers @a,@b,@c \
        --format prometheus >"$stage.prom" 2>"$stage.err" || rc=$?
    [[ $rc == 1 && ! -s $stage.err ]]
    for target in 1 2; do
        line=$(grep "^pgmms_direction_state{source=\"3\",target=\"$target\"," "$stage.prom")
        echo "$stage $line"
        [[ $line == "pgmms_direction_state{source=\"3\",target=\"$target\",state=\"$expected\"} 1" ]]
        if grep -q "^pgmms_missing_deliveries{source=\"3\",target=\"$target\"}" "$stage.prom"; then exit 1; fi
        grep -qx "pgmms_direction_state{source=\"$target\",target=\"3\",state=\"behind\"} 1" "$stage.prom"
    done
}
fork(){
    identity | cmp - before
    reject behind history-regressed
    monitor_fork behind receiver-ahead
    # Fault injection on the disposable stale restore only. Reuse one
    # published sequence number, then run past the good peer's watermark.
    sql c 'INSERT INTO items VALUES(40,40)'
    sql c 'SELECT pgmms.seal()' >/dev/null
    [[ $(sql c 'SELECT next_batch FROM pgmms.mesh') == 3 ]]
    reject equal history-diverged
    monitor_fork equal history-diverged
    sql c 'INSERT INTO items VALUES(50,50)'
    sql c 'SELECT pgmms.seal()' >/dev/null
    sql a 'INSERT INTO items VALUES(8,8)'
    reject longer history-diverged
    monitor_fork longer history-diverged
    if [[ -n ${PGMMS_MONITOR:-} ]]; then
        echo 'PASS: monitor distinguished a stale sender, equal and longer forks from real delivery lag'
    fi
    [[ $(sql b 'SELECT count(*) FROM items WHERE id=8') == 1 ]]
    echo 'PASS: healthy pair continues during fork'
}
verify(){
    local n proof ref=''
    identity | cmp - before
    [[ $(sql c 'SELECT next_batch=3 AND (SELECT count(*) FROM items WHERE id=5)=1 FROM pgmms.mesh') == t ]]
    round recover
    for n in a b c; do
        [[ $(sql "$n" 'SELECT array_agg(id ORDER BY id)=ARRAY[1,3,4,5,6,7,8] FROM items') == t ]]
    done
    sql c 'INSERT INTO items VALUES(9,9)'
    round post
    round idle
    awk 'gsub(/"transactions":0/,"&")==6 {ok=1} END {exit !ok}' idle.json
    for n in a b c; do
        proof=$(sql "$n" "SELECT pgmms.digest(jsonb_agg(to_jsonb(i) ORDER BY id)),
            (SELECT pgmms.digest(jsonb_agg(to_jsonb(v) ORDER BY entity_id,row_key)) FROM pgmms.versions v),
            (SELECT pgmms.digest(jsonb_agg(to_jsonb(p) ORDER BY origin,batch)) FROM pgmms.packets p)
            FROM items i HAVING array_agg(id ORDER BY id)=ARRAY[1,3,4,5,6,7,8,9]
            AND bool_and(qty=CASE WHEN id=1 THEN 11 ELSE id END)
            AND (SELECT count(*) FROM pgmms.versions WHERE deleted)=1
            AND (SELECT count(*)=9 AND bool_and(state='applied')
                 AND sum(jsonb_array_length(body->'events'))=11 FROM pgmms.packets)
            AND (SELECT count(*) FROM pgmms.receipts)=9 AND pgmms.receipts_match() AND pgmms.ledger_ok()")
        [[ -n $proof && ( -z $ref || $ref == "$proof" ) ]]
        ref=$proof
        "$PGMMS" status --db "@$n" >/dev/null
    done
    identity | cmp - before
    echo "PASS: rows=8 tombstones=1 packets=9 events=11, identical data/version/packet digests $ref"
}

if [[ ${1:-} == --lab ]];then
    [[ $# == 2 && $CASE_DATABASE =~ ^pgmms_backup_[a-z0-9]+$ && $PGMMS == /* && -x $PGMMS ]]
    case "$2" in seed|advance|offline|fork|verify) "$2";; *) exit 64;; esac
    exit
fi
[[ $# == 0 && -f /.dockerenv && $(id -un) == postgres && $(ls /sys/class/net) == lo ]]
tests=$(cd "$(dirname "$0")" && pwd)
dir=$(mktemp -d /tmp/backup.XXXXXXXX)
cd "$dir"
export PATH=/usr/lib/postgresql/18/bin:$PATH PGSERVICEFILE="$dir/services" PGHOST="$dir" PGMMS=/opt/pgmms
export PGUSER=postgres PGCONNECT_TIMEOUT=3 CASE_DATABASE=pgmms_backup_ci PGMMS_MONITOR=/opt/pgmms-monitor
storage(){ bash "$tests/backup-store.sh" "$1"; }
cleanup(){
    rc=$?
    trap - EXIT
    set +e
    for n in a b c stale restored; do
        if [[ -s "$n/postmaster.pid" ]];then pg_ctl -D "$n" -m fast -w stop >/dev/null || rc=1;fi
        if ((rc)) && [[ -f $n.log ]];then grep -E 'ERROR|FATAL|PANIC' "$n.log"|head -4;fi
    done
    exit "$rc"
}
trap cleanup EXIT
port=15441
for n in a b c;do
    initdb -D "$n" --no-locale -E UTF8 --auth-local=trust --auth-host=reject --data-checksums >/dev/null
    printf "listen_addresses=''\nunix_socket_directories='%s'\nport=%s\n" "$dir" "$port" >>"$n/postgresql.conf"
    printf '[%s]\nhost=%s\nport=%s\ndbname=%s\n' "$n" "$dir" "$port" "$CASE_DATABASE" >>services
    pg_ctl -D "$n" -l "$dir/$n.log" -t 150 -w start >/dev/null
    createdb -p "$port" "$CASE_DATABASE"
    export PGPORT=$port
    port=$((port+1))
done
seed
storage older
advance
storage newer
offline
storage stale
fork
storage restored
verify
storage finish
