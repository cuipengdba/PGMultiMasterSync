#!/usr/bin/env bash
# T12. Offline Unix sockets by default, or two new dedicated TCP instances
# and a third machine running the checks. Never use an existing database.
set -Eeuo pipefail
trap 'echo "native preflight failed line=$LINENO caller=${BASH_LINENO[0]:-main}" >&2' ERR
umask 077
unset PGHOSTADDR PGHOST PGDATA PGSERVICE PGPORT PGOPTIONS PGDATABASE PGPASSWORD PGMMS_ARCHIVE
export LC_ALL=C TZ=UTC PGCONNECT_TIMEOUT=5
test_dir=$(cd "$(dirname "$0")" && pwd -P)
sql(){ psql -XqAtw -v ON_ERROR_STOP=1 -d "service=$1" -c "$2"; }
native_config(){
    cat <<'EOF'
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
}
if [[ $# != 0 ]]; then
    source "$test_dir/native-lab.sh"
    tcp=true
    case "$1:$#" in
        --serve:2) native_settings; native_serve "$2"; exit 0 ;;
        --lab:1) native_settings; native_connect ;;
        *) exit 64 ;;
    esac
else
    [[ -f /.dockerenv && $(id -un) == postgres && $(ls /sys/class/net) == lo ]] || exit 64
    export PATH=/usr/lib/postgresql/18/bin:$PATH
    tcp=false
    root=$(mktemp -d /tmp/native.XXXXXXXX)
    cd "$root"
    export PGUSER=postgres PGSERVICEFILE=$root/services
    bin=/opt/pgmms
    declare -A port=([a]=17501 [b]=17502)
    cleanup(){
        local rc=$? n
        trap - EXIT
        for n in b a;do
            if [[ -e $n/postmaster.pid ]];then pg_ctl -D "$n" -m fast -w stop >/dev/null || rc=1;fi
        done
        exit "$rc"
    }
    trap cleanup EXIT
    dsn(){ echo "host=$root port=${port[$1]} user=postgres dbname=postgres"; }
    for n in a b;do
        initdb --no-locale -E UTF8 --auth-local=peer --auth-host=reject -D "$n" >/dev/null
        printf '[%s]\nhost=%s\nport=%s\ndbname=postgres\n' "$n" "$root" "${port[$n]}" >>"$PGSERVICEFILE"
        cat >>"$n/postgresql.conf" <<EOF
listen_addresses=''
port=${port[$n]}
unix_socket_directories='$root'
unix_socket_permissions=0700
EOF
        native_config >>"$n/postgresql.conf"
        pg_ctl -D "$n" -l "$n.log" -w start >/dev/null
    done
    createdb -h "$root" -p "${port[a]}" probe
    printf '[probe]\nhost=%s\nport=%s\ndbname=probe\n' "$root" "${port[a]}" >>"$PGSERVICEFILE"
    createdb -h "$root" -p "${port[b]}" successor
    printf '[new_b]\nhost=%s\nport=%s\ndbname=successor\n' "$root" "${port[b]}" >>"$PGSERVICEFILE"
fi
# A successful registration must not make a later competing replay path
# invisible to monitoring. Installing pgactive in this one database must
# leave the other database on the same instance unaffected.
sql probe 'CREATE TABLE public.items(id integer PRIMARY KEY, qty integer)'
"$bin" init --db @probe --node P --table public.items >/dev/null
"$bin" status --db @probe >initial.json
sql probe "CREATE EXTENSION pgactive VERSION '2.1.10'"
rc=0
"$bin" status --db @probe >overlap.json || rc=$?
echo "status after extension added exit=$rc"
[[ $rc == 1 ]]
grep -Eq '"no_direct_pgactive" *: *true' initial.json
grep -Eq '"no_direct_pgactive" *: *false' overlap.json
grep -Eq '"ok" *: *false' overlap.json
[[ $(sql probe "SELECT count(*) FROM pgmms.outbox") == 0 ]]
echo 'PASS: status flagged a later pgactive installation without changing business history'

sql a "CREATE TABLE public.items(id integer PRIMARY KEY, qty integer)"
"$bin" doctor --db @a --table public.items >before.json
grep -Eq '"no_direct_pgactive" *: *true' before.json
for n in a b;do
    sql "$n" "CREATE EXTENSION pgactive VERSION '2.1.10'"
    if [[ $n == a ]];then
        sql a "SELECT pgactive.pgactive_create_group(node_name:='a',node_dsn:='$(dsn a)')"
    else
        sql b "SELECT pgactive.pgactive_join_group(node_name:='b',node_dsn:='$(dsn b)',join_using_dsn:='$(dsn a)')"
    fi
    sql "$n" 'SELECT pgactive.pgactive_wait_for_node_ready(90,10)'
done
converged(){
    local n k
    for n in a b;do
        for k in {1..150};do
            if [[ $(sql "$n" "SELECT string_agg(id::text||'='||qty::text,',' ORDER BY id) FROM public.items") == "$1" ]];then break;fi
            sleep .2
        done
        [[ $(sql "$n" "SELECT string_agg(id::text||'='||qty::text,',' ORDER BY id) FROM public.items") == "$1" ]]
        [[ $(sql "$n" "SELECT count(*)=1 FROM pg_replication_slots WHERE plugin='pgactive' AND active AND wal_status<>'lost'") == t ]]
        if $tcp; then native_sender "$n"; fi
    done
    if $tcp; then echo 'PASS T12: both active slots streaming to the expected TCP peers'; fi
}
sql a 'INSERT INTO public.items VALUES(1,10)'
sql b 'INSERT INTO public.items VALUES(2,20)'
converged '1=10,2=20'
echo 'PASS: native pgactive replayed business writes in both directions before T12'
for n in a b;do
    rc=0
    "$bin" doctor --db "@$n" --table public.items >check.json || rc=$?
    [[ $rc == 1 ]]
    for field in version_ok writable ordinary_table primary_key supported_columns schema_available;do
        grep -Eq "\"$field\" *: *true" check.json
    done
    for field in ok no_direct_pgactive;do
        grep -Eq "\"$field\" *: *false" check.json
    done
    rc=0
    "$bin" init --db "@$n" --node "${n^^}" --table public.items >init.out 2>init.err || rc=$?
    [[ $rc == 1 ]]
    [[ $(sql "$n" "SELECT to_regnamespace('pgmms') IS NULL AND NOT EXISTS(
        SELECT FROM pg_trigger WHERE tgrelid='public.items'::regclass AND NOT tgisinternal)") == t ]]
done
sql a 'UPDATE public.items SET qty=11 WHERE id=1'
sql b 'UPDATE public.items SET qty=21 WHERE id=2'
converged '1=11,2=21'
echo 'PASS: T12 rejected both second writers without changing the existing replication path'

# The two offline instances have no other writers. Retire B, then the
# last member A. Require the detach to reach each member before removal.
items(){ sql "$1" "SELECT string_agg(id::text||'='||qty::text,',' ORDER BY id) FROM public.items"; }
sql a "SELECT pgactive.pgactive_detach_nodes(ARRAY['b'])"
for n in b a; do
    if [[ $n == a ]]; then
        sql a "SELECT pgactive.pgactive_detach_nodes(ARRAY['a'])"
    fi
    for k in {1..150}; do
        state=$(sql "$n" "SELECT node_status FROM pgactive.pgactive_nodes WHERE node_name='$n'")
        if [[ $state == k ]]; then break; fi
        sleep .2
    done
    if [[ $state != k ]]; then
        echo "T12: $n did not confirm detach after $k polls, stopping before removal" >&2
        exit 1
    fi
    sql "$n" 'SELECT pgactive.pgactive_remove()'
    [[ $(sql "$n" "SELECT NOT EXISTS (SELECT FROM pg_replication_slots WHERE plugin='pgactive')
        AND NOT EXISTS (SELECT FROM pg_replication_origin)
        AND NOT EXISTS (SELECT FROM pgactive.pgactive_nodes)") == t ]]
    # Even with the group gone, leaving the extension installed blocks init.
    rc=0
    "$bin" doctor --db "@$n" --table public.items >detached.json || rc=$?
    [[ $rc == 1 ]]
    grep -Eq '"no_direct_pgactive" *: *false' detached.json
    rc=0
    "$bin" init --db "@$n" --node "${n^^}" --table public.items >init.out 2>init.err || rc=$?
    [[ $rc == 1 && $(sql "$n" "SELECT to_regnamespace('pgmms') IS NULL") == t ]]
    sql "$n" 'DROP EXTENSION pgactive'
    "$bin" doctor --db "@$n" --table public.items >cleared.json
    grep -Eq '"no_direct_pgactive" *: *true' cleared.json
    [[ $(items "$n") == '1=11,2=21' ]]
done
echo 'PASS T12: both detached nodes refused registration until the local extension was removed'

# Keep the old B database intact. Import the verified A snapshot into
# a new empty database on B, without attempting to merge populated copies.
"$bin" init --db @a --node A --table public.items >/dev/null
"$bin" invite --db @a | "$bin" join --db @new_b --node B --from @a >/dev/null
[[ $(items new_b) == '1=11,2=21' ]]
sql a 'UPDATE public.items SET qty=12 WHERE id=1'
sql new_b 'UPDATE public.items SET qty=22 WHERE id=2'
exchange(){
    local result
    result=$("$bin" sync --db "$1" --peer "$2")
    [[ $(grep -o '"transactions":1[,}]' <<<"$result" | wc -l) == 2 ]]
}
exchange @a @new_b
for n in a new_b; do
    [[ $(items "$n") == '1=12,2=22' ]]
done
echo 'PASS T12: new pair exchanged both updates after the native group was removed'

# A later, unjoined extension must block sync in either argument order.
# Keep one pending write on each side and verify recovery without re-init.
sql a 'INSERT INTO public.items VALUES(3,30)'
sql new_b 'INSERT INTO public.items VALUES(4,40)'
sql new_b "CREATE EXTENSION pgactive VERSION '2.1.10'"
"$bin" status --db @a >/dev/null
rc=0
"$bin" status --db @new_b >blocked.json || rc=$?
[[ $rc == 1 ]]
grep -Eq '"no_direct_pgactive" *: *false' blocked.json
if ! $tcp; then
    # Reading the transfer manifest directly would mask this specific
    # alert as a failed query. The two peers still have readable stats.
    rc=0
    /opt/pgmms-monitor --peers @a,@new_b >monitor.json || rc=$?
    [[ $rc == 1 && $(grep -o '"readable":true' monitor.json |wc -l) == 2 ]]
    [[ $(grep -o '"state":"native-replication"' monitor.json |wc -l) == 2 ]]
    if grep -Eq 'query-failed|missing_deliveries' monitor.json; then exit 1; fi
    echo 'PASS T12: pgactive alert preserved both readable peers and blocked both directions'
fi
for left in a new_b; do
    if [[ $left == a ]]; then right=new_b; else right=a; fi
    rc=0
    "$bin" sync --db "@$left" --peer "@$right" >blocked.out 2>blocked.err || rc=$?
    [[ $rc == 1 ]]
    grep -q 'on @new_b failed' blocked.err
    [[ $(items a) == '1=12,2=22,3=30' && $(items new_b) == '1=12,2=22,4=40' ]]
done
sql new_b 'DROP EXTENSION pgactive'
exchange @new_b @a
if ! $tcp; then /opt/pgmms-monitor --peers @a,@new_b >/dev/null; fi
idle=$("$bin" sync --db @a --peer @new_b)
[[ $(grep -o '"transactions":0' <<<"$idle" | wc -l) == 2 ]]
same=''
for n in a new_b; do
    "$bin" status --db "@$n" >/dev/null
    [[ $(items "$n") == '1=12,2=22,3=30,4=40' ]]
    stamp=$(sql "$n" "SELECT pgmms.digest(jsonb_agg(to_jsonb(v) ORDER BY entity_id,row_key)),
        (SELECT pgmms.digest(jsonb_agg(to_jsonb(p) ORDER BY origin,batch)) FROM pgmms.packets p),
        (SELECT pgmms.digest(jsonb_agg(to_jsonb(r) ORDER BY origin,batch)) FROM pgmms.receipts r)
        FROM pgmms.versions v HAVING count(*)=4 AND (SELECT count(*) FROM pgmms.packets)=4
        AND (SELECT count(*) FROM pgmms.receipts)=4 AND pgmms.ledger_ok() AND pgmms.receipts_match()")
    [[ -n $stamp && ( -z $same || $stamp == "$same" ) ]]
    same=$stamp
done
[[ $(items b) == '1=11,2=21' ]]
echo "PASS T12: sync refused both orders, retained writes resumed exactly once, 4 versions, packets and receipts agree $same"
