#!/usr/bin/env bash
# Exercise sender timeouts and abrupt socket closure in two private PG18 transport clusters.
set -euo pipefail
mode=${1:-patched}
[[ $mode == patched || $mode == reference ]] || exit 64
umask 077
[[ -f /.dockerenv && $(id -un) == postgres && $(ls /sys/class/net) == lo ]] || exit 64
export PATH=/usr/lib/postgresql/18/bin:$PATH LC_ALL=C TZ=UTC
root=$(mktemp -d /tmp/timeout.XXXXXXXX)
cd "$root"
export PGHOST=$root PGDATABASE=postgres PGUSER=postgres PGCONNECT_TIMEOUT=5
declare -A port=([ta]=16461 [tb]=16462)
paused=''
cleanup(){
    rc=$?
    trap - EXIT
    set +e
    if [[ -n $paused ]]; then kill -CONT "$paused" 2>/dev/null; fi
    for n in tb ta; do
        if [[ -f $n/postmaster.pid ]]; then pg_ctl -D "$n" -m immediate -w stop >/dev/null || rc=1; fi
        if ((rc)) && [[ -e $n.log ]]; then grep -E 'ERROR:|PANIC:|replication timeout' "$n.log" | cut -c1-150 | tail -8; fi
    done
    exit "$rc"
}
trap cleanup EXIT
sql(){ psql -XAtqw -v ON_ERROR_STOP=1 -p "${port[$1]}" -c "$2"; }
dsn(){ echo "host=$root port=${port[$1]} user=postgres dbname=postgres"; }
for n in ta tb; do
    initdb --no-locale -E UTF8 --auth-local=peer --auth-host=reject -D "$n" >/dev/null
    cat >>"$n/postgresql.conf" <<EOF
listen_addresses=''
port=${port[$n]}
unix_socket_directories='$root'
shared_buffers='24MB'
max_connections=24
wal_level=logical
track_commit_timestamp=on
max_replication_slots=12
max_active_replication_origins=15
max_wal_senders=12
max_worker_processes=24
shared_preload_libraries='pgactive'
output_plugin_libraries='pgactive,pgoutput'
EOF
    pg_ctl -D "$n" -l "$root/$n.log" -w start >/dev/null
    sql "$n" "CREATE EXTENSION pgactive VERSION '2.1.10'"
    if [[ $n == ta ]]; then
        sql ta 'CREATE TABLE checks(id int PRIMARY KEY, origin text NOT NULL)'
        sql ta "SELECT pgactive.pgactive_create_group(node_name:='ta',node_dsn:='$(dsn ta)')"
    else
        sql tb "SELECT pgactive.pgactive_join_group(node_name:='tb',node_dsn:='$(dsn tb)',join_using_dsn:='$(dsn ta)')"
    fi
    sql "$n" 'SELECT pgactive.pgactive_wait_for_node_ready(90,10)'
done
wait_for(){
    local i
    for i in {1..180};do
        [[ $(sql "$1" "$2") == t ]] && return 0
        sleep .25
    done
    echo "timeout on $1: $2"
    return 1
}
active="SELECT count(*)=1 FROM pg_replication_slots WHERE plugin='pgactive' AND active AND invalidation_reason IS NULL"
wait_for ta "$active"
wait_for tb "$active"
sql ta "ALTER SYSTEM SET wal_sender_timeout='4s'"
sql ta 'SELECT pg_reload_conf()'
wait_for ta "SELECT current_setting('wal_sender_timeout')='4s'"
for attempt in {1..6}; do
    if ((attempt==4)); then
        sql ta "ALTER SYSTEM RESET wal_sender_timeout"
        sql ta 'SELECT pg_reload_conf()'
        wait_for ta "SELECT current_setting('wal_sender_timeout')<>'4s'"
    fi
    sql ta "INSERT INTO checks VALUES($attempt,'before')"
    wait_for tb "SELECT count(*)=$((attempt*3-2)) FROM checks"
    pid=$(sql tb "SELECT pid FROM pg_stat_activity WHERE backend_type='pgactive apply worker' AND datname='postgres'")
    sender=$(sql ta "SELECT active_pid FROM pg_replication_slots WHERE plugin='pgactive' AND active")
    [[ $pid =~ ^[0-9]+$ && $sender =~ ^[0-9]+$ ]]
    [[ $(awk '/^PPid:/{print $2}' "/proc/$pid/status") == "$(head -1 tb/postmaster.pid)" ]]
    [[ $(readlink "/proc/$pid/cwd") == "$root/tb" ]]
    if ((attempt<=3)); then
        kill -STOP "$pid"
        paused=$pid
        wait_for ta "SELECT count(*)=1 FROM pg_replication_slots WHERE plugin='pgactive' AND NOT active AND invalidation_reason IS NULL"
        grep -F "[$sender] LOG:  terminating walsender process due to replication timeout" ta.log
        sql ta "INSERT INTO checks VALUES($((attempt+10)),'during')"
        sql tb "INSERT INTO checks VALUES($((attempt+20)),'reverse')"
        kill -CONT "$pid"
        paused=''
    else
        # Let the previous flush acknowledgement reach the sender. An
        # abrupt close must not register the old libpq descriptor again.
        wait_for ta "SELECT flush_lsn IS NOT NULL FROM pg_stat_replication WHERE pid=$sender"
        sleep 2
        pg_ctl -D ta -m immediate -w stop >/dev/null
        wait_for tb "SELECT count(*)=0 FROM pg_stat_activity WHERE pid=$pid"
        sql tb "INSERT INTO checks VALUES($((attempt+20)),'during')"
        pg_ctl -D ta -l "$root/ta.log" -w start >/dev/null
        sql ta "INSERT INTO checks VALUES($((attempt+10)),'after')"
    fi
    wait_for ta "$active"
    wait_for tb "$active"
    for n in ta tb; do wait_for "$n" "SELECT count(*)=$((attempt*3)) FROM checks";done
    left=$(sql ta "SELECT md5(string_agg(id::text||origin,',' ORDER BY id)) FROM checks")
    right=$(sql tb "SELECT md5(string_agg(id::text||origin,',' ORDER BY id)) FROM checks")
    [[ $left == "$right" && $left =~ ^[0-9a-f]{32}$ ]]
    [[ $(sql tb "SELECT count(*)=1 AND min(pid)<>$pid FROM pg_stat_activity WHERE backend_type='pgactive apply worker' AND datname='postgres'") == t ]]
    grep -F "[$pid] ERROR:" tb.log | cut -c1-160 || :
    echo "reconnected=$attempt rows=$((attempt*3)) md5=$left"
done
epoll=$(grep -c 'epoll_ctl() failed' tb.log || :)
disconnects=$(grep -c 'pgactive transport connection closed' tb.log || :)
echo "mode=$mode epoll_errors=$epoll disconnects=$disconnects"
if [[ $mode == patched ]]; then
    ((epoll==0 && disconnects>=3))
fi
echo 'PASS: three timeouts and three abrupt shutdowns, automatic reconnect and matching data'
