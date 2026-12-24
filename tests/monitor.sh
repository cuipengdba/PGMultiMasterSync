#!/usr/bin/env bash
# Disposable package-test cluster only. No production service names.
set -euo pipefail
umask 077
trap 'echo "monitor test failed line=$LINENO" >&2' ERR
[[ -f /.dockerenv && $(id -un) == postgres && $(ls /sys/class/net) == lo ]]
[[ $PGHOST == /tmp && $(psql -XqAtw -d postgres -c 'SHOW data_directory') == /tmp/test ]]
dir=$(mktemp -d /tmp/monitor.XXXXXXXX)
cd "$dir"
export PGSERVICEFILE="$PWD/services" PGMMS_ARCHIVE="$PWD/private-vault" PGMMS_PEERS=@secret_a,@secret_b
mkdir -m700 "$PGMMS_ARCHIVE"
for n in a b; do
    createdb "monitor_$n"
    printf '[secret_%s]\nhost=/tmp\ndbname=monitor_%s\n' "$n" "$n" >>services
done
printf '[secret_offline]\nhost=/tmp/private-vault\ndbname=monitor_missing\n' >>services
sql(){ psql -XqAtw -v ON_ERROR_STOP=1 -d "monitor_$1" -c "$2"; }
check(){
    local want=$1 rc=0
    shift
    PGOPTIONS='-c default_transaction_read_only=on' pgmms-monitor "$@" >report 2>diag || rc=$?
    [[ $rc == "$want" && -s report && ! -s diag ]]
    if grep -Eq 'secret_|monitor_[ab]|private-vault|private-row|private-node|private_owner|/tmp/|postgresql:|@' report diag; then
        echo 'diagnostic leak' >&2
        exit 1
    fi
}
sync_pair(){ pgmms run --once --peers "$PGMMS_PEERS" >/dev/null; }
sql a "CREATE TABLE secret_items(id int PRIMARY KEY, note text)"
pgmms init --db @secret_a --node private-node-A --table public.secret_items >/dev/null
pgmms invite --db @secret_a | pgmms join --db @secret_b --node private-node-B --from @secret_a >/dev/null
sync_pair
check 0
grep -q '"ok":true' report
sql a "BEGIN; INSERT INTO secret_items VALUES(1,'private-row'),(2,'two'); UPDATE secret_items SET note='three' WHERE id=2; COMMIT"
check 1
grep -q '"unsealed_transactions":1' report
grep -q '"outbox_events":3' report
[[ $(sql a 'SELECT count(*) FROM pgmms.packets') == 0 ]]
[[ $(sql b 'SELECT count(*) FROM secret_items') == 0 ]]
sql a 'SELECT pgmms.seal()' >/dev/null
check 1 --format prometheus
grep -qx 'pgmms_missing_deliveries{source="1",target="2"} 1' report
grep -qx 'pgmms_missing_deliveries{source="2",target="1"} 0' report
[[ $(sql b 'SELECT count(*) FROM secret_items') == 0 ]]
sync_pair
check 0 --format prometheus
grep -qx 'pgmms_ok 1' report
grep -Eq '^pgmms_metadata_bytes\{peer="1"\} [1-9][0-9]*$' report
check 1 --peers @secret_a,@secret_offline
grep -q '"connection"' report
if grep -q 'missing_deliveries' report; then exit 1; fi
PGMMS_ARCHIVE="$dir/absent" check 1
grep -q '"archive_state":"unavailable"' report
[[ ! -e absent ]]
export PGMMS_METRICS_DIR="$dir/metrics"
mkdir -m750 "$PGMMS_METRICS_DIR"
collect(){ bash /bundle/deploy/monitor/collect.sh; }
collect
file=$PGMMS_METRICS_DIR/pgmms.prom
[[ $(stat -c %a "$file") == 640 ]]
grep -qx 'pgmms_ok 1' "$file"
rc=0
PGMMS_PEERS=@secret_a,@secret_offline collect || rc=$?
[[ $rc == 1 ]]
grep -qx 'pgmms_ok 0' "$file"
sha256sum "$file" >saved.sha256
rc=0
PGMMS_PEERS=invalid collect 2>expected-error || rc=$?
[[ $rc == 2 ]]
sha256sum -c --status saved.sha256
echo 'PASS: collector replaces healthy samples on alert, preserves the last report on bad config'
echo 'PASS: packaged monitor counts local commits and missing deliveries without sealing, writing or leaking endpoints'
# The second batch shares a nonempty prefix with B. Fail only the
# follow-up query, so both first snapshots remain usable and read-only.
sql a "INSERT INTO secret_items VALUES(3,'private-row')"
sql a 'SELECT pgmms.seal()' >/dev/null
check 1
grep -q '"source":1,"target":2,"state":"behind","missing_deliveries":1' report
mkdir -m700 fail-prefix
cat >fail-prefix/psql <<'SH'
#!/usr/bin/env bash
set -eu
export PATH=${PATH#*:}
input=$(mktemp)
trap 'unlink "$input"' EXIT
cat >"$input"
if grep -Fq '\set cuts ' "$input"; then
    echo 'private-row secret_a' >&2
    exit 2
fi
psql "$@" <"$input"
SH
chmod 700 fail-prefix/psql
PATH="$PWD/fail-prefix:$PATH" check 1
grep -q '"source":1,"target":2,"state":"unknown"}' report
grep -q '"source":2,"target":1,"state":"current","missing_deliveries":0' report
[[ $(grep -o '"readable":true' report | wc -l) == 2 ]]
[[ $(sql b 'SELECT count(*) FROM secret_items') == 2 ]]
sync_pair
check 0
echo 'PASS: verified nonempty history, failed prefix check hid lag without losing the healthy direction'
# With matching stored digest columns, the old monitor called both
# directions current. Corrupt only the disposable receiver. No sync runs
# until the original packet and receipt have both been restored.
sql b "CREATE TABLE saved_packet AS
    SELECT p.body,p.digest,r.event_ids FROM pgmms.packets p JOIN pgmms.receipts r USING(origin,batch)
    WHERE p.batch=1"
[[ $(sql b 'SELECT cardinality(event_ids) FROM saved_packet') == 3 ]]
bad_history(){
    local why=$1 rc=0
    PGOPTIONS='-c default_transaction_read_only=on' pgmms status --db @secret_b >status.json 2>diag || rc=$?
    [[ $rc == 1 && ! -s diag ]]
    grep -Eq '"history_ok" *: *false' status.json
    grep -Eq '"invalid_packets" *: *1[,}]' status.json
    grep -Eq '"missing_packets" *: *0[,}]' status.json
    if grep -q 'private-row' status.json; then exit 1; fi
    check 1 --format prometheus
    grep -qx 'pgmms_invalid_packets{peer="1"} 0' report
    grep -qx 'pgmms_invalid_packets{peer="2"} 1' report
    [[ $(grep -c '^pgmms_direction_state{.*state="history-gap"} 1' report) == 2 ]]
    if grep -q '^pgmms_missing_deliveries{' report; then exit 1; fi
    echo "PASS T08: status and monitor rejected $why without reporting a delivery count"
    sql b "UPDATE pgmms.packets p SET body=s.body,digest=s.digest FROM saved_packet s WHERE p.batch=1;
           UPDATE pgmms.receipts r SET digest=s.digest,event_ids=s.event_ids FROM saved_packet s WHERE r.batch=1"
}
sql b 'UPDATE pgmms.receipts SET event_ids=array_reverse(event_ids) WHERE batch=1'
bad_history reversed-receipt
sql b 'UPDATE pgmms.receipts SET event_ids=event_ids[1:2] WHERE batch=1'
bad_history short-receipt
sql b 'UPDATE pgmms.receipts SET event_ids=array_append(event_ids,4::bigint) WHERE batch=1'
bad_history long-receipt
sql b "UPDATE pgmms.packets SET body=body-'events' WHERE batch=1"
bad_history lost-events
# Recompute both digest columns so each probe exercises an independent
# check. Malformed input must never be cast into a database diagnostic.
changed_body(){
    sql b "UPDATE pgmms.packets SET body=$1 WHERE batch=1;
           UPDATE pgmms.packets SET digest=pgmms.digest(body) WHERE batch=1;
           UPDATE pgmms.receipts r SET digest=p.digest FROM pgmms.packets p
             WHERE (p.origin,p.batch)=(r.origin,r.batch) AND p.batch=1"
}
changed_body "jsonb_set(body,'{group}',to_jsonb('wrong-group'::text))"
bad_history wrong-group
changed_body "jsonb_set(body,'{events}','{}')"
bad_history malformed-events
changed_body "jsonb_set(body,'{events,0,id}',to_jsonb('private-row'::text))"
bad_history malformed-id
sql b 'UPDATE pgmms.receipts SET event_ids=ARRAY[NULL,2,3]::bigint[] WHERE batch=1'
bad_history missing-id
# A database awaiting the ordered-receipt migration cannot report zero.
sql b 'ALTER TABLE pgmms.receipts RENAME COLUMN event_ids TO saved_ids'
check 1 --format prometheus
grep -qx 'pgmms_invalid_packets{peer="1"} 0' report
if grep -q '^pgmms_invalid_packets{peer="2"}' report; then exit 1; fi
[[ $(grep -c '^pgmms_direction_state{.*state="history-gap"} 1' report) == 2 ]]
sql b 'ALTER TABLE pgmms.receipts RENAME COLUMN saved_ids TO event_ids'
check 0
grep -q '"invalid_packets":0' report
PGOPTIONS='-c default_transaction_read_only=on' pgmms status --db @secret_b >status.json
grep -Eq '"invalid_packets" *: *0[,}]' status.json
echo 'PASS T08: original packet and ordered receipt restored healthy read-only samples'
sql a "UPDATE secret_items SET note='one' WHERE id=1"
sql b "UPDATE secret_items SET note='different' WHERE id=1"
rc=0
sync_pair || rc=$?
[[ $rc == 1 ]]
check 1
grep -Eq '"conflicts":[1-9]' report
sql b 'DELETE FROM pgmms.packets WHERE origin<>(SELECT node_id FROM pgmms.node) AND batch=1'
check 1
grep -q '"history-gap"' report
grep -q '"missing_packets":1,"invalid_packets":0' report
[[ $(sql b 'SELECT count(*) FROM pgmms.packets WHERE origin<>(SELECT node_id FROM pgmms.node) AND batch=1') == 0 ]]
echo 'PASS: packaged monitor reports unresolved conflict, missing packet and offline member without repairing history'
