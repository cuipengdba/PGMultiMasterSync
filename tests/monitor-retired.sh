#!/usr/bin/env bash
# The package test uses a temporary socket-only cluster. Reproduce the
# business-side controller records here. No pgactive extension is needed.
set -euo pipefail
trap 'echo "retirement monitor test failed line=$LINENO" >&2' ERR
umask 077
[[ -f /.dockerenv && $(id -un) == postgres && $(ls /sys/class/net) == lo ]]
[[ $PGHOST == /tmp && $(psql -XqAtw -d postgres -c 'SHOW data_directory') == /tmp/test ]]
work=$(mktemp -d /tmp/retire.XXXXXXXX)
cd "$work"
export PGSERVICEFILE=$work/services PGMMS_ARCHIVE=$work/vault PGMMS_PEERS=@left,@right,@former
mkdir -m700 vault
for n in left right former; do
    createdb "retire_$n"
    printf '[%s]\nhost=/tmp\ndbname=retire_%s\n' "$n" "$n" >>services
done
sql(){ psql -XqAtw -v ON_ERROR_STOP=1 -d "service=$1" -c "$2"; }
sql left 'CREATE TABLE items(id int PRIMARY KEY, note text)'
pgmms init --db @left --node A --table public.items >/dev/null
for n in right former; do
    pgmms invite --db @left | pgmms join --db "@$n" --from @left --node "$n" >/dev/null
done
sql left "INSERT INTO items VALUES(1,'left')"
sql right "INSERT INTO items VALUES(2,'right')"
sql former "INSERT INTO items VALUES(3,'private-former')"
sql former "INSERT INTO items VALUES(4,'private-final')"
pgmms run --once --peers "$PGMMS_PEERS" >/dev/null
owner=$(sql left 'SELECT gen_random_uuid()')
job=$(sql left 'SELECT gen_random_uuid()')
former=$(sql former 'SELECT node_id FROM pgmms.node')
for n in left right former; do
    [[ $(sql "$n" 'SELECT count(*) FROM pgmms.packets') == 4 ]]
    sql "$n" "UPDATE pgmms.controller SET owner_id='$owner',member_id=node_id,
        cluster_id=group_id,endpoint=pgmms.endpoint(),generation=1 FROM pgmms.node,pgmms.mesh"
done
private_output(){
    if grep -Eq 'private-|retire_|@|/tmp/|[0-9a-f]{8}-[0-9a-f]{4}-|[0-9a-f]{64}' report diag; then
        echo 'unexpected private monitoring data' >&2
        exit 1
    fi
}
observe(){
    local want=$1 state=$2 directions=$3 rc=0
    PGOPTIONS='-c default_transaction_read_only=on' pgmms-monitor >report 2>diag || rc=$?
    [[ $rc == "$want" && ! -s diag ]]
    private_output
    [[ $(grep -o "\"state\":\"$state\"" report|wc -l) == "$directions" ]]
    if ((want)); then
        if grep -q '"missing_deliveries"' report; then exit 1; fi
        rc=0
        PGOPTIONS='-c default_transaction_read_only=on' pgmms-monitor --format prometheus >report 2>diag || rc=$?
        [[ $rc == 1 && ! -s diag ]]
        private_output
        grep -qx 'pgmms_ok 0' report
        [[ $(grep -c "^pgmms_direction_state{.*state=\"$state\"} 1$" report) == "$directions" ]]
        if grep -q '^pgmms_missing_deliveries{' report; then exit 1; fi
    else
        [[ $(grep -o '"missing_deliveries":0' report|wc -l) == "$directions" ]]
    fi
}
local_status(){
    local rc=0
    PGOPTIONS='-c default_transaction_read_only=on' pgmms status --db @right >local.json 2>diag || rc=$?
    [[ $rc == "$1" && ! -s diag ]]
    grep -Eq "\"membership_ok\" *: *$2[,}]" local.json
    grep -Eq '"history_ok" *: *true' local.json
    if grep -Eq "$owner|$job|$former|private-" local.json; then exit 1; fi
}
blocked_pair(){
    local expected=$1 rc peers
    for peers in @left,@right @right,@left; do
        rc=0
        PGMMS_CONTROL="$owner/2" pgmms run --once --peers "$peers" >result 2>diag || rc=$?
        [[ $rc == 1 && ! -s diag ]]
        grep -Fq "\"state\":\"retry\",\"reason\":\"$expected\"" result
        if grep -Eq 'private-|[0-9a-f]{8}-[0-9a-f]{4}-|[0-9a-f]{64}' result; then exit 1; fi
    done
}
observe 0 current 6
sql right "UPDATE pgmms.members SET state='isolated' WHERE member_id='$former'"
local_status 1 false
sql right "UPDATE pgmms.members SET state='active' WHERE member_id='$former'"
local_status 0 true
for n in left right former; do
    sql "$n" "UPDATE pgmms.controller SET retired_id='$former',retirement='$job',generation=2;
              UPDATE pgmms.members SET state='retired' WHERE member_id='$former'"
done
export PGMMS_PEERS=@left,@right
sql right "CREATE TABLE saved AS SELECT * FROM pgmms.packets WHERE origin='$former' AND batch=2"
[[ $(sql right 'SELECT count(*) FROM saved') == 1 ]]
observe 0 current 2
sql right "UPDATE pgmms.members SET state='isolated' WHERE member_id='$former'"
local_status 1 false
observe 1 identity-mismatch 2
sql right "UPDATE pgmms.members SET state='retired' WHERE member_id='$former';
           UPDATE pgmms.controller SET retirement=gen_random_uuid()"
local_status 0 true
observe 1 identity-mismatch 2
blocked_pair retirement-mismatch
sql right "UPDATE pgmms.controller SET retirement='$job'"
observe 0 current 2
echo 'PASS T05: inconsistent membership and mismatched retirement task rejected'
# The local packet and receipt still match each other. Only the other
# surviving copy can expose the changed digest or missing final batch.
sql right "UPDATE pgmms.packets SET body=body||jsonb_build_object('test','private-fork')
               WHERE origin='$former' AND batch=2;
           UPDATE pgmms.packets SET digest=pgmms.digest(body) WHERE origin='$former' AND batch=2;
           UPDATE pgmms.receipts r SET digest=p.digest FROM pgmms.packets p
               WHERE (p.origin,p.batch)=(r.origin,r.batch) AND r.origin='$former' AND r.batch=2"
local_status 0 true
observe 1 history-diverged 2
blocked_pair history-diverged
echo 'PASS T05: retired writer fork detected with both local digests consistent'
sql right "DELETE FROM pgmms.packets WHERE origin='$former' AND batch=2;
           DELETE FROM pgmms.receipts WHERE origin='$former' AND batch=2"
local_status 0 true
sql left "INSERT INTO items VALUES(5,'private-left')"
sql right "INSERT INTO items VALUES(6,'private-right')"
observe 1 history-gap 2
blocked_pair retired-history-gap
for n in left right; do
    [[ $(sql "$n" 'SELECT next_batch FROM pgmms.mesh') == 2 ]]
    [[ $(sql "$n" 'SELECT count(*) FROM items') == 5 ]]
done
[[ $(find vault -name '*.pgmms' |wc -l) == 4 ]]
echo 'PASS T05: retired writer tail missing with its receipt, no delivery count'
echo 'PASS T05: both survivor writes stayed local and unsealed until repair'
sql right 'INSERT INTO pgmms.packets SELECT * FROM saved'
local_status 0 true
PGMMS_CONTROL="$owner/2" pgmms run --once --peers "$PGMMS_PEERS" >result
[[ $(grep -o '"transactions":1' result |wc -l) == 2 ]]
for n in left right; do
    [[ $(sql "$n" "SELECT array_agg(id ORDER BY id),pgmms.receipts_match() FROM items") == '{1,2,3,4,5,6}|t' ]]
    pgmms archive --verify --db "@$n" |grep -q '"receipts":6,"verified":6'
done
observe 0 current 2
[[ $(sql right "SELECT count(*) FROM pgmms.receipts WHERE origin='$former'") == 2 ]]
echo 'PASS T05: matching retirement and packet restored two healthy directions'

# Reproduce the private controller files independently of the writer.
# The full --lab rehearsal creates the audit through managed.sh retire.
manager=/bundle/deploy/pgactive/managed.sh
base=$work/state
mkdir -m700 "$base"
export PGMMS_PEERS=@left,@right,@former
group=$(sql left 'SELECT group_id FROM pgmms.mesh')
ids=''
pins=''
for n in left right former; do
    ids+=" $(sql "$n" 'SELECT node_id FROM pgmms.node')"
    pins+=" $(sql "$n" 'SELECT pgmms.endpoint()')"
done
echo "pgmms-v1 retired 1" >"$base/state"
echo "$PGMMS_PEERS$ids $group" >"$base/identity"
echo "$owner$pins $base" >"$base/control"
proof=$(sql former "SELECT pgmms.digest(jsonb_build_array(batch,tx,digest,state,reason,event_ids))
    FROM pgmms.receipts WHERE origin='$former' ORDER BY batch" |tr -d '\n'|sha256sum)
fields="$job $owner $group 1 3 $former 2026-01-01T00:00:00Z"
audit="retire-v2 $fields 2:${proof%% *}"
echo "$audit" >"$base/retirement"
sha256sum "$base"/{state,identity,control,retirement} >journal.sha
# No lookup of the retired service may be necessary after completion.
sed '/^\[former\]$/,$d' services >survivors
export PGSERVICEFILE=$work/survivors
verify(){
    PGOPTIONS='-c default_transaction_read_only=on' PGMMS=/nonexistent \
        flock "$base" bash "$manager" verify-retirement "$base" >result 2>diag
    [[ $(<result) == '{"ok":true,"survivors":2,"retired_batches":2}' && ! -s diag ]]
    sha256sum -c --status journal.sha
}
refuse(){
    local rc=0
    bash "$manager" "$1" "$base" >result 2>diag || rc=$?
    [[ $rc == 1 && ! -s result && $(<diag) == "relay: $2" ]]
}
mismatch='retired history does not match retirement audit'
verify
echo "retire-v2 $fields" >"$base/retirement"
refuse once 'bad retirement history record'
printf '%s\npartial' "$audit" >"$base/retirement"
refuse verify-retirement 'retirement audit mismatch'
echo "retire $fields" >"$base/retirement"
refuse verify-retirement 'legacy retirement has no recorded history digest'
bash "$manager" once "$base" >result
[[ $(grep -o '"transactions":0' result|wc -l) == 2 && $(<"$base/retirement") == "retire $fields" ]]
echo "$audit" >"$base/retirement"
verify
echo 'PASS T05: read-only audit under lock, truncated intent refused, legacy job preserved'
sql left "CREATE TABLE saved AS SELECT * FROM pgmms.packets WHERE origin='$former' AND batch=2"
for n in left right; do
    sql "$n" "DELETE FROM pgmms.packets WHERE origin='$former' AND batch=2"
done
refuse verify-retirement "$mismatch"
bash "$manager" once "$base" >result
grep -q '"restored":2' result
verify
echo 'PASS T05: matched two missing bodies against intact receipts and restored both'
for n in left right; do
    sql "$n" "UPDATE pgmms.packets SET body=body||jsonb_build_object('test','identical') WHERE origin='$former' AND batch=2;
        UPDATE pgmms.packets SET digest=pgmms.digest(body) WHERE origin='$former' AND batch=2;
        UPDATE pgmms.receipts r SET digest=p.digest FROM pgmms.packets p
        WHERE (p.origin,p.batch)=(r.origin,r.batch) AND r.origin='$former' AND r.batch=2"
    [[ $(sql "$n" 'SELECT pgmms.receipts_match()') == t ]]
done
refuse once "$mismatch"
refuse verify-retirement "$mismatch"
echo 'PASS T05: identical replacement packet and receipt on both survivors refused'
for n in left right; do
    sql "$n" "DELETE FROM pgmms.packets WHERE origin='$former' AND batch=2;
        DELETE FROM pgmms.receipts WHERE origin='$former' AND batch=2"
done
sql left "INSERT INTO items VALUES(7,'pending-a')"
sql right "INSERT INTO items VALUES(8,'pending-b')"
refuse once "$mismatch"
refuse verify-retirement "$mismatch"
[[ $(find vault -name '*.pgmms' |wc -l) == 6 ]]
for n in left right; do
    [[ $(sql "$n" 'SELECT next_batch,(SELECT count(*) FROM items) FROM pgmms.mesh') == '3|7' ]]
    sql "$n" "INSERT INTO pgmms.packets SELECT * FROM saved"
done
verify
bash "$manager" once "$base" >result
[[ $(grep -o '"transactions":1' result|wc -l) == 2 ]]
verify
for n in left right; do
    [[ $(sql "$n" 'SELECT array_agg(id ORDER BY id),pgmms.receipts_match() FROM items') == '{1,2,3,4,5,6,7,8}|t' ]]
    pgmms archive --verify --db "@$n" |grep -q '"receipts":8,"verified":8'
done
echo 'PASS T05: identical tail loss blocked both writes, exact recovery resumed both directions'
