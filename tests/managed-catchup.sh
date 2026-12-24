# Sourced after managed.sh verifies the isolated three-writer fixture.
# Each writer produces enough packets to require a second export.
[[ $scenario == catchup && $PWD == "$root" && $base == "$root/state" ]]
source "$test_dir/check-routes.sh"
sha256sum "$base"/{state,identity,control,g1/t{a,b,c}.pgid} vault/*.pgmms >initial.sha
prepare_offline_c

# All elapsed times use the same Linux monotonic clock, including --lab.
tick_ms(){
    local seconds
    read -r seconds _ </proc/uptime
    echo "$((10#${seconds/./} * 10))"
}
load_writer(){
    psql -XqAtw -v ON_ERROR_STOP=1 -d "service=$1" -v offset_id="$2" <<'SQL'
SELECT format('INSERT INTO items SELECT i,repeat(md5(i::text),4) FROM generate_series(%s,%s) i',
    :offset_id+2*k-1,:offset_id+2*k) FROM generate_series(1,257) k ORDER BY k
\gexec
SQL
}
# A sealed-history comparison alone misses the disconnected writer's
# committed outbox. Check both the snapshot and unsealed transaction count.
backlog(){
    local n=$1 receipts=$2 unsealed=$3 rows=$4
    [[ $(sql "$n" "SELECT (SELECT count(*) FROM pgmms.receipts),
        (SELECT count(DISTINCT e.txid) FROM pgmms.outbox e,pgmms.node
         WHERE e.entity_id IS NOT NULL AND NOT EXISTS(
             SELECT FROM pgmms.packets p WHERE p.origin=node_id AND p.tx=e.txid::text)),
        (SELECT count(*) FROM items),pgmms.receipts_match()") == "$receipts|$unsealed|$rows|t" ]]
}

# Observe the last A batch at C, then commit before B finishes reaching C.
# The update and delete share a transaction and must reach BOTH peers.
write_during_replay(){
    psql -XqAtw -v ON_ERROR_STOP=1 -d service=c <<'SQL'
SET statement_timeout='180s';
DO $wait$
BEGIN
    WHILE NOT EXISTS(SELECT FROM pgmms.receipts r JOIN pgmms.members m ON r.origin=m.member_id
                     WHERE m.label='A' AND r.batch=258 AND r.state='applied') LOOP
        PERFORM pg_sleep(0.05);
    END LOOP;
END $wait$;
SQL
    sql a "BEGIN; UPDATE items SET note='during-replay' WHERE id=1; DELETE FROM items WHERE id=4; COMMIT"
    [[ $(sql c "SELECT count(*) FROM items WHERE id BETWEEN 20001 AND 20514") == 0 ]]
    echo 'PASS T01: update and delete committed after C received A and before C received B'
}

begin_ms=$(tick_ms)
load_writer a 10000 & client_a=$!
load_writer b 20000 & client_b=$!
load_writer c 30000 & client_c=$!
rc=0
for client in "$client_a" "$client_b" "$client_c"; do wait "$client" || rc=$?; done
[[ $rc == 0 ]]
loaded_ms=$(tick_ms)
for n in a b c; do backlog "$n" 3 257 518; done
PATH="$root/offline:$PATH" once >isolated.json 2>isolated.err || rc=$?
[[ $rc == 1 && $(<offline/connection) == 2 ]]
grep -Fxq 'relay: incomplete business group, no cutover' isolated.err
[[ $(delivery_map "$(<isolated.json)" direct 'ab=257,ba=257') == t ]]
for n in a b; do backlog "$n" 517 0 1032; done
backlog c 3 257 518
[[ $(find vault -name '*.pgmms' |wc -l) == 517 ]]
echo 'PASS T01: 771 commits, 1542 pending deliveries, 514 direct deliveries, 1028 outstanding'

write_during_replay & writer=$!
rejoin_ms=$(tick_ms)
rc=0
once >replay.json || rc=$?
replayed_ms=$(tick_ms)
wait "$writer"
[[ $rc == 0 ]]
once >late.json
drained_ms=$(tick_ms)
once >idle.json
idle_ms=$(tick_ms)
expected='ab=0,ac=257,ba=0,bc=257,ca=257,cb=257'
[[ $(delivery_map "$(<replay.json)" pgactive "$expected") == t ]]
[[ $(delivery_map "$(<replay.json)" direct "$expected") == f ]]
[[ $(delivery_map "$(<replay.json)" pgactive "${expected/cb=257/cb=256}") == f ]]
[[ $(delivery_map "$(<late.json)" pgactive 'ab=1,ac=1,ba=0,bc=0,ca=0,cb=0') == t ]]
[[ $(routes "$(<idle.json)" 0) == t ]]
echo 'PASS T01: 1028 original and 2 new deliveries via pgactive, then six distinct idle directions'

reference=''
for n in a b c; do
    backlog "$n" 775 0 1545
    proof=$(sql "$n" "WITH expected AS (
         SELECT * FROM (VALUES (1,'during-replay'),(2,'b'),(3,'c')) AS seed(id,note)
         UNION ALL
         SELECT k+i,repeat(md5((k+i)::text),4) FROM unnest(ARRAY[10000,20000,30000]) k,
            generate_series(1,514) i
       )
       SELECT pgmms.transfer_digest(),
          pgmms.digest(jsonb_agg(to_jsonb(p) ORDER BY origin,batch)),
          pgmms.digest(jsonb_agg(to_jsonb(r) ORDER BY origin,batch)),
          (SELECT pgmms.digest(jsonb_agg(to_jsonb(v) ORDER BY entity_id,row_key)) FROM pgmms.versions v)
       FROM pgmms.packets p JOIN pgmms.receipts r USING(origin,batch)
       HAVING count(*)=775 AND sum(cardinality(r.event_ids))=1548 AND pgmms.ledger_ok()
          AND bool_and(p.state='applied' AND p.digest=pgmms.digest(p.body)
              AND r.event_ids=pgmms.packet_event_ids(p.body))
          AND NOT EXISTS(TABLE expected EXCEPT ALL SELECT id,note FROM items)
          AND (SELECT count(*)=1546 AND count(*) FILTER (WHERE deleted)=1
               AND bool_and(NOT deleted OR row_key=jsonb_build_object('id',4)) FROM pgmms.versions)")
    [[ -n $proof && ( -z $reference || $proof == "$reference" ) ]]
    reference=$proof
    "$PGMMS" status --db "@$n" >/dev/null
    PGOPTIONS='-c default_transaction_read_only=on' "$PGMMS" archive --verify --db "@$n" >"archive-$n.json"
    grep -Fq '"receipts":775,"verified":775,"missing_files":0,"invalid_files":0' "archive-$n.json"
done
sha256sum -c --status initial.sha
[[ $(business) == "$identity" && ! -e $base/g2 && ! -e $base/g1/maintenance ]]
[[ $(find vault -name '*.pgmms' |wc -l) == 775 ]]
bytes=$(find vault -name '*.pgmms' -printf '%s\n' |awk '{sum+=$1}END{print sum}')
checked_ms=$(tick_ms)
echo "PASS T01: three members match, 1545 rows, 1546 versions, 1548 events, 775 verified archives $reference"
echo "catchup load_ms=$((loaded_ms-begin_ms)) isolated_ms=$((rejoin_ms-begin_ms)) replay_ms=$((replayed_ms-rejoin_ms)) drain_ms=$((drained_ms-rejoin_ms)) idle_ms=$((idle_ms-drained_ms)) verified_ms=$((checked_ms-rejoin_ms)) archive_bytes=$bytes"
