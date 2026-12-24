#!/usr/bin/env bash
# Sourced by the disposable managed test after the released controller
# has admitted all three writers and delivered its first six directions.
[[ $scenario == upgrade && $PGMMS == "$prior/pgmms" ]]
sha256sum "$base/identity" "$base/control" "$base/state" "$base"/g1/t{a,b,c}.pgid vault/*.pgmms >initial.sha
preserved(){
    [[ $(cat "$base/state") == 'pgmms-v1 active 1' && ! -e $base/g2 ]]
    sha256sum -c --status initial.sha
    [[ $(business) == "$identity" ]]
    reject "$PGMMS" sync --db @a --peer @b
}
select_version(){
    PGMMS=$1
    manager=$2
    [[ $("$PGMMS" version) == "pgmms $3" ]]
    preserved
}
# The held writer transactions must stay outside the sealed archive until
# rollback. The check must work without controller credentials or writes.
verify_archive(){
    local packets=$1 pending=$2 n rc expected=0
    [[ $PGMMS == "$candidate" ]]
    if [[ $pending == true ]]; then expected=1; fi
    for n in a b c; do
        rc=0
        PGOPTIONS='-c default_transaction_read_only=on' "$PGMMS" archive --verify --db "@$n" >archive-check.json || rc=$?
        [[ $rc == "$expected" ]]
        grep -Fq "\"receipts\":$packets,\"verified\":$packets,\"missing_files\":0,\"invalid_files\":0," archive-check.json
        grep -Fq "\"history_ok\":true,\"missing_packets\":0,\"invalid_packets\":0,\"unsealed\":$pending" archive-check.json
    done
    echo "PASS: managed archive verified against all writers packets=$packets unsealed=$pending"
}
write_three(){
    local n offset=$1
    for n in a b c; do
        offset=$((offset+1))
        sql "$n" "INSERT INTO items VALUES($offset,'$n')"
    done
}
# Six counts alone can hide a missing pair and a duplicate. Compare the
# actual directed links against this group's three active writers.
routes(){
    psql -XqAtw -v ON_ERROR_STOP=1 -d service=a -v report="$1" -v sent="$2" <<'SQL'
WITH members AS (
    SELECT member_id::text AS id, '@'||lower(label) AS service FROM pgmms.members WHERE state='active'
), pairs AS (
    SELECT value AS pair FROM jsonb_array_elements(:'report'::jsonb)
)
SELECT jsonb_array_length(:'report'::jsonb)=3 AND (SELECT count(*) FROM members)=3
   AND count(*)=6 AND count(DISTINCT (s.id,t.id))=6
FROM pairs CROSS JOIN LATERAL jsonb_array_elements(pair#>'{result,links}') AS links(link)
JOIN members s ON s.id=link->>'source'
JOIN members t ON t.id=link->>'target'
WHERE s.id<>t.id AND pair->>'left'=least(s.service,t.service)
  AND pair->>'right'=greatest(s.service,t.service)
  AND pair @> '{"state":"ok","result":{"ok":true,"unresolved":0}}'
  AND jsonb_array_length(pair#>'{result,links}')=2
  AND link->'transactions'=to_jsonb(:'sent'::int)
  AND (:'sent'='0' OR link->>'path'='pgactive');
SQL
}
delivered(){
    local n report proof ref='' phase=$1 count=$2 expected=$3 rc=0
    # Retain the exact report even on a timeout or fallback. A later idle
    # round cannot establish which path delivered an earlier transaction.
    once >"$phase.json" || rc=$?
    report=$(<"$phase.json")
    awk -v stage="$phase" -v rc="$rc" '{
        via+=gsub(/"path":"pgactive"/,"&")
        direct+=gsub(/"path":"direct/,"&")
        sent+=gsub(/"transactions":1[,}]/,"&")
    } END {printf "phase=%s exit=%d pgactive=%d direct=%d single_transaction=%d\n",stage,rc,via,direct,sent}' "$phase.json"
    [[ $rc == 0 && $(routes "$report" 1) == t ]]
    if [[ $phase == upgrade ]]; then
        local duplicate
        duplicate=$(psql -XqAtw -v ON_ERROR_STOP=1 -d service=a -v report="$report" \
            <<<"SELECT jsonb_set(:'report'::jsonb,'{2}',:'report'::jsonb->0)")
        [[ $(routes "$duplicate" 1) == f ]]
        echo 'PASS: duplicate pair rejected despite six pgactive links'
    fi
    assert_same "$expected"
    for n in a b c; do
        "$PGMMS" status --db "@$n" >/dev/null
        proof=$(sql "$n" "SELECT pgmms.digest(jsonb_agg(to_jsonb(p) ORDER BY origin,batch)),
           pgmms.digest(jsonb_agg(to_jsonb(r) ORDER BY origin,batch)),
           (SELECT pgmms.digest(jsonb_agg(to_jsonb(v) ORDER BY entity_id,row_key)) FROM pgmms.versions v)
           FROM pgmms.packets p JOIN pgmms.receipts r USING(origin,batch)
           HAVING count(*)=$count AND pgmms.ledger_ok() AND pgmms.receipts_match()
           AND bool_and(p.digest=pgmms.digest(p.body) AND r.event_ids=pgmms.packet_event_ids(p.body))
           AND (SELECT count(*)=CASE WHEN $count=6 THEN 0 ELSE 1 END
                AND count(*) FILTER (WHERE row_key<>jsonb_build_object('id',4))=0
                FROM pgmms.versions WHERE deleted)")
        if [[ $phase != upgrade ]]; then
            [[ $(sql "$n" "SELECT r.tx,r.event_ids FROM pgmms.receipts r
                JOIN pgmms.members m ON m.member_id=r.origin WHERE r.batch=3 ORDER BY m.label") == "$expected_receipts" ]]
        fi
        [[ -n $proof && ( -z $ref || $ref == "$proof" ) ]]
        ref=$proof
    done
    preserved
    [[ $(find vault -name '*.pgmms' |wc -l) == "$count" ]]
    once >"$phase-idle.json"
    [[ $(routes "$(<"$phase-idle.json")" 0) == t ]]
    printf '%s\n' "$ref" >"$phase.proof"
    echo "PASS: $phase packets=$count, six pgactive deliveries then six idle directions, matching packets and versions"
}
select_version "$candidate" "$candidate_manager" "$candidate_version"
for n in a b c; do
    "$PGMMS" init --db "@$n" --node "${n^^}" --table public.items >/dev/null
done
assert_same '1=a,2=b,3=c,4=remove'
write_three 10
rows='1=a,2=b,3=c,4=remove,11=a,12=b,13=c'
delivered upgrade 6 "$rows"
verify_archive 6 false
sha256sum vault/*.pgmms >upgraded.sha

# Reject one candidate round with a missing archive volume. Leave every
# real packet in place and roll back both the CLI and the controller.
sql a "INSERT INTO items VALUES(21,'a')"
sql b "INSERT INTO items VALUES(22,'b')"
sql c "BEGIN; UPDATE items SET note='changed' WHERE id=3; DELETE FROM items WHERE id=4;
       INSERT INTO items VALUES(23,'c'); COMMIT"
rc=0
PGMMS_ARCHIVE="$root/absent" once >failed.json 2>failed.log || rc=$?
[[ $rc == 1 && ! -e absent && $(grep -o '"reason":"archive-unavailable"' failed.json |wc -l) == 3 ]]
verify_archive 6 true
declare -A pending
for n in a b c; do
    [[ $(sql "$n" "SELECT count(*)=CASE WHEN '$n'='c' THEN 7 ELSE 8 END
        AND count(*) FILTER(WHERE id>20 AND note='$n')=1
        AND (SELECT count(*) FROM pgmms.packets)=6 FROM items") == t ]]
    # The old controller must seal these exact transactions after rollback.
    pending[$n]=$(sql "$n" "SELECT min(e.txid::text),array_agg(event_id ORDER BY event_id)
        FROM pgmms.outbox e WHERE e.entity_id IS NOT NULL AND NOT EXISTS(
            SELECT FROM pgmms.packets p WHERE p.origin=(SELECT node_id FROM pgmms.node) AND p.tx=e.txid::text)
        HAVING count(DISTINCT e.txid)=1 AND string_agg(op,',' ORDER BY event_id)=
            CASE WHEN '$n'='c' THEN 'UPDATE,DELETE,INSERT' ELSE 'INSERT' END")
    [[ -n ${pending[$n]} ]]
done
expected_receipts=$(printf '%s\n' "${pending[a]}" "${pending[b]}" "${pending[c]}")
sha256sum -c --status upgraded.sha
echo 'PASS: missing archive rejected by candidate, one unsealed local transaction on each writer'
select_version "$prior/pgmms" "$prior/deploy/pgactive/managed.sh" "$previous_version"
rows='1=a,2=b,3=changed,11=a,12=b,13=c,21=a,22=b,23=c'
delivered rollback 9 "$rows"
write_three 30
rows+=',31=a,32=b,33=c'
delivered previous-version-writes 12 "$rows"
select_version "$candidate" "$candidate_manager" "$candidate_version"
write_three 40
rows+=',41=a,42=b,43=c'
delivered re-upgrade 15 "$rows"
verify_archive 15 false
sha256sum -c --status upgraded.sha
echo 'PASS: rollback preserved all three pending transactions, event order and the delete tombstone'
echo 'PASS: managed upgrade, failed round, rollback and re-upgrade preserved controller binding and generation'
