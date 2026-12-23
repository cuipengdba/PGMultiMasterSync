#!/usr/bin/env bash
# T12. Real pgoutput traffic between two disposable, socket-only instances.
set -Eeuo pipefail
trap 'echo "subscription test failed at line $LINENO (caller ${BASH_LINENO[0]:-main})" >&2' ERR
umask 077
[[ $# == 0 && -f /.dockerenv && $(id -un) == postgres && $(ls /sys/class/net) == lo ]] || exit 64
unset PGDATA PGHOSTADDR PGOPTIONS PGSERVICE PGPORT
root=$(mktemp -d /tmp/subscription.XXXXXXXX)
cd "$root"
export PGHOST=$root PGUSER=postgres PGSERVICEFILE=$root/services PGCONNECT_TIMEOUT=5
bin=/opt/pgmms
cleanup(){
    local rc=$? n
    trap - EXIT
    for n in receiver publisher; do
        if [[ -s $n/postmaster.pid ]]; then pg_ctl -D "$n" -m fast -w stop >/dev/null || rc=1; fi
    done
    exit "$rc"
}
trap cleanup EXIT
sql(){ psql -XqAtw -v ON_ERROR_STOP=1 -d "service=$1" -c "$2"; }
reject(){
    local rc=0
    "$@" >rejected.out 2>rejected.err || rc=$?
    [[ $rc == 1 ]] || { echo "expected refusal from ${1##*/} (exit $rc)" >&2; return 1; }
    if grep -Eq 'private_feed|private_pub' rejected.out rejected.err; then return 1; fi
}
wait_for(){
    local i
    for i in {1..120}; do
        if [[ $(sql receiver "$1") == t ]]; then return 0; fi
        sleep 0.25
    done
    return 1
}
port=17601
for n in publisher receiver; do
    initdb -D "$n" --no-locale -E UTF8 --auth-local=peer --auth-host=reject >/dev/null
    pg_ctl -D "$n" -l "$n.log" -o "-k $root -p $port -c listen_addresses= -c shared_buffers=24MB -c wal_level=logical" -w start >/dev/null
    printf '[%s]\nhost=%s\nport=%s\ndbname=postgres\n' "$n" "$root" "$port" >>services
    sql "$n" 'CREATE TABLE items(id int PRIMARY KEY,qty int); CREATE TABLE metrics(id int PRIMARY KEY)'
    port=$((port+1))
done
sql receiver 'CREATE ROLE deploy; GRANT CREATE ON DATABASE postgres TO deploy;
              GRANT CREATE ON SCHEMA public TO deploy; ALTER TABLE items OWNER TO deploy'
printf '[a]\nhost=%s\nport=17602\ndbname=postgres\noptions=-crole=deploy\n' "$root" >>services
for n in b c; do
    createdb -p 17601 "$n"
    printf '[%s]\nhost=%s\nport=17601\ndbname=%s\n' "$n" "$root" "$n" >>services
done
[[ $(sql a "SELECT current_user='deploy' AND NOT has_column_privilege('pg_subscription','subconninfo','SELECT')") == t ]]
sql publisher 'CREATE PUBLICATION private_pub FOR TABLE items,metrics'
sql receiver "CREATE SUBSCRIPTION private_feed CONNECTION 'host=$root port=17601 dbname=postgres user=postgres'
              PUBLICATION private_pub WITH (copy_data=false)"
sql publisher 'INSERT INTO items VALUES(1,10); INSERT INTO metrics VALUES(1)'
wait_for 'SELECT EXISTS(SELECT FROM items WHERE id=1 AND qty=10) AND EXISTS(SELECT FROM metrics WHERE id=1)'
echo 'PASS T12: built-in subscription delivered both tables before registration'
"$bin" doctor --db @publisher --table public.items >/dev/null
reject "$bin" doctor --db @a --table public.items
grep -Eq '"inbound_subscription" *: *true' rejected.out
reject "$bin" init --db @a --node A --table public.items
[[ $(sql receiver "SELECT to_regnamespace('pgmms') IS NULL AND NOT EXISTS(
    SELECT FROM pg_trigger WHERE tgrelid='items'::regclass AND NOT tgisinternal)") == t ]]
sql publisher 'UPDATE items SET qty=11 WHERE id=1'
wait_for 'SELECT qty=11 FROM items WHERE id=1'
echo 'PASS T12: non-superuser refused an inbound table, no capture objects, publisher and apply remained available'

# Leave the unrelated metrics stream running during enrollment and sync.
refresh(){ sql receiver 'ALTER SUBSCRIPTION private_feed REFRESH PUBLICATION WITH (copy_data=false)'; }
sql publisher 'ALTER PUBLICATION private_pub DROP TABLE items'
refresh
"$bin" doctor --db @a --table public.items >allowed.json
grep -Eq '"inbound_subscription" *: *false' allowed.json
"$bin" init --db @a --node A --table public.items >/dev/null
"$bin" invite --db @a | "$bin" join --db @b --node B --from @a >/dev/null
"$bin" sync --db @a --peer @b >/dev/null
[[ $(sql b 'SELECT qty=11 FROM items WHERE id=1') == t ]]
"$bin" join --check --db @c --from @a >/dev/null
/opt/pgmms-monitor --peers @a,@b >/dev/null
echo 'PASS T12: unrelated subscriber table allowed registration and snapshot'

# The new mapping remains idle for items. No native changes need reconciling.
sql a 'INSERT INTO items VALUES(2,20)'
sql b 'INSERT INTO items VALUES(3,30)'
sql publisher 'ALTER PUBLICATION private_pub ADD TABLE items'
# Add the mapping after both inventories succeeded, just before export.
# The transfer itself must check again before sealing the local transaction.
export REAL_PSQL
REAL_PSQL=$(command -v psql)
mkdir race
cat >race/psql <<'WRAP'
#!/usr/bin/env bash
set -euo pipefail
request=$(cat)
if [[ $request == *"PERFORM pgmms.authorize('export'"* ]]; then
    "$REAL_PSQL" -XqAtw -v ON_ERROR_STOP=1 -d service=receiver \
        -c 'ALTER SUBSCRIPTION private_feed REFRESH PUBLICATION WITH (copy_data=false)' >/dev/null
    touch race/refreshed
fi
"$REAL_PSQL" "$@" <<<"$request"
WRAP
chmod 700 race/psql
PATH="$PWD/race:$PATH" reject "$bin" sync --db @a --peer @b
[[ -f race/refreshed ]]
grep -Fq 'export on @a failed' rejected.err
echo 'PASS T12: subscription refresh after inventory blocked export before sealing'
sql publisher 'INSERT INTO metrics VALUES(2)'
wait_for 'SELECT count(*)=2 FROM metrics'
reject "$bin" status --db @a
grep -Eq '"inbound_subscription" *: *true' rejected.out
reject /opt/pgmms-monitor --peers @a,@b
grep -q 'native-replication' rejected.out
reject "$bin" init --db @a --node A --table public.items
reject "$bin" invite --db @a
reject "$bin" join --check --db @c --from @a
grep -Eq '"source_ok" *: *false' rejected.out
reject "$bin" join --verify --db @b --from @a --node B
grep -Eq '"state" *: *"unsupported"' rejected.out
reject "$bin" sync --db @a --peer @b
reject "$bin" sync --db @b --peer @a
reject "$bin" run --once --peers @a,@b
sql receiver 'ALTER SUBSCRIPTION private_feed DISABLE'
reject "$bin" sync --db @a --peer @b
reject "$bin" status --db @a
grep -Eq '"inbound_subscription" *: *true' rejected.out
for n in a b; do
    [[ $(sql "$n" 'SELECT count(*)=2 AND NOT EXISTS(SELECT FROM pgmms.packets)
        AND NOT EXISTS(SELECT FROM pgmms.receipts) AND (SELECT count(*) FROM pgmms.outbox)=1 FROM items') == t ]]
done
echo 'PASS T12: live and disabled inbound mappings blocked delivery and retained both pending transactions'

sql publisher 'ALTER PUBLICATION private_pub DROP TABLE items'
sql receiver 'ALTER SUBSCRIPTION private_feed ENABLE'
refresh
sql publisher 'INSERT INTO metrics VALUES(3)'
wait_for 'SELECT count(*)=3 FROM metrics'
"$bin" sync --db @b --peer @a >resumed.json
[[ $(grep -o '"transactions":1[,}]' resumed.json |wc -l) == 2 ]]
"$bin" sync --db @a --peer @b >idle.json
[[ $(grep -o '"transactions":0[,}]' idle.json |wc -l) == 2 ]]
for n in a b; do
    "$bin" status --db "@$n" >/dev/null
    [[ $(sql "$n" "SELECT array_agg(qty ORDER BY id)=ARRAY[11,20,30] AND pgmms.receipts_match()
        AND (SELECT count(*)=2 AND bool_and(state='applied') FROM pgmms.packets) FROM items") == t ]]
done
"$bin" join --verify --db @b --from @a --node B >/dev/null
/opt/pgmms-monitor --peers @a,@b >/dev/null
echo 'PASS T12: after removal and refresh, both pending transactions arrived once and unrelated replication continued'
