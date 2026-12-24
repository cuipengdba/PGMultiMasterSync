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
action=${1:-}
[[ $# == 2 && $action =~ ^(once|stop|run|bind|verify-retirement)$ || $# == 3 && $action == retire ]] ||
    fail 'usage: managed.sh once|run|stop|bind|verify-retirement /absolute/private/directory OR managed.sh retire /absolute/private/directory @service'
[[ $EUID != 0 && $user =~ ^[a-z_][a-z0-9_-]*$ ]] || fail 'use a dedicated unprivileged Linux account'
[[ $base =~ ^/[A-Za-z0-9_./-]+$ && ${#base} -le 68 && $(realpath -m "$base") == "$base" ]] || fail 'unsafe path'
[[ $(postgres --version) =~ PostgreSQL\)\ 18\. ]] || fail 'require PG18 tools on PATH'
if [[ ! -e $base && $action =~ ^(once|run)$ ]]; then mkdir -m 700 "$base"; fi
owned(){ [[ -d $1 && -O $1 && $(realpath "$1") == "$1" && $(stat -c %a "$1") == 700 ]]; }
owned "$base" || fail 'require a private directory owned by this account'
# The completed retirement record is immutable. Its read-only check
# can run while the polling controller holds the exclusive lock.
if [[ $action != verify-retirement ]]; then
    exec 9<"$base"
    flock -n 9 || fail 'controller already running'
fi
# An atomic state file is the only pointer to the allowed generation.
save(){
    printf '%s\n' "$2" >"$1.new"
    sync "$1.new"
    mv -T "$1.new" "$1"
    sync "$(dirname "$1")"
}
if [[ ! -f $base/state ]]; then
    [[ $action =~ ^(once|run)$ && -z $(ls -A "$base") ]] || fail 'refuse to adopt existing files'
    save "$base/state" 'pgmms-v1 building 1'
fi
read_state(){
    read -r marker phase gen extra <"$base/state"
    [[ $marker == pgmms-v1 && $phase =~ ^(building|active|retired)$ && $gen =~ ^[1-9][0-9]{0,7}$ && -z $extra ]] || fail 'bad controller state'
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
stop_node(){
    local d=$1
    if [[ -f $d/postmaster.pid ]]; then
        local_pg pg_ctl -D "$d" -m fast -w -t 240 stop >/dev/null || return 1
    fi
    [[ ! -e $d/postmaster.pid ]]
}
retire_group(){
    local g=$1 n d
    for n in "${nodes[@]}"; do
        d=$g/$n
        verify_dir "$d"
        stop_node "$d" || fail 'old transport still running'
        # Even a later manual startup cannot accept the old socket peers.
        save "$d/pg_hba.conf" $'local all all reject\nlocal replication all reject'
        save "$d.retired" retired
    done
}
stop_all(){
    read_state
    local g n d pid failed=0
    local -a groups=("$group") targets=() children=()
    if [[ $phase == building && $gen -gt 1 ]]; then groups+=("$base/g$((gen-1))"); fi
    # Check every existing identity before sending any shutdown request.
    for g in "${groups[@]}"; do
        for n in "${nodes[@]}"; do
            d=$g/$n
            if [[ ! -e $d && ! -L $d ]]; then continue; fi
            verify_dir "$d"
            targets+=("$d")
        done
    done
    # A blocked checkpoint must not prevent the other relays from stopping.
    # Keep the directory lock until every pg_ctl has returned, even on failure.
    for d in "${targets[@]}"; do
        stop_node "$d" &
        children+=("$!")
    done
    for pid in "${children[@]}"; do
        wait "$pid" || failed=1
    done
    (( failed == 0 )) || fail 'transport shutdown incomplete, check logs and retry stop'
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

source "$here/membership.sh"
source "$here/maintenance.sh"

# The first direct round introduces the third peer. Require full agreement
# on the three identities, retained batches and digests before any cutover.
checkpoint(){
    local s row id stamp expected='' ids=''
    for s in "${services[@]}"; do
        row=$(psql -XqAtw -v ON_ERROR_STOP=1 -d "service=${s#@}" -c "
          SELECT node_id, group_id, coordinator,
              (SELECT string_agg(member_id::text,',' ORDER BY member_id) FROM pgmms.members WHERE state='active'),
              pgmms.sync_digest(),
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

stage_node(){
    local n=$1 d=$group/$1 id stage method=${PGMMS_INITDB_SYNC_METHOD-fsync}
    [[ $phase == building && ! -e $d.pgid ]] || fail 'missing transport history'
    [[ $method == fsync || $method == syncfs ]] || fail 'invalid initdb sync method'
    # Never hand an incomplete PGDATA to start_node or retire_group. Leave
    # interrupted staging directories for inspection, never start them.
    stage=$(mktemp -d "$d.init.XXXXXXXX")
    local_pg initdb --data-checksums --sync-method="$method" --no-locale -E UTF8 --auth-local=peer --auth-host=reject -D "$stage" >/dev/null
    cat >>"$stage/postgresql.conf" <<EOF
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
    sync "$stage/postgresql.conf"
    id=$(local_pg pg_controldata "$stage" | awk '/^Database system identifier:/{print $NF}')
    [[ $id =~ ^[0-9]+$ ]] || fail 'invalid staged identity'
    save "$d.install" "$id"
    mv -Tn "$stage" "$d"
    [[ ! -e $stage ]] || fail 'transport target exists'
    sync "$group"
}

# Check the private installation record on both sides of the offline scan.
# A postmaster may have appeared while the scan was running.
candidate_id(){
    local d=$1 id
    private_file "$d.install" && owned "$d" &&
        [[ ! -L $d.pgid && ! -e $d/postmaster.pid && ! -L $d/postmaster.pid &&
           ! -e $d/postmaster.opts && ! -L $d/postmaster.opts &&
           -f $d/PG_VERSION && ! -L $d/PG_VERSION && $(cat "$d/PG_VERSION") == 18 ]] ||
        fail 'unexpected transport installation'
    id=$(local_pg pg_controldata "$d" | awk '/^Database system identifier:/{print $NF}') ||
        fail 'unreadable staged identity'
    [[ $id =~ ^[0-9]+$ && $id == "$(cat "$d.install")" ]] || fail 'staged identity mismatch'
    printf '%s\n' "$id"
}

start_node(){
    local n=$1 d=$group/$1 id summary rc
    [[ ! -e $d.retired && ! -L $d.retired ]] || fail 'retired generation'
    [[ ! -L $d && ! -L $d.pgid && ! -L $d.install ]] || fail 'unsafe transport path'
    if [[ ! -e $d ]]; then stage_node "$n"; fi
    # Only an installation that has never started can be replaced here.
    # A fixed quarantine path limits replacement to once per relay in this generation.
    while [[ $phase == building && -e $d.install ]]; do
        id=$(candidate_id "$d")
        rc=0
        summary=$(local_pg pg_checksums --check -D "$d" 2>/dev/null) || rc=$?
        [[ $(candidate_id "$d") == "$id" ]] || fail 'candidate changed during checksum scan'
        if ((rc == 0)); then
            grep -Eq '^Bad checksums: +0$' <<<"$summary" || fail 'candidate checksum scan inconclusive'
            if [[ ! -e $d.pgid ]]; then save "$d.pgid" "$id"; fi
            verify_dir "$d"
            unlink "$d.install"
            sync "$group"
            break
        fi
        # Failed reads and unavailable tools also exit nonzero. Require the
        # explicit PG18 bad-page count before moving anything.
        [[ $rc == 1 ]] && grep -Eq '^Bad checksums: +[1-9][0-9]*$' <<<"$summary" ||
            fail 'candidate checksum scan inconclusive'
        [[ ! -e $d.pgid && ! -e $d.damaged && ! -L $d.damaged ]] ||
            fail 'damaged candidate already pinned or quarantine occupied'
        mv -Tn "$d" "$d.damaged"
        [[ ! -e $d ]] && owned "$d.damaged" || fail 'could not isolate damaged candidate'
        sync "$group"
        echo "relay generation=$gen isolated damaged candidate=$n" >&2
        stage_node "$n"
    done
    verify_dir "$d"
    if ! local_pg pg_ctl -D "$d" status >/dev/null; then
        local_pg pg_ctl -D "$d" -l "$d.log" -w -t 240 start >/dev/null
        restarted=true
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
            WHEN EXISTS (SELECT FROM pgactive.pgactive_nodes
                WHERE node_name IN ('ta','tb','tc') AND node_status='k') THEN 'detached'
            WHEN (SELECT count(*)=3 AND bool_and(node_status='r' AND node_name IN ('ta','tb','tc')) FROM pgactive.pgactive_nodes) IS NOT TRUE
                OR pgactive.pgactive_get_local_node_name() IS DISTINCT FROM '$n'
                OR (SELECT extversion FROM pg_extension WHERE extname='pgactive') IS DISTINCT FROM '2.1.10'
                OR count(*)<>2 OR bool_or(invalidation_reason IS NOT NULL AND invalidation_reason<>'wal_removed') THEN 'unverified'
            WHEN bool_or(wal_status='lost' AND invalidation_reason='wal_removed') THEN 'lost'
            WHEN bool_and(active AND invalidation_reason IS NULL) THEN 'ready'
            ELSE 'waiting' END
            FROM pg_replication_slots WHERE database=current_database() AND plugin='pgactive'") || return 1
        case "$state" in
            detached) echo detached; return ;;
            lost) lost=true ;;
            ready) ;;
            waiting) waiting=true ;;
            *) echo unverified; return ;;
        esac
    done
    if $lost; then echo lost; elif $waiting; then echo waiting; else echo ready; fi
}

probe(){
    local token n i=0 ok started=$SECONDS
    token=$(query ta 'SELECT gen_random_uuid()')
    [[ $token =~ ^[0-9a-f-]{36}$ ]] || fail 'invalid probe id'
    for n in "${nodes[@]}"; do
        query "$n" "INSERT INTO pgmms_relay.packets
            SELECT '$token',gen_random_uuid(),1,encode(sha256(convert_to(body::text,'UTF8')),'hex'),body
            FROM (SELECT jsonb_build_object('probe','$n') AS body) p" >/dev/null
    done
    # The replication slots can be active before the workers have replayed
    # bootstrap WAL. Poll the original three tokens without republishing.
    while ((SECONDS-started < 90)); do
        i=$((i+1))
        ok=true
        for n in "${nodes[@]}"; do
            if [[ $(query "$n" "SELECT count(*)=3 AND string_agg(body->>'probe',',' ORDER BY body->>'probe')='ta,tb,tc'
                AND bool_and(encode(sha256(convert_to(body::text,'UTF8')),'hex')=digest)
                FROM pgmms_relay.packets WHERE group_id='$token'") != t ]]; then ok=false; break; fi
        done
        if $ok; then
            echo "relay probe checks=$i elapsed=$((SECONDS-started))s" >&2
            return 0
        fi
        if ((i<12)); then sleep .25; else sleep 1; fi
    done
    fail 'bidirectional probe failed'
}

build_group(){
    local n config='' report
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
    # start_node sets this flag only when this attempt started a postmaster.
    local n state restarted=false wait_until attempts
    read_state
    if [[ $action == verify-retirement ]]; then
        [[ $phase == retired ]] || fail 'no completed retirement'
        read_pins
        finish_retirement
        return
    fi
    if [[ $action == bind || $action == retire ]]; then
        [[ $phase == active && ! -e $base/retirement && ! -e $group/maintenance ]] || fail 'cannot bind this generation'
        for n in "${nodes[@]}"; do start_node "$n"; done
        [[ $(health) == ready ]] || fail 'membership change requires three healthy relays'
        checkpoint
    fi
    if [[ ! -e $base/control ]]; then enroll; fi
    read_pins
    if [[ $action == retire ]]; then retire_member "$3"; fi
    if [[ $phase == retired || -e $base/retirement ]]; then
        [[ $phase != building ]] || fail 'retirement during bootstrap'
        finish_retirement
        return
    fi
    if [[ $phase == active ]]; then
        if [[ $action == bind ]]; then pin_members; fi
        check_peers
        owned "$group" || fail 'invalid active generation'
        for n in "${nodes[@]}"; do start_node "$n"; done
        if [[ -e $group/maintenance ]]; then
            [[ $incomplete == false ]] || fail 'incomplete maintenance group'
            repair
        else
            state=$(health)
            # pg_ctl readiness precedes the pgactive workers. Give only a
            # just-started, intact group time to reconnect its six slots.
            # Never wait out WAL loss, a missing member or unknown state.
            if $restarted && ! $incomplete && [[ $state == waiting ]]; then
                wait_until=$((SECONDS+10))
                for ((attempts=0; attempts<40 && SECONDS<wait_until; attempts++)); do
                    sleep .25
                    state=$(health)
                    [[ $state == waiting ]] || break
                done
            fi
            # The maintenance path above verifies its own task and receipt.
            # Without that proof, even the surviving pair must stay paused.
            case "$state" in
                ready|waiting|lost) ;;
                detached) fail 'detached member without maintenance record, synchronization paused' ;;
                *) fail 'unverified relay membership or slot state' ;;
            esac
            if $incomplete; then
                if [[ $live == *,* ]]; then "$bin" run --once --peers "$live"; fi
                fail 'incomplete business group, no cutover'
            fi
            case "$state" in
                ready) routed; return ;;
                lost) echo "relay generation=$gen wal_removed" >&2 ;;
                waiting) direct; fail 'relay not ready, no rebuild authorized' ;;
                *) fail 'unverified relay state' ;;
            esac
            direct
            checkpoint
            [[ $(health) == lost ]] || fail 'loss no longer confirmed'
            plan_repair
            repair
        fi
    fi
    if ((gen>1)); then
        verify_previous
        retire_group "$base/g$((gen-1))"
    fi
    pin_members
    check_peers
    [[ $incomplete == false ]] || fail 'incomplete business group during bootstrap'
    direct
    checkpoint
    build_group
}

if [[ $action != run ]]; then once "$@"; exit; fi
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
