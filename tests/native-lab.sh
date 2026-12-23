#!/usr/bin/env bash
# Sourced only by native.sh. All four databases belong to two new clusters.
# No supplied PGDATA, service definitions or server connection strings.
native_address(){
    local addr=$1 part
    [[ $addr =~ ^(10\.|172\.(1[6-9]|2[0-9]|3[01])\.|192\.168\.|127\.) &&
       $addr =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] || return 1
    for part in ${addr//./ }; do
        [[ $part == 0 || $part != 0* ]] && ((10#$part <= 255)) || return 1
    done
    if [[ $addr == 127.* ]]; then
        [[ -f /.dockerenv && $(ls /sys/class/net) == lo ]]
    fi
}

native_settings(){
    [[ $EUID != 0 && -O . && $(stat -c %a .) == 700 && -z $(ls -A .) ]]
    [[ ${CASE_DATABASE:-} =~ ^pgmms_native_[a-z0-9]{1,16}$ ]]
    [[ ${CASE_KEY:-} == /* && -f $CASE_KEY && ! -L $CASE_KEY && -O $CASE_KEY && $(stat -c %a "$CASE_KEY") == 600 ]]
    [[ $(stat -c %s "$CASE_KEY") == 65 ]]
    grep -Eq '^[0-9a-f]{64}$' "$CASE_KEY"
    native_address "${CASE_A:-}"
    native_address "${CASE_B:-}"
    native_address "${CASE_C:-}"
    [[ $CASE_A != "$CASE_B" && $CASE_A != "$CASE_C" && $CASE_B != "$CASE_C" ]]
    export PGUSER=pgmms_native PGPORT=17512 PGSSLMODE=disable PGREQUIREAUTH=scram-sha-256
    export PGSERVICEFILE=$PWD/services PGPASSFILE=$PWD/pgpass
    declare -gA host=([a]="$CASE_A" [b]="$CASE_B")
    local ip
    for ip in "$CASE_A" "$CASE_B"; do
        awk -v ip="$ip" -v port="$PGPORT" -v role="$PGUSER" \
            '{ print ip ":" port ":*:" role ":" $0 }' "$CASE_KEY" >>"$PGPASSFILE"
    done
}

native_serve(){
    local node=$1 ip dir=$PWD/db
    [[ $node == a || $node == b ]]
    [[ $(postgres --version) == 'postgres (PostgreSQL) 18.'* ]]
    export PGHOST=${host[$node]}
    initdb -D "$dir" -U "$PGUSER" --pwfile="$CASE_KEY" --no-locale -E UTF8 \
        --auth-local=reject --auth-host=scram-sha-256 >/dev/null
    cat >>"$dir/postgresql.conf" <<EOF
cluster_name='${CASE_DATABASE}_$node'
port=$PGPORT
listen_addresses='$PGHOST'
unix_socket_directories=''
# Like the VM business fixtures, support stripped-down PostgreSQL runtimes
# where the optional LLVM dependency of llvmjit.so is not installed.
jit=off
EOF
    native_config >>"$dir/postgresql.conf"
    for ip in "$CASE_A" "$CASE_B" "$CASE_C"; do
        printf 'host all %s %s/32 scram-sha-256\n' "$PGUSER" "$ip"
    done >"$dir/pg_hba.conf"
    # Only this process owns and stops the cluster it just initialized.
    trap 'if [[ -f db/postmaster.pid ]]; then pg_ctl -D db -m fast -t 150 -w stop; fi' EXIT
    pg_ctl -D "$dir" -l "$PWD/server.log" -t 150 -w start
    createdb -w "$CASE_DATABASE"
    if [[ $node == a ]]; then createdb -w "${CASE_DATABASE}_probe"
    else createdb -w "${CASE_DATABASE}_next"; fi
    pg_controldata "$dir" | awk '/Database system identifier/{print $NF}' >identity
    grep -Eq '^[0-9]+$' identity
    touch ready
    while [[ ! -e stop ]]; do
        pg_ctl -D "$dir" status >/dev/null
        sleep 1
    done
}

dsn(){ echo "host=${host[$1]} port=$PGPORT user=$PGUSER dbname=$CASE_DATABASE"; }

native_sender(){
    local peer=$CASE_A
    [[ $1 != a ]] || peer=$CASE_B
    # Linux loopback uses the same source address for both simulated hosts.
    if [[ $peer == 127.* ]]; then peer=127.0.0.1; fi
    [[ $(sql "$1" "SELECT count(*)=1 FROM pg_replication_slots s
        JOIN pg_stat_replication r ON r.pid=s.active_pid
        WHERE s.plugin='pgactive' AND s.database=current_database() AND s.wal_status<>'lost'
          AND r.client_addr='$peer'::inet AND r.state='streaming'") == t ]]
}

native_connect(){
    local n node database id
    [[ ${CASE_ID_A:-} =~ ^[0-9]+$ && ${CASE_ID_B:-} =~ ^[0-9]+$ && $CASE_ID_A != "$CASE_ID_B" ]]
    local -A ids=([a]="$CASE_ID_A" [b]="$CASE_ID_B")
    [[ ${PGMMS:-} == /* && -f $PGMMS && -x $PGMMS ]]
    bin=$PGMMS
    for n in a b probe new_b; do
        case "$n" in
            a|b) node=$n; database=$CASE_DATABASE ;;
            probe) node=a; database=${CASE_DATABASE}_probe ;;
            new_b) node=b; database=${CASE_DATABASE}_next ;;
        esac
        printf '[%s]\nhost=%s\nport=%s\nuser=%s\ndbname=%s\n' \
            "$n" "${host[$node]}" "$PGPORT" "$PGUSER" "$database" >>"$PGSERVICEFILE"
        id=$(sql "$n" "SELECT system_identifier FROM pg_control_system()
            WHERE current_setting('server_version_num')::int BETWEEN 180007 AND 189999
              AND current_setting('jit')='off'
              AND current_setting('cluster_name')='${CASE_DATABASE}_$node'
              AND current_database()='$database' AND current_user='pgmms_native'
              AND inet_server_addr()='${host[$node]}'::inet AND inet_client_addr()='$CASE_C'::inet
              AND NOT pg_is_in_recovery() AND to_regnamespace('pgmms') IS NULL
              AND NOT EXISTS(SELECT FROM pg_extension WHERE extname='pgactive')
              AND NOT EXISTS(SELECT FROM pg_replication_slots)
              AND NOT EXISTS(SELECT FROM pg_replication_origin)
              AND NOT EXISTS(SELECT FROM pg_class WHERE relnamespace='public'::regnamespace)")
        [[ $id == "${ids[$node]}" ]] || { echo "T12 refused service $n" >&2; return 1; }
    done
    echo "PASS T12: TCP preflight verified four empty databases, SCRAM and distinct systems a=${ids[a]} b=${ids[b]}"
}
