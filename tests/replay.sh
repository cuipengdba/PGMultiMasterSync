#!/usr/bin/env bash
# T08. Drop an acknowledgment after commit, delay a predecessor, then send
# the original COPY stream again after further writes on all three peers.
set -Eeuo pipefail
umask 077
trap 'echo "replay test failed at line $LINENO (caller ${BASH_LINENO[0]:-main})" >&2' ERR
bin=${PGMMS:-/opt/pgmms}
[[ $bin == /* && -x $bin ]]
export PGCONNECT_TIMEOUT=5
sql(){ psql -XqAtw -v ON_ERROR_STOP=1 -d "service=$1" -c "$2"; }
pair(){ "$bin" sync --db "@$1" --peer "@$2" >pair.json; }
round(){ "$bin" run --once --peers @a,@b,@c >round.json; }
require(){ [[ $(sql "$1" "$2") == t ]]; }
if [[ ${1:-} == --lab ]]; then
    [[ $# == 1 && $EUID != 0 && ${CASE_DATABASE:-} =~ ^pgmms_replay_[a-z0-9]{1,16}$ ]]
    [[ -O . && $(stat -c %a .) == 700 && -z $(ls -A .) ]]
    [[ -r ${PGPASSFILE:-} && -r ${PGSERVICEFILE:-} ]]
else
    [[ $# == 0 && -f /.dockerenv && $(id -un) == postgres && $(ls /sys/class/net) == lo ]] || exit 64
    root=$(mktemp -d /tmp/replay.XXXXXXXX)
    cd "$root"
    export PGHOST="$root" PGUSER=postgres PGSERVICEFILE="$root/services"
    CASE_DATABASE=pgmms_replay_ci
    cleanup(){
        rc=$?
        trap - EXIT
        for n in a b c; do
            if [[ -f "$n/postmaster.pid" ]]; then pg_ctl -D "$n" -m fast -w stop >/dev/null || rc=1; fi
        done
        exit "$rc"
    }
    trap cleanup EXIT
    port=15671
    for n in a b c; do
        initdb -D "$n" --no-locale -E UTF8 --auth-local=peer --auth-host=reject >/dev/null
        printf '[%s]\nhost=%s\nport=%s\ndbname=%s\n' "$n" "$root" "$port" "$CASE_DATABASE" >>services
        pg_ctl -D "$n" -o "-k $root -p $port -c listen_addresses= -c shared_buffers=24MB" -l "$n.log" -w start >/dev/null
        createdb -p "$port" "$CASE_DATABASE"
        port=$((port+1))
    done
fi
seen=' '
for n in a b c; do
    id=$(sql "$n" "SELECT system_identifier FROM pg_control_system()
        WHERE current_database()='$CASE_DATABASE' AND current_setting('server_version_num')::int BETWEEN 180007 AND 189999
          AND to_regnamespace('pgmms') IS NULL AND NOT EXISTS(SELECT FROM pg_extension WHERE extname='pgactive')
          AND NOT EXISTS(SELECT FROM pg_class WHERE relnamespace='public'::regnamespace AND relkind IN ('r','p','v','m','f','S'))")
    [[ $id =~ ^[0-9]+$ && $seen != *" $id "* ]]
    seen+="$id "
done
echo 'PASS T08: three empty databases on distinct PostgreSQL 18 systems'
sql a "CREATE TABLE items(id int PRIMARY KEY, qty int NOT NULL); INSERT INTO items VALUES(1,10),(2,20)"
"$bin" init --db @a --node A --table public.items >/dev/null
for n in b c; do
    "$bin" invite --db @a | "$bin" join --db "@$n" --node "${n^^}" --from @a >/dev/null
done
round
export REAL_PSQL
REAL_PSQL=$(command -v psql)
mkdir fault
cat >fault/psql <<'WRAP'
#!/usr/bin/env bash
set -euo pipefail
file=$(mktemp fault/incoming.XXXXXXXX)
trap 'rm -f -- "$file"' EXIT
cat >"$file"
if grep -q 'PERFORM pgmms.drain' "$file"; then
    if [[ ${CAPTURE_WAITING:-} == 1 ]]; then
        "$REAL_PSQL" "$@" <"$file"
        mv "$file" fault/waiting.sql
        exit 0
    fi
    "$REAL_PSQL" "$@" <"$file" >/dev/null
    mv "$file" fault/committed.sql
    exit 1
fi
"$REAL_PSQL" "$@" <"$file"
WRAP
chmod 700 fault/psql
sql a 'BEGIN; UPDATE items SET qty=11 WHERE id=1; DELETE FROM items WHERE id=2; INSERT INTO items VALUES(3,30); COMMIT'
rc=0
PATH="$PWD/fault:$PATH" pair a b 2>fault/expected.log || rc=$?
[[ $rc == 1 && -s fault/committed.sql ]]
require b "SELECT array_agg(qty ORDER BY id)=ARRAY[11,30] AND (SELECT count(*) FROM pgmms.receipts)=1 AND pgmms.receipts_match() FROM items"
replay(){ psql -XqAtw -v ON_ERROR_STOP=1 -d service=b <fault/committed.sql >/dev/null; }
replay
pair a b
require b "SELECT count(*)=1 AND bool_and(state='applied') AND pgmms.receipts_match() FROM pgmms.packets"
echo 'PASS T08: committed receiver survived lost acknowledgment, duplicate COPY and normal retry'
sql b 'BEGIN; INSERT INTO items VALUES(4,40); UPDATE items SET qty=31 WHERE id=3; COMMIT'
rc=0
CAPTURE_WAITING=1 PATH="$PWD/fault:$PATH" pair b c 2>fault/waiting.log || rc=$?
[[ $rc == 1 && -s fault/waiting.sql ]]
replay_waiting(){ psql -XqAtw -v ON_ERROR_STOP=1 -d service=c <fault/waiting.sql >/dev/null; }
replay_waiting
require c "SELECT array_agg(id ORDER BY id)=ARRAY[1,2] AND array_agg(qty ORDER BY id)=ARRAY[10,20]
    AND (SELECT count(*) FROM pgmms.packets WHERE state='waiting' AND reason='predecessor')=1
    AND pgmms.receipts_match() FROM items"
pair a c
round
replay_waiting
require c "SELECT array_agg(qty ORDER BY id)=ARRAY[11,31,40]
    AND (SELECT count(*)=2 AND bool_and(state='applied') FROM pgmms.packets)
    AND pgmms.receipts_match() FROM items"
echo 'PASS T08: the same duplicate was safe before and after its local receipt advanced'
echo 'PASS T08: out-of-order transaction stayed atomic and drained after its predecessor'
sql c 'BEGIN; UPDATE items SET qty=12 WHERE id=1; UPDATE items SET qty=32 WHERE id=3; COMMIT'
round
proof(){
    sql "$1" "SELECT pgmms.digest(jsonb_agg(to_jsonb(i) ORDER BY id)),
        (SELECT pgmms.digest(jsonb_agg(to_jsonb(v) ORDER BY entity_id,row_key)) FROM pgmms.versions v),
        (SELECT pgmms.digest(jsonb_agg(to_jsonb(p) ORDER BY origin,batch)) FROM pgmms.packets p),
        (SELECT pgmms.digest(jsonb_agg(to_jsonb(r) ORDER BY origin,batch)) FROM pgmms.receipts r)
      FROM items i HAVING array_agg(id ORDER BY id)=ARRAY[1,3,4] AND array_agg(qty ORDER BY id)=ARRAY[12,32,40]
      AND (SELECT count(*)=1 AND bool_and(row_key=jsonb_build_object('id',2)) FROM pgmms.versions WHERE deleted)
      AND (SELECT count(*)=3 AND count(DISTINCT origin)=3 AND bool_and(state='applied')
             AND sum(jsonb_array_length(body->'events'))=7 FROM pgmms.packets)
      AND (SELECT count(*) FROM pgmms.receipts)=3 AND pgmms.receipts_match() AND pgmms.ledger_ok()"
}
before=$(proof b)
[[ -n $before ]]
# Probe only the receive path, in the original COPY transaction. Roll back
# even if a broken receiver accepts the duplicate. Never commit the faults.
[[ $(head -n1 fault/committed.sql) == 'BEGIN;' && $(tail -n1 fault/committed.sql) == 'COMMIT;' ]]
reject_duplicate(){
    local name=$1 mutation=$2 rc=0
    {
        echo 'BEGIN;'
        echo "$mutation WHERE origin=(SELECT member_id FROM pgmms.members WHERE label='A') AND batch=1 RETURNING batch AS touched \gset"
        sed '1d;$d' fault/committed.sql
        echo 'ROLLBACK;'
    } >fault/probe.sql
    psql -XqAtw -v ON_ERROR_STOP=1 -d service=b <fault/probe.sql >fault/probe.out 2>fault/probe.err || rc=$?
    if [[ $rc != 3 ]] || ! grep -Fq 'duplicate packet or receipt differs' fault/probe.err; then
        echo "unexpected duplicate result for $name (exit $rc)" >&2
        return 1
    fi
    [[ $(proof b) == "$before" ]]
}
reject_duplicate body "UPDATE pgmms.packets SET body=body-'events'"
reject_duplicate tx "UPDATE pgmms.packets SET tx='0'"
reject_duplicate missing 'DELETE FROM pgmms.receipts'
reject_duplicate digest "UPDATE pgmms.receipts SET digest='bad'"
reject_duplicate state "UPDATE pgmms.receipts SET state='waiting'"
reject_duplicate reason "UPDATE pgmms.receipts SET reason='unexpected'"
reject_duplicate order 'UPDATE pgmms.receipts SET event_ids=array_reverse(event_ids)'
echo 'PASS T08: duplicate rejected on changed body, tx, missing receipt, digest, state, reason and event order'
pids=()
for i in 1 2 3 4; do
    replay &
    pids+=($!)
done
for pid in "${pids[@]}"; do wait "$pid"; done
[[ $(proof b) == "$before" ]]
echo 'PASS T08: four concurrent duplicates left rows, versions, packets and receipts unchanged'
replay
replay
[[ $(proof b) == "$before" ]]
round
for n in a b c; do
    [[ $(proof "$n") == "$before" ]]
    "$bin" status --db "@$n" >/dev/null
done
echo "PASS T08: late duplicates preserve 3 rows, 1 tombstone, 7 events, 3 packets, 3 receipts and all digests $before"
