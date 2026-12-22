#!/usr/bin/env bash
# Linux preview: one controller, three private PG18 transport clusters.
# No business PGDATA or network listener is accepted by this program.
set -euo pipefail
umask 077
export LC_ALL=C PGCONNECT_TIMEOUT=5
here=$(cd "$(dirname "$0")" && pwd -P)
bin=${PGMMS:-pgmms}
peers=${PGMMS_PEERS:-@a,@b,@c}
user=$(id -un)
base=${2:-}
fail(){ echo "relay: $*" >&2; exit 1; }
[[ $# == 2 && $1 =~ ^(once|stop|run)$ ]] || fail 'usage: managed.sh once|run|stop /absolute/private/directory'
[[ $EUID != 0 && $user =~ ^[a-z_][a-z0-9_-]*$ ]] || fail 'use a dedicated unprivileged Linux account'
[[ $base =~ ^/[A-Za-z0-9_./-]+$ && ${#base} -le 68 && $(realpath -m "$base") == "$base" ]] || fail 'unsafe path'
[[ $(postgres --version) =~ PostgreSQL\)\ 18\. ]] || fail 'require PG18 tools on PATH'
if [[ ! -e $base && $1 != stop ]]; then mkdir -m 700 "$base"; fi
owned(){ [[ -d $1 && -O $1 && $(realpath "$1") == "$1" && $(stat -c %a "$1") == 700 ]]; }
owned "$base" || fail 'require a private directory owned by this account'
exec 9<"$base"
flock -n 9 || fail 'controller already running'
# An atomic state file is the only pointer to the allowed generation.
save(){
    printf '%s\n' "$2" >"$1.new"
    sync "$1.new"
    mv -T "$1.new" "$1"
    sync "$(dirname "$1")"
}
if [[ ! -f $base/state ]]; then
    [[ $1 != stop && -z $(ls -A "$base") ]] || fail 'refuse to adopt existing files'
    save "$base/state" 'pgmms-v1 building 1'
fi
read_state(){
    read -r marker phase gen extra <"$base/state"
    [[ $marker == pgmms-v1 && $phase =~ ^(building|active)$ && $gen =~ ^[1-9][0-9]{0,7}$ && -z $extra ]] || fail 'bad controller state'
    group=$base/g$gen
}
nodes=(ta tb tc)
declare -A port=([ta]=17401 [tb]=17402 [tc]=17403)
dsn(){ echo "host=$group port=${port[$1]} user=$user dbname=postgres"; }
# Do not leak the business connection environment or the lock into a daemon.
local_pg(){
    env -i "PATH=$PATH" "HOME=$HOME" ${LD_LIBRARY_PATH:+"LD_LIBRARY_PATH=$LD_LIBRARY_PATH"} \
        LC_ALL=C PGCONNECT_TIMEOUT=5 "$@" 9<&-
}
query(){ local_pg psql -XqAtw -v ON_ERROR_STOP=1 -d "$(dsn "$1")" -c "$2"; }
verify_dir(){
    local d=$1 id
    owned "$(dirname "$d")" && owned "$d" || fail 'unsafe transport directory'
    [[ $(cat "$d/PG_VERSION") == 18 && -f $d.pgid && ! -L $d.pgid ]] || fail 'unknown transport directory'
    id=$(local_pg pg_controldata "$d" | awk '/^Database system identifier:/{print $NF}')
    [[ $id =~ ^[0-9]+$ && $id == "$(cat "$d.pgid")" ]] || fail 'transport system identifier mismatch'
    if [[ -f $d/postmaster.pid ]]; then
        [[ $(sed -n 2p "$d/postmaster.pid") == "$d" ]] || fail 'unexpected postmaster directory'
    fi
}
stop_group(){
    local g=$1 mode=$2 n d
    if [[ ! -d $g && $mode == stop ]]; then return; fi
    for n in "${nodes[@]}"; do
        d=$g/$n
        if [[ ! -e $d && $mode == stop ]]; then continue; fi
        verify_dir "$d"
        if [[ -f $d/postmaster.pid ]]; then
            local_pg pg_ctl -D "$d" -m fast -w stop >/dev/null
        fi
        [[ ! -e $d/postmaster.pid ]] || fail 'old transport still running'
        if [[ $mode == retire ]]; then
            # Even a later manual startup cannot accept the old socket peers.
            save "$d/pg_hba.conf" $'local all all reject\nlocal replication all reject'
            save "$d.retired" retired
        fi
    done
}
stop_all(){
    read_state
    stop_group "$group" stop
    if [[ $phase == building && $gen -gt 1 ]]; then stop_group "$base/g$((gen-1))" stop; fi
}
if [[ $1 == stop ]]; then stop_all; exit 0; fi

[[ $peers =~ ^@[a-zA-Z_][a-zA-Z0-9_-]*,@[a-zA-Z_][a-zA-Z0-9_-]*,@[a-zA-Z_][a-zA-Z0-9_-]*$ ]] || fail 'require three service names'
[[ -f ${PGSERVICEFILE:-} && -r $PGSERVICEFILE && -z ${PGHOSTADDR:-} && -z ${PGSERVICE:-} ]] || fail 'set PGSERVICEFILE and clear service overrides'
if grep -Eiq '^[[:space:]]*\[pgmms_t[abc]\]' "$PGSERVICEFILE"; then fail 'reserved relay services'; fi
IFS=, read -r -a services <<<"$peers"
via=@pgmms_ta,@pgmms_tb,@pgmms_tc
direct(){ "$bin" run --once --peers "$peers"; }
routed(){
    local n actual
    for n in "${nodes[@]}"; do
        actual=$(PGSYSCONFDIR="$group" psql -XqAtw -v ON_ERROR_STOP=1 -d "service=pgmms_$n" -c "
            SELECT system_identifier FROM pg_control_system()
            WHERE current_setting('data_directory')='$group/$n' AND current_database()='postgres'
              AND inet_server_addr() IS NULL")
        [[ $actual == "$(cat "$group/$n.pgid")" ]] || fail 'unexpected relay service'
    done
    PGSYSCONFDIR="$group" "$bin" run --once --peers "$peers" --via "$via"
}

# Pin the ordered business service mapping before publishing. When a database
# is offline only reconcile the reachable, previously identified pair.
check_peers(){
    local s row i=0 cluster='' live='' id
    local -a ids=() expected=()
    if [[ -f $base/identity ]]; then
        read -ra expected <"$base/identity"
        [[ ${#expected[@]} == 5 && ${expected[0]} == "$peers" ]] || fail 'service mapping changed'
    elif [[ $phase != building || $gen != 1 ]]; then
        fail 'missing pinned identities'
    fi
    for s in "${services[@]}"; do
        i=$((i+1))
        if ! row=$(psql -XqAtw -v ON_ERROR_STOP=1 -d "service=${s#@}" -c "
                SELECT node_id,group_id FROM pgmms.node,pgmms.mesh
                WHERE EXISTS(SELECT FROM pgmms.members WHERE member_id=node_id AND state='active')" 2>/dev/null); then
            continue
        fi
        [[ $row =~ ^[0-9a-f-]{36}\|[0-9a-f-]{36}$ ]] || fail 'unknown business identity'
        id=${row%%|*}
        if [[ -z $cluster ]]; then cluster=${row#*|}; fi
        [[ $cluster == "${row#*|}" && " ${ids[*]} " != *" $id "* ]] || fail 'wrong group or repeated identity'
        if ((${#expected[@]})); then
            [[ ${expected[i]} == "$id" && ${expected[4]} == "$cluster" ]] || fail 'business identity changed'
        fi
        ids+=("$id")
        live="${live:+$live,}$s"
    done
    if ((${#ids[@]} != 3)); then
        if ((${#ids[@]} == 2 && ${#expected[@]} == 5)); then "$bin" run --once --peers "$live"; fi
        fail 'incomplete business group, no cutover'
    fi
    if ((!${#expected[@]})); then save "$base/identity" "$peers ${ids[*]} $cluster"; fi
}

# The first direct round introduces the third peer. Require full agreement
# on the three identities, retained batches and digests before any cutover.
checkpoint(){
    local s row id stamp expected='' ids=''
    for s in "${services[@]}"; do
        row=$(psql -XqAtw -v ON_ERROR_STOP=1 -d "service=${s#@}" -c "
          SELECT node_id, group_id, coordinator,
              (SELECT string_agg(member_id::text,',' ORDER BY member_id) FROM pgmms.members WHERE state='active'),
              pgmms.digest(pgmms.manifest()),
              (SELECT encode(sha256(convert_to(coalesce(string_agg(origin::text||'/'||batch||'/'||digest,',' ORDER BY origin,batch),''),'UTF8')),'hex') FROM pgmms.packets)
          FROM pgmms.node,pgmms.mesh
          WHERE (SELECT count(*) FROM pgmms.members WHERE state='active')=3
            AND pgmms.receipts_match()
            AND NOT EXISTS (SELECT FROM pgmms.packets WHERE state<>'applied' OR digest<>pgmms.digest(body)
              OR body->>'origin' IS DISTINCT FROM origin::text OR body->>'batch' IS DISTINCT FROM batch::text
              OR body->>'tx' IS DISTINCT FROM tx OR body->>'group' IS DISTINCT FROM group_id::text)")
        id=${row%%|*}
        stamp=${row#*|}
        [[ $id =~ ^[0-9a-f-]{36}$ && $ids != *"$id"* && ( -z $expected || $expected == "$stamp" ) ]] || fail 'business histories or members disagree'
        expected=$stamp
        ids="$ids $id"
    done
    local identity="$peers$ids ${expected%%|*}"
    [[ $(cat "$base/identity") == "$identity" ]] || fail 'business identity changed'
}

start_node(){
    local n=$1 d=$group/$1 id
    [[ ! -e $d.retired ]] || fail 'retired generation'
    if [[ ! -e $d ]]; then
        [[ $phase == building && ! -e $d.pgid ]] || fail 'missing transport history'
        local_pg initdb --no-locale -E UTF8 --auth-local=peer --auth-host=reject -D "$d" >/dev/null
        cat >>"$d/postgresql.conf" <<EOF
listen_addresses=''
port=${port[$n]}
unix_socket_directories='$group'
unix_socket_permissions=0700
shared_buffers='24MB'
max_connections=24
wal_level=logical
track_commit_timestamp=on
max_replication_slots=12
max_active_replication_origins=15
max_wal_senders=12
max_worker_processes=24
max_slot_wal_keep_size='256MB'
shared_preload_libraries='pgactive'
output_plugin_libraries='pgactive,pgoutput'
EOF
        sync "$d/postgresql.conf"
        id=$(local_pg pg_controldata "$d" | awk '/^Database system identifier:/{print $NF}')
        save "$d.pgid" "$id"
    fi
    verify_dir "$d"
    if ! local_pg pg_ctl -D "$d" status >/dev/null; then
        local_pg pg_ctl -D "$d" -l "$d.log" -w start >/dev/null
    fi
    [[ $(query "$n" "SELECT system_identifier FROM pg_control_system() WHERE current_setting('data_directory')='$d' AND current_setting('listen_addresses')='' AND to_regnamespace('pgmms') IS NULL") == "$(cat "$d.pgid")" ]] || fail 'unexpected database'
}

configure(){
    local n=$1 self source
    self=$(dsn "$n")
    source=$(dsn ta)
    query "$n" "CREATE EXTENSION IF NOT EXISTS pgactive VERSION '2.1.10'" >/dev/null
    if [[ $n == ta && $(query ta "SELECT to_regnamespace('pgmms_relay') IS NULL") == t ]]; then
        local_pg psql -Xqw -d "$source" -f "$here/relay.sql"
    fi
    if [[ $(query "$n" 'SELECT count(*) FROM pgactive.pgactive_nodes') == 0 ]]; then
        if [[ $n == ta ]]; then
            query ta "SELECT pgactive.pgactive_create_group(node_name:='ta',node_dsn:='$self')" >/dev/null
        else
            query "$n" "SELECT pgactive.pgactive_join_group(node_name:='$n',node_dsn:='$self',join_using_dsn:='$source')" >/dev/null
        fi
    fi
    query "$n" 'SELECT pgactive.pgactive_wait_for_node_ready(90,10)' >/dev/null
}
# Never interpret an absent peer or an administrator removal as WAL loss.
health(){
    local n state lost=false waiting=false
    for n in "${nodes[@]}"; do
        state=$(query "$n" "SELECT CASE
            WHEN (SELECT count(*)=3 AND bool_and(node_status='r' AND node_name IN ('ta','tb','tc')) FROM pgactive.pgactive_nodes) IS NOT TRUE
                OR pgactive.pgactive_get_local_node_name() IS DISTINCT FROM '$n'
                OR (SELECT extversion FROM pg_extension WHERE extname='pgactive') IS DISTINCT FROM '2.1.10'
                OR count(*)<>2 OR bool_or(invalidation_reason IS NOT NULL AND invalidation_reason<>'wal_removed') THEN 'unverified'
            WHEN bool_or(wal_status='lost' AND invalidation_reason='wal_removed') THEN 'lost'
            WHEN bool_and(active AND invalidation_reason IS NULL) THEN 'ready'
            ELSE 'waiting' END
            FROM pg_replication_slots WHERE database=current_database() AND plugin='pgactive'") || return 1
        case "$state" in
            lost) lost=true ;;
            ready) ;;
            waiting) waiting=true ;;
            *) echo unverified; return ;;
        esac
    done
    if $lost; then echo lost; elif $waiting; then echo waiting; else echo ready; fi
}

probe(){
    local token n i ok
    token=$(query ta 'SELECT gen_random_uuid()')
    [[ $token =~ ^[0-9a-f-]{36}$ ]] || fail 'invalid probe id'
    for n in "${nodes[@]}"; do
        query "$n" "INSERT INTO pgmms_relay.packets
            SELECT '$token',gen_random_uuid(),1,encode(sha256(convert_to(body::text,'UTF8')),'hex'),body
            FROM (SELECT jsonb_build_object('probe','$n') AS body) p" >/dev/null
    done
    for i in {1..60}; do
        ok=true
        for n in "${nodes[@]}"; do
            if [[ $(query "$n" "SELECT count(*)=3 AND string_agg(body->>'probe',',' ORDER BY body->>'probe')='ta,tb,tc'
                AND bool_and(encode(sha256(convert_to(body::text,'UTF8')),'hex')=digest)
                FROM pgmms_relay.packets WHERE group_id='$token'") != t ]]; then ok=false; break; fi
        done
        if $ok; then return 0; fi
        sleep .25
    done
    fail 'bidirectional probe failed'
}

build_group(){
    local n config='' report
    if ((gen>1)); then stop_group "$base/g$((gen-1))" retire; fi
    if [[ ! -d $group ]]; then mkdir -m 700 "$group"; fi
    owned "$group" || fail 'unsafe generation directory'
    for n in "${nodes[@]}"; do
        start_node "$n"
        configure "$n"
        config+="[pgmms_$n]
host=$group
port=${port[$n]}
user=$user
dbname=postgres
"
    done
    save "$group/pg_service.conf" "$config"
    for _ in {1..100}; do
        [[ $(health) == ready ]] && break
        sleep .2
    done
    [[ $(health) == ready ]] || fail 'new generation not ready'
    probe
    # Drain writes committed during bootstrap via the candidate. An ordinary
    # fallback or a pending packet must never promote a broken generation.
    report=$(routed)
    printf '%s\n' "$report"
    [[ $report != *'"path":"direct'* ]] || fail 'transport fallback during cutover'
    checkpoint
    [[ $(health) == ready ]] || fail 'lost readiness during cutover'
    save "$base/state" "pgmms-v1 active $gen"
    echo "relay generation=$gen active probes=6" >&2
}

once(){
    local n state
    read_state
    check_peers
    if [[ $phase == active ]]; then
        owned "$group" || fail 'invalid active generation'
        for n in "${nodes[@]}"; do start_node "$n"; done
        state=$(health)
        case "$state" in
            ready) routed; return ;;
            lost) echo "relay generation=$gen wal_removed" >&2 ;;
            waiting) direct; fail 'relay not ready, no rebuild authorized' ;;
            *) fail 'unverified relay membership or slot state' ;;
        esac
    fi
    direct
    checkpoint
    if [[ $phase == active ]]; then
        [[ $(health) == lost ]] || fail 'loss no longer confirmed'
        save "$base/state" "pgmms-v1 building $((gen+1))"
        read_state
    fi
    build_group
}

if [[ $1 == once ]]; then once; exit; fi
# The parent owns the lock across retries. Run each attempt with errexit,
# including inside functions, and preserve the pending generation on failure.
trap 'stop_all; exit 0' TERM INT
while true; do
    set +e
    (set -e; once)
    rc=$?
    set -e
    if ((rc)); then echo "relay round failed exit=$rc, retrying" >&2; fi
    sleep 10
done
