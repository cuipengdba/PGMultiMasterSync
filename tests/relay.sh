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
    if [[ -n ${worker:-} ]]; then
        kill -TERM "$worker" 2>/dev/null
        wait "$worker" 2>/dev/null
    fi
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
# Stop both C instances. Only the long-running worker may deliver the
# backlog. Keep the original directories, identity and group membership.
identity=$(sql c 'SELECT node_id,group_id FROM pgmms.node,pgmms.mesh')
echo "T01 before=$identity"
pg_ctl -D c -m fast -w stop >/dev/null
pg_ctl -D tc -m fast -w stop >/dev/null
for n in a b; do
    first=20001
    if [[ $n == b ]]; then first=25001; fi
    sql "$n" "BEGIN;
        INSERT INTO items SELECT i,'$n' FROM generate_series($first,$first+4999) AS i;
        UPDATE items SET note='updated-$n' WHERE id=$first;
        DELETE FROM items WHERE id=$first+1;
        COMMIT;"
done
"$bin" run --peers @a,@b,@c --via @ta,@tb,@tc --interval 1s >worker.log &
worker=$!
for _ in {1..100}; do
    grep -q '"retry"' worker.log && break
    kill -0 "$worker"
    sleep 1
done
grep -q '"retry"' worker.log
for n in a b; do [[ $(sql "$n" 'SELECT count(*) FROM items WHERE id>20000') == 9998 ]]; done
start tc
start c
for _ in {1..180}; do
    if [[ $(sql c 'SELECT count(*) FROM items WHERE id>20000') == 9998 ]] &&
        grep -q '"left":"@b","right":"@c","state":"ok"' worker.log; then break; fi
    kill -0 "$worker"
    sleep 1
done
kill -TERM "$worker"
wait "$worker"
worker=''
[[ $(grep -o '"path":"pgactive"' worker.log | wc -l) == 4 ]]
if grep -q '"path":"direct' worker.log; then exit 1; fi
[[ $(sql c 'SELECT node_id,group_id FROM pgmms.node,pgmms.mesh') == "$identity" ]]
digest=''
for n in a b c; do
    state=$(sql "$n" "SELECT count(*),count(*) FILTER (WHERE id IN (20002,25002)),
        count(*) FILTER (WHERE (id,note) IN ((20001,'updated-a'),(25001,'updated-b'))),
        (SELECT count(*) FROM pgmms.packets),(SELECT count(*) FROM pgmms.packets WHERE state<>'applied'),
        md5(string_agg(to_jsonb(i)::text,chr(10) ORDER BY id)) FROM items i")
    [[ $state == '10001|0|2|5|0|'* && ( -z $digest || $digest == "$state" ) ]]
    digest=$state
    expected=5003
    if [[ $n == c ]]; then expected=1; fi
    [[ $(sql "$n" 'SELECT count(*) FROM pgmms.outbox') == "$expected" ]]
    echo "T01 guest=$n state=$state outbox=$expected"
done
echo 'PASS: pgactive worker caught up 10,000 inserts, updates and deletes after C restarted'
pg_ctl -D tc -m fast -w stop >/dev/null
sql a "INSERT INTO items VALUES(42,'during outage')"
sql c "INSERT INTO items VALUES(43,'local-only')"
start tc
pump
for n in a b c; do [[ $(sql "$n" 'SELECT count(*) FROM items') == 10003 ]]; done
echo 'PASS: relay restart and changes made on both sides'
# Delay the publish acknowledgement after commit, then delay a read. The
# first must retry. Only the latter has a verified source receipt.
mkdir delay
export ORIGINAL_PSQL
ORIGINAL_PSQL=$(command -v psql)
cat >delay/psql <<'WRAP'
#!/usr/bin/env bash
set -euo pipefail
cat >delayed.sql
if [[ $DELAY == publish* ]] && grep -q 'INSERT INTO pgmms_relay.packets' delayed.sql; then
    sha256sum delayed.sql >>"$DELAY.attempts"
    if [[ $DELAY == publish_once && $(wc -l <"$DELAY.attempts") == 2 ]]; then
        exec "$ORIGINAL_PSQL" "$@" <delayed.sql
    fi
    "$ORIGINAL_PSQL" "$@" <delayed.sql >/dev/null
    exec sleep 24
fi
if [[ $DELAY == pull ]] && grep -q 'FROM pgmms_relay.packets,req' delayed.sql; then
    grep -q 'BEGIN READ ONLY' delayed.sql
    if grep -q 'CREATE TEMP' delayed.sql; then exit 1; fi
    exec sleep 24
fi
exec "$ORIGINAL_PSQL" "$@" <delayed.sql
WRAP
chmod 700 delay/psql
sql a "UPDATE items SET note='delayed' WHERE id=42"
pair(){ PATH="$root/delay:$PATH" DELAY="$1" "$bin" run --once --peers @a,@b --via @ta,@tb; }
if pair publish >retry.json; then exit 1; fi
grep -q '"reason":"relay-publish-timeout"' retry.json
[[ $(wc -l <publish.attempts) == 2 && $(sort -u publish.attempts | wc -l) == 1 ]]
[[ $(sql b "SELECT note='during outage' FROM items WHERE id=42") == t ]]
pair pull >fallback.json
grep -q '"path":"direct-read-timeout"' fallback.json
[[ $(sql b "SELECT note='delayed' FROM items WHERE id=42") == t ]]
report=$(pump)
[[ $(grep -o '"path":"pgactive"' <<<"$report" | wc -l) == 1 ]]
[[ $(sql c "SELECT note='delayed' FROM items WHERE id=42") == t ]]
echo 'PASS: ambiguous publish retried, read-only polling, confirmed read timeout fallback and no duplicate'
before=$(sql b 'SELECT count(*) FROM pgmms.packets')
before_relay=$(sql ta 'SELECT count(*) FROM pgmms_relay.packets')
sql a "UPDATE items SET note='reconfirmed' WHERE id=42"
pair publish_once >reconfirmed.json
cat reconfirmed.json
grep -q '"path":"pgactive"' reconfirmed.json
grep -q '"publish_retries":1' reconfirmed.json
[[ $(wc -l <publish_once.attempts) == 2 && $(sort -u publish_once.attempts | wc -l) == 1 ]]
[[ $(sql b "SELECT note='reconfirmed' FROM items WHERE id=42") == t ]]
[[ $(sql b 'SELECT count(*) FROM pgmms.packets') == "$((before+1))" ]]
[[ $(sql ta 'SELECT count(*) FROM pgmms_relay.packets') == "$((before_relay+1))" ]]
report=$(pump)
[[ $(grep -o '"path":"pgactive"' <<<"$report" | wc -l) == 1 ]]
[[ $(sql c "SELECT note='reconfirmed' FROM items WHERE id=42") == t ]]
echo 'PASS: lost first publish receipt retried with identical input and one relay row'
# A SHARE lock on the receiving relay blocks apply, but not ordinary
# reads. Release it only after confirming the writer is actually queued.
lag_test(){
    local tag=$1 want=$2 waiting='' holder polls
    local prev
    prev=$(sql b 'SELECT count(*) FROM pgmms.packets')
    mkfifo "$tag.in"
    psql -XqAtw -v ON_ERROR_STOP=1 -d service=tb <"$tag.in" >"$tag.ready" &
    holder=$!
    exec 8>"$tag.in"
    printf '%s\n' 'BEGIN; LOCK pgmms_relay.packets IN SHARE MODE;' '\echo locked' >&8
    for _ in {1..100}; do
        if grep -q locked "$tag.ready"; then break; fi
        kill -0 "$holder"
        sleep .05
    done
    grep -q locked "$tag.ready"
    sql a "UPDATE items SET note='$tag' WHERE id=42"
    "$bin" run --once --peers @a,@b --via @ta,@tb >"$tag.json" 8>&- &
    worker=$!
    for _ in {1..100}; do
        waiting=$(sql tb "SELECT EXISTS(SELECT FROM pg_locks WHERE relation='pgmms_relay.packets'::regclass AND NOT granted)")
        [[ $waiting == t ]] && break
        kill -0 "$worker"
        sleep .05
    done
    [[ $waiting == t ]]
    if [[ $want == pgactive ]]; then
        sleep 3
        kill -0 "$worker"
        [[ $(sql b 'SELECT count(*) FROM pgmms.packets') == "$prev" ]]
    else
        wait "$worker"
        worker=''
        [[ $(sql b "SELECT note='$tag' FROM items WHERE id=42") == t ]]
    fi
    printf '%s\n' 'COMMIT;' >&8
    exec 8>&-
    wait "$holder"
    if [[ -n $worker ]]; then wait "$worker"; worker=''; fi
    cat "$tag.json"
    grep -q "\"path\":\"$want\"" "$tag.json"
    polls=$(grep -o '"relay_polls":[0-9]*' "$tag.json" | cut -d: -f2)
    (( polls>1 && polls<=14 ))
    [[ $(sql b "SELECT note='$tag' FROM items WHERE id=42") == t ]]
    [[ $(sql b 'SELECT count(*) FROM pgmms.packets') == "$((prev+1))" ]]
    report=$(pump)
    [[ $(grep -o '"path":"pgactive"' <<<"$report" | wc -l) == 1 ]]
    [[ $(sql b 'SELECT count(*) FROM pgmms.packets') == "$((prev+1))" ]]
    [[ $(sql c "SELECT note='$tag' FROM items WHERE id=42") == t ]]
}
lag_test shortlag pgactive
lag_test longlag direct-lag
echo 'PASS: short apply lag stayed on pgactive, sustained lag used direct delivery exactly once'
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
sql c "INSERT INTO items VALUES(53,'isolated'); UPDATE items SET note='c-offline' WHERE id=17303; DELETE FROM items WHERE id=43"
start tc
report=$(pump)
echo "$report"
grep -q '"path":"direct-slot-lost"' <<<"$report"
for n in a b c; do
    [[ $(sql "$n" "SELECT count(*)=10004 AND count(*) FILTER(WHERE id IN (52,53))=2 AND bool_and(id<>43) FROM items") == t ]]
    [[ $(sql "$n" "SELECT note='c-offline' FROM items WHERE id=17303") == t ]]
    [[ $(sql "$n" "SELECT note='a' FROM items WHERE id=42") == t ]]
    [[ $(sql "$n" "SELECT count(*) FROM pgmms.packets WHERE state<>'applied'") == 0 ]]
done
echo 'PASS: confirmed WAL removal, direct fallback, isolated insert and delete survived'
