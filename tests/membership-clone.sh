#!/usr/bin/env bash
# Sourced only by tests/membership.sh after a new, guarded managed group
# has completed a six-direction exchange. Never drop or overwrite a database.
if $lab; then
    [[ $scenario == clone && $CASE_DATABASE =~ ^pgmms_recovery_[a-z0-9]{1,16}$ ]]
    original=$CASE_DATABASE
    copy_file=$PGMMS_CLONE_SERVICEFILE
else
    original=postgres
    copy_file=$root/duplicate.conf
    sed '/^\[c\]$/,$ s/^dbname=postgres$/dbname=postgres_copy/' "$PGSERVICEFILE" >"$copy_file"
fi
copy_db=${original}_copy
copy_sql(){ PGSERVICEFILE="$copy_file" sql c "$1"; }
endpoint_sql='SELECT pgmms.endpoint()'
for n in a b; do
    site=$(sql "$n" "$endpoint_sql")
    [[ $site =~ ^[0-9a-f]{64}$ && $(PGSERVICEFILE="$copy_file" sql "$n" "$endpoint_sql") == "$site" ]]
done
system_id=$(sql c "SELECT system_identifier FROM pg_control_system()
    WHERE current_database()='$original' AND NOT EXISTS(SELECT FROM pg_database WHERE datname='$copy_db')")
[[ $system_id =~ ^[0-9]+$ ]]
proof="SELECT node_id,group_id,owner_id,endpoint,generation FROM pgmms.node,pgmms.mesh,pgmms.controller
    WHERE owner_id='$controller' AND generation=1 AND member_id=node_id AND cluster_id=group_id"
pinned_c=$(sql c "$proof AND endpoint=pgmms.endpoint()")
[[ -n $pinned_c ]]
sha256sum "$base"/{state,identity,control,g1/t{a,b,c}.pgid} >group.sha
sql c "CREATE DATABASE $copy_db TEMPLATE $original"
copy_guard="current_database()='$copy_db' AND (SELECT system_identifier FROM pg_control_system())=$system_id
    AND endpoint<>pgmms.endpoint()"
[[ $(copy_sql "$proof AND $copy_guard") == "$pinned_c" ]]
[[ $(copy_sql "INSERT INTO public.items SELECT 50,'copy-only' WHERE EXISTS($proof AND $copy_guard) RETURNING id") == 50 ]]

# Require a readable but mismatched endpoint. A failed connection, a missing
# schema or a bad controller generation must not count as a successful test.
check_copy(){
    local rc=0 field left right
    PGSERVICEFILE="$copy_file" "$PGMMS" status --db @c >copy-status.json || rc=$?
    [[ $rc == 1 ]]
    grep -q '"identity_ok": false' copy-status.json
    for field in history_ok layout_ok migrations_ok; do
        grep -q "\"$field\": true" copy-status.json
    done
    rc=0
    PGSERVICEFILE="$copy_file" once >copy-round.log 2>&1 || rc=$?
    [[ $rc == 1 ]]
    grep -q 'member not active or physical identity changed' copy-round.log
    for left in a c; do
        if [[ $left == a ]]; then right=c; else right=a; fi
        rc=0
        PGSERVICEFILE="$copy_file" PGMMS_CONTROL="$controller/1" "$PGMMS" sync \
            --db "@$left" --peer "@$right" >"copy-direct-$left.log" 2>&1 || rc=$?
        [[ $rc == 1 ]]
        grep -q 'on @c failed' "copy-direct-$left.log"
    done
    [[ $(copy_sql "SELECT next_batch=2 AND pgmms.receipts_match()
        AND (SELECT count(*) FROM pgmms.packets)=3 AND (SELECT count(*) FROM pgmms.receipts)=3
        AND (SELECT note FROM public.items WHERE id=50)='copy-only' FROM pgmms.mesh") == t ]]
    [[ ! -e $base/retirement && ! -e $base/g1/maintenance && ! -e $base/g2 ]]
    sha256sum -c --status group.sha
}
check_copy
assert_same '1=a,2=b,3=c,4=remove'
echo 'PASS: copied UUID and controller record rejected before sealing or publishing from the alternate database'

if [[ $scenario == clone ]]; then
    # Commit a different value on the original C under the very same key.
    sql c "INSERT INTO public.items VALUES(50,'original')"
    sql a "INSERT INTO public.items VALUES(51,'a-next')"
    sql b "INSERT INTO public.items VALUES(52,'b-next')"
    report=$(once)
    [[ $(grep -o '"path":"pgactive"' <<<"$report" | wc -l) == 6 ]]
    check_copy
    idle=$(once)
    [[ $(grep -o '"transactions":0' <<<"$idle" | wc -l) == 6 ]]
    assert_same '1=a,2=b,3=c,4=remove,50=original,51=a-next,52=b-next'
    same=''
    for n in a b c; do
        "$PGMMS" status --db "@$n" >/dev/null
        stamp=$(sql "$n" "SELECT pgmms.digest(jsonb_agg(to_jsonb(v) ORDER BY entity_id,row_key)),
            (SELECT pgmms.digest(jsonb_agg(to_jsonb(p) ORDER BY origin,batch)) FROM pgmms.packets p),
            (SELECT pgmms.digest(jsonb_agg(to_jsonb(r) ORDER BY origin,batch)) FROM pgmms.receipts r)
            FROM pgmms.versions v HAVING count(*)=7 AND (SELECT count(*) FROM pgmms.packets)=6
            AND (SELECT count(*) FROM pgmms.receipts)=6 AND pgmms.ledger_ok()")
        [[ -n $stamp && ( -z $same || $stamp == "$same" ) ]]
        same=$stamp
    done
    sha256sum -c --status group.sha
    echo "PASS T05: original C resumed all six paths, 7 versions, 6 packets and 6 receipts agree $same"
fi
