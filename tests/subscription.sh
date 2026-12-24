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
check_blocked(){
    reject /opt/pgmms-monitor --peers @a,@b
    [[ $(grep -o '"state":"native-replication"' rejected.out |wc -l) == 2 ]]
    if grep -q 'missing_deliveries' rejected.out; then return 1; fi
    reject /opt/pgmms-monitor --peers @a,@b --format prometheus
    [[ $(grep -c '^pgmms_direction_state{.*state="native-replication"} 1$' rejected.out) == 2 ]]
    if grep -q '^pgmms_missing_deliveries{' rejected.out; then return 1; fi
}
check_blocked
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
check_blocked
echo 'PASS T12: active and disabled mappings suppress backlog in JSON and Prometheus'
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

# Commit the mapping from another session after the result SELECT, while
# the packet and receipt are still tentative in the delivery transaction.
mkdir late
cat >late/refresh <<'ADMIN'
set -euo pipefail
PGOPTIONS='-c lock_timeout=4s -c statement_timeout=10s' \
    "$REAL_PSQL" -XqAtw -v ON_ERROR_STOP=1 -d service=receiver \
    -c 'ALTER SUBSCRIPTION private_feed REFRESH PUBLICATION WITH (copy_data=false)' >/dev/null
touch "late/$LATE_ACTION.refreshed"
ADMIN
cat >late/psql <<'WRAP'
#!/usr/bin/env bash
set -euo pipefail
request=$(cat)
if [[ $request == *"PERFORM pgmms.authorize('$LATE_ACTION'"* ]]; then
    # \gset requires one row. Only refresh if the transaction has already
    # sealed or applied the expected packet.
    awk -v expected="$LATE_COUNT" '
        /^DO \$delivery\$ BEGIN$/ || /^COMMIT;$/ {
            if (!done++) {
                print "SELECT 1 AS ready WHERE (SELECT count(*) FROM pgmms.packets)=" expected " \\gset"
                print "\\! bash late/refresh"
            }
        }
        {print}
    ' <<<"$request" | "$REAL_PSQL" "$@"
else
    "$REAL_PSQL" "$@" <<<"$request"
fi
WRAP
chmod 700 late/psql
sql receiver "ALTER DATABASE postgres SET default_transaction_isolation='repeatable read'"
[[ $(sql a 'SHOW transaction_isolation') == 'repeatable read' ]]
sql a 'INSERT INTO items VALUES(4,40)'
for action in export receive; do
    if [[ $action == export ]]; then
        source=a target=b expected=3 at_b=2
    else
        sql b 'INSERT INTO items VALUES(5,50)'
        source=b target=a expected=4 at_b=4
    fi
    sql publisher 'ALTER PUBLICATION private_pub ADD TABLE items'
    PATH="$PWD/late:$PATH" LATE_ACTION=$action LATE_COUNT=$expected \
        reject "$bin" sync --db "@$source" --peer "@$target"
    [[ -f late/$action.refreshed ]]
    grep -Fq "$action on @a failed" rejected.err
    [[ $(sql a "SELECT EXISTS(SELECT FROM pg_subscription_rel WHERE srrelid='items'::regclass)
        AND (SELECT count(*) FROM pgmms.packets)=$expected-1
        AND (SELECT count(*) FROM pgmms.receipts)=$expected-1
        AND NOT EXISTS(SELECT FROM items WHERE id=5)") == t ]]
    [[ $(sql b "SELECT count(*) FROM pgmms.packets") == $at_b ]]
    sql publisher 'ALTER PUBLICATION private_pub DROP TABLE items'
    refresh
    "$bin" sync --db "@$source" --peer "@$target" >retry.json
    [[ $(grep -o '"transactions":1[,}]' retry.json |wc -l) == 1 ]]
    for n in a b; do
        [[ $(sql "$n" "SELECT pgmms.receipts_match() AND (SELECT count(*) FROM items)=$expected+1
            AND (SELECT count(*)=$expected AND bool_and(state='applied') FROM pgmms.packets)") == t ]]
    done
    echo "PASS T12: late subscription refresh rolled back $action and retry delivered once"
done
"$bin" sync --db @a --peer @b >idle.json
[[ $(grep -o '"transactions":0[,}]' idle.json |wc -l) == 2 ]]
for n in a b; do
    [[ $(sql "$n" "SELECT array_agg(qty ORDER BY id)=ARRAY[11,20,30,40,50] FROM items") == t ]]
done
sql publisher 'INSERT INTO metrics VALUES(4)'
wait_for 'SELECT count(*)=4 FROM metrics'
/opt/pgmms-monitor --peers @a,@b >/dev/null
echo 'PASS T12: 5 matching rows, 4 receipts, 2 idle directions and unrelated stream live'
