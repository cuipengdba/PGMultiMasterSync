#!/usr/bin/env bash
# Six temporary PG clusters in one offline container. Requires pgactive 2.1.10.
set -euo pipefail
umask 077
[[ -f /.dockerenv && $(id -un) == postgres && $(ls /sys/class/net) == lo ]] || exit 64
export PATH=/usr/lib/postgresql/18/bin:$PATH LC_ALL=C TZ=UTC
root=$(mktemp -d /tmp/relay.XXXXXXXX)
cd "$root"
export PGSERVICEFILE=$root/services PGUSER=postgres PGCONNECT_TIMEOUT=4
bin=${PGMMS:-/opt/pgmms}
declare -A port=([a]=17301 [b]=17302 [c]=17303 [ta]=17401 [tb]=17402 [tc]=17403)
cleanup(){
    rc=$?
    trap - EXIT
    set +e
    for n in tc tb ta c b a; do
        [[ ! -e "$n/postmaster.pid" ]] || pg_ctl -D "$n" -m immediate -w stop >/dev/null || rc=1
        if ((rc)) && [[ -e $n.log ]]; then grep -E 'ERROR|FATAL|PANIC' "$n.log"| cut -c1-160|tail -4; fi
    done
    exit "$rc"
}
trap cleanup EXIT
sql(){ psql -XqAt -v ON_ERROR_STOP=1 -d "service=$1" -c "$2"; }
dsn(){ echo "host=127.0.0.1 port=${port[$1]} user=postgres dbname=lab"; }
start(){ pg_ctl -D "$1" -l "$root/$1.log" -w start >/dev/null; }
pump(){ "$bin" run --once --peers @a,@b,@c --via @ta,@tb,@tc; }
for n in a b c ta tb tc; do
    initdb --no-locale -E UTF8 -A trust -D "$n" >/dev/null
    printf '[%s]\nhost=127.0.0.1\nport=%s\ndbname=lab\nuser=postgres\n' "$n" "${port[$n]}" >> "$PGSERVICEFILE"
    cat >>"$n/postgresql.conf" <<EOF
listen_addresses='127.0.0.1'
port=${port[$n]}
unix_socket_directories='$root'
shared_buffers='24MB'
max_connections=24
EOF
    if [[ $n == t* ]]; then
        cat >>"$n/postgresql.conf" <<'EOF'
wal_level=logical
track_commit_timestamp=on
max_replication_slots=12
max_active_replication_origins=15
max_wal_senders=12
max_worker_processes=24
shared_preload_libraries='pgactive'
output_plugin_libraries='pgactive,pgoutput'
EOF
    fi
    start "$n"
    createdb -h 127.0.0.1 -p "${port[$n]}" lab
    if [[ $n == t* ]]; then sql "$n" 'CREATE EXTENSION pgactive'; fi
done
psql -XqAt -v ON_ERROR_STOP=1 -d service=ta -f /code/deploy/pgactive/relay.sql
for n in ta tb tc; do
    if [[ $n == ta ]]; then
        sql ta "SELECT pgactive.pgactive_create_group(node_name:='ta',node_dsn:='$(dsn ta)')"
    else
        sql "$n" "SELECT pgactive.pgactive_join_group(node_name:='$n',node_dsn:='$(dsn "$n")',join_using_dsn:='$(dsn ta)')"
    fi
    sql "$n" 'SELECT pgactive.pgactive_wait_for_node_ready(90,10)'
done
for n in ta tb tc; do
    for _ in {1..100}; do
        slots=$(sql "$n" "SELECT count(*) FROM pg_replication_slots WHERE active AND plugin='pgactive'")
        [[ $slots == 2 ]] && break
        sleep .2
    done
    [[ $slots == 2 ]]
done
echo 'PASS: three independent pgactive relays with six active outbound slots'
sql a "CREATE TABLE items(id integer PRIMARY KEY,note text)"
"$bin" init --db @a --node A --table public.items
"$bin" invite --db @a | "$bin" join --db @b --node B --from @a
"$bin" invite --db @a | "$bin" join --db @c --node C --from @a
pump
for n in a b c; do sql "$n" "INSERT INTO items VALUES(${port[$n]},repeat('$n',10000))"; done
report=$(pump)
echo "$report"
[[ $(grep -o '"path":"pgactive"' <<<"$report" | wc -l) == 6 ]]
for n in a b c; do
    [[ $(sql "$n" "SELECT count(*)=3 AND min(length(note))=10000 FROM items") == t ]]
    [[ $(sql "$n" "SELECT count(*) FROM pgmms.outbox") == 1 ]]
    [[ $(sql "t$n" "SELECT count(*) FROM pgmms_relay.packets") == 3 ]]
done
echo 'PASS: six business directions delivered via pgactive, no recapture'
pg_ctl -D tc -m fast -w stop >/dev/null
sql a "INSERT INTO items VALUES(42,'during outage')"
sql c "INSERT INTO items VALUES(43,'local-only')"
start tc
pump
for n in a b c; do [[ $(sql "$n" 'SELECT count(*) FROM items') == 5 ]]; done
echo 'PASS: relay restart and changes made on both sides'
# Only this disposable transport cluster has a small slot retention budget.
# Leave C's business cluster writable, stop its transport, force WAL removal
# and require a real invalidated slot before exercising the direct path.
pg_ctl -D tc -m fast -w stop >/dev/null
sql ta "ALTER SYSTEM SET max_slot_wal_keep_size='16MB'"
sql ta 'SELECT pg_reload_conf()'
for _ in {1..40}; do
    [[ $(sql ta 'SHOW max_slot_wal_keep_size') == 16MB ]] && break
    sleep .25
done
for i in {1..9}; do
    sql ta "SELECT pg_logical_emit_message(false,'lab','advance$i'),pg_switch_wal()" >/dev/null
    sql ta 'CHECKPOINT'
    lost=$(sql ta "SELECT count(*) FROM pg_replication_slots WHERE plugin='pgactive' AND wal_status='lost' AND invalidation_reason='wal_removed'")
    ((lost>0)) && break
    sleep .3
done
((lost>0))
sql ta "SELECT slot_name,wal_status,invalidation_reason FROM pg_replication_slots WHERE plugin='pgactive'"
sql a "INSERT INTO items VALUES(52,'lost slot'); UPDATE items SET note='a' WHERE id=42"
sql c "INSERT INTO items VALUES(53,'isolated'); DELETE FROM items WHERE id=43"
start tc
report=$(pump)
echo "$report"
grep -q '"path":"direct-slot-lost"' <<<"$report"
for n in a b c; do
    [[ $(sql "$n" "SELECT count(*)=6 AND count(*) FILTER(WHERE id IN (52,53))=2 AND bool_and(id<>43) FROM items") == t ]]
    [[ $(sql "$n" "SELECT note='a' FROM items WHERE id=42") == t ]]
    [[ $(sql "$n" "SELECT count(*) FROM pgmms.packets WHERE state<>'applied'") == 0 ]]
done
echo 'PASS: confirmed WAL removal, direct fallback, isolated insert and delete survived'
