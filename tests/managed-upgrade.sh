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
write_three(){
    local n offset=$1
    for n in a b c; do
        offset=$((offset+1))
        sql "$n" "INSERT INTO items VALUES($offset,'$n')"
    done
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
    [[ $rc == 0 && $(grep -o '"path":"pgactive"' <<<"$report" |wc -l) == 6 ]]
    [[ $report != *'"path":"direct'* && $(grep -oE '"transactions":1[,}]' <<<"$report" |wc -l) == 6 ]]
    assert_same "$expected"
    for n in a b c; do
        "$PGMMS" status --db "@$n" >/dev/null
        proof=$(sql "$n" "SELECT pgmms.digest(jsonb_agg(to_jsonb(p) ORDER BY origin,batch)),
           (SELECT pgmms.digest(jsonb_agg(to_jsonb(v) ORDER BY entity_id,row_key)) FROM pgmms.versions v)
           FROM pgmms.packets p HAVING count(*)=$count AND pgmms.ledger_ok() AND pgmms.receipts_match()
           AND (SELECT count(*) FROM pgmms.receipts)=$count")
        [[ -n $proof && ( -z $ref || $ref == "$proof" ) ]]
        ref=$proof
    done
    preserved
    [[ $(find vault -name '*.pgmms' |wc -l) == "$count" ]]
    once >"$phase-idle.json"
    [[ $(grep -o '"transactions":0' "$phase-idle.json" |wc -l) == 6 ]]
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
sha256sum vault/*.pgmms >upgraded.sha

# Reject one candidate round with a missing archive volume. Leave every
# real packet in place and roll back both the CLI and the controller.
write_three 20
rc=0
PGMMS_ARCHIVE="$root/absent" once >failed.json 2>failed.log || rc=$?
[[ $rc == 1 && ! -e absent && $(grep -o '"reason":"archive-unavailable"' failed.json |wc -l) == 3 ]]
for n in a b c; do
    [[ $(sql "$n" "SELECT count(*)=8 AND count(*) FILTER(WHERE id>20 AND note='$n')=1
        AND (SELECT count(*) FROM pgmms.packets)=6 FROM items") == t ]]
done
sha256sum -c --status upgraded.sha
echo 'PASS: missing archive rejected by candidate, one unsealed local transaction on each writer'
select_version "$prior/pgmms" "$prior/deploy/pgactive/managed.sh" 0.8.0
rows+=',21=a,22=b,23=c'
delivered rollback 9 "$rows"
write_three 30
rows+=',31=a,32=b,33=c'
delivered previous-version-writes 12 "$rows"
select_version "$candidate" "$candidate_manager" "$candidate_version"
write_three 40
rows+=',41=a,42=b,43=c'
delivered re-upgrade 15 "$rows"
sha256sum -c --status upgraded.sha
echo 'PASS: managed upgrade, failed round, rollback and re-upgrade preserved controller binding and generation'
