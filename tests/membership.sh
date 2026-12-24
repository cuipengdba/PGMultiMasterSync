# Sourced from managed.sh only after the guarded three-node setup.
# A real membership change is made only to this disposable test group.
[[ $base == "$root/state" && -O $root && -f $base/control ]]
read -r controller _ <"$base/control"
"$PGMMS" archive --db @c | grep -q '"verified":3'
reject "$PGMMS" sync --db @a --peer @c
PGMMS_CONTROL="$controller/2" reject "$PGMMS" sync --db @a --peer @b
reject "$PGMMS" invite --db @a
reject bash "$manager" once "$root/second"
[[ ! -e $root/second/control ]]
mkdir -m 700 "$root/copy"
cp "$base"/{state,identity,control} "$root/copy/"
reject bash "$manager" once "$root/copy"
[[ ! -e $root/copy/g1 ]]
if ! $lab; then
    verify_rc=0
    PGOPTIONS='-c default_transaction_read_only=on' "$PGMMS" join --verify --db @c --from @a --node C \
        </dev/null >join-verify.out 2>join-verify.err || verify_rc=$?
    [[ $verify_rc == 1 && ! -s join-verify.err && $(cat join-verify.out) == '{"ok":false,"state":"unsupported"}' ]]
    echo 'PASS: join verification declined a controller-bound group'
    sql b "UPDATE pgmms.members SET state='isolated' WHERE label='C'"
    reject once
    [[ $(sql b "SELECT state FROM pgmms.members WHERE label='C'") == isolated ]]
    sql b "UPDATE pgmms.members SET state='active' WHERE label='C'"
    echo 'PASS: an isolated member remained isolated on retry'
fi
if ! $lab || [[ $scenario == clone ]]; then
    source "$test_dir/membership-clone.sh"
fi
echo 'PASS: unmanaged sync, stale epoch, fourth member and competing controller refused'

case $PGMMS_SCENARIO in
    clone) return 0 ;;
    unknown)
        # pgactive records k without an operator reason. Neither a prior
        # outage nor a healthy business UUID authorizes automatic adoption.
        relay 1 17401 "SELECT pgactive.pgactive_detach_nodes(ARRAY['tc'])"
        [[ $(relay 1 17401 "SELECT node_status FROM pgactive.pgactive_nodes WHERE node_name='tc'") == k ]]
        # An unreachable business member would normally allow the two
        # survivors to sync directly. Give each writer a visible pending edit.
        declare -A ids=([a]=52 [b]=53 [c]=51)
        for n in a b c; do sql "$n" "INSERT INTO items VALUES(${ids[$n]},'unknown-$n')"; done
        sha256sum "$base"/{state,identity,control,g1/t{a,b,c}.pgid} vault/*.pgmms >unknown.sha

        # Check the actual unsealed event, receipt and version histories,
        # including the absence of any edits received from the other writers.
        retained(){
            local n stamp
            for n in a b c; do
                stamp=$(sql "$n" "SELECT pgmms.digest(jsonb_build_array(
                    (SELECT jsonb_agg(to_jsonb(i) ORDER BY id) FROM items i),
                    (SELECT jsonb_agg(to_jsonb(e) ORDER BY event_id) FROM pgmms.outbox e),
                    (SELECT jsonb_agg(to_jsonb(v) ORDER BY entity_id,row_key) FROM pgmms.versions v),
                    (SELECT jsonb_agg(to_jsonb(p) ORDER BY origin,batch) FROM pgmms.packets p),
                    (SELECT jsonb_agg(to_jsonb(r) ORDER BY origin,batch) FROM pgmms.receipts r)))
                    FROM pgmms.node,pgmms.mesh,pgmms.controller c
                    WHERE next_batch=2 AND generation=1 AND retirement IS NULL AND endpoint=pgmms.endpoint()
                    AND pgmms.receipts_match() AND pgmms.ledger_ok()
                    AND (SELECT count(*)=3 AND bool_and(state='active') FROM pgmms.members)
                    AND (SELECT count(*)=3 AND bool_and(state='applied') FROM pgmms.packets)
                    AND (SELECT count(*)=3 FROM pgmms.receipts)
                    AND (SELECT count(*)=5 AND bool_or(id=${ids[$n]} AND note='unknown-$n') FROM items)
                    AND (SELECT count(*)=1 AND bool_and(op='INSERT' AND new_row->>'id'='${ids[$n]}')
                         FROM pgmms.outbox e WHERE entity_id IS NOT NULL AND NOT EXISTS
                         (SELECT FROM pgmms.packets p WHERE p.origin=node_id AND p.tx=e.txid::text))")
                [[ $stamp =~ ^[0-9a-f]{64}$ ]]
                echo "$n $stamp"
            done
        }
        retained >before.sha
        check_detached(){
            local phase=$1 rc=0 path=$PATH
            if [[ $phase == unreachable ]]; then path="$root/offline:$PATH"; fi
            PATH="$path" once >"$phase.out" 2>"$phase.err" || rc=$?
            [[ $rc == 1 && ! -s $phase.out ]]
            if ! grep -Fxq 'relay: detached member without maintenance record, synchronization paused' "$phase.err"; then
                echo "unexpected failure reason during $phase" >&2
                grep -Fx 'relay: unverified relay membership or slot state' "$phase.err" >&2 || true
                return 1
            fi
            [[ $(relay 1 17401 "SELECT node_status FROM pgactive.pgactive_nodes WHERE node_name='tc'") == k ]]
            [[ ! -e $base/g1/maintenance && ! -e $base/g1/confirmed && ! -e $base/g2 && ! -e $base/retirement ]]
            [[ $(cat "$base/state") == 'pgmms-v1 active 1' && $(find vault -name '*.pgmms' |wc -l) == 3 ]]
            sha256sum -c --status unknown.sha
            retained >"$phase.sha"
            cmp before.sha "$phase.sha"
            [[ $(business) == "$identity" ]]
            echo "PASS T05: $phase rejected unrecorded detach, three pending writes and generation 1 preserved"
        }
        check_detached initial

        # Route just the controller's check of C to a private empty socket
        # directory. The business server stays up for independent assertions.
        mkdir -m700 offline
        cat >offline/psql <<'SH'
#!/usr/bin/env bash
set -eu
export PATH=${PATH#*:}
if [[ " $* " == *' -d service=c '* ]]; then
    rc=0
    env -i PATH="$PATH" psql -XqAtw -h "$PWD/offline" -d postgres -c 'SELECT 1' || rc=$?
    echo "$rc" >offline/connection
    exit "$rc"
fi
exec psql "$@"
SH
        chmod 700 offline/psql
        check_detached unreachable
        [[ $(cat offline/connection) == 2 ]]
        bash "$manager" stop "$base"
        for n in ta tb tc; do [[ ! -e $base/g1/$n/postmaster.pid ]]; done
        check_detached restarted
        for n in ta tb tc; do [[ -s $base/g1/$n/postmaster.pid ]]; done
        echo 'PASS T05: unexplained k remained isolated on retries, unsent C write retained without publishing'
        ;;
    retire)
        reject bash "$manager" retire "$base" @a
        reject bash "$manager" retire "$base" @outside
        sql c "INSERT INTO items VALUES(51,'last')"
        reject bash "$manager" retire "$base" @c
        [[ ! -e $base/retirement ]]
        once >/dev/null
        mkdir fault
        cat >fault/psql <<'SH'
#!/usr/bin/env bash
export PATH=${PATH#*:}
if [[ $* == *'service=a'* && $* == *'WITH fenced AS'* ]]; then exit 80; fi
exec psql "$@"
SH
        chmod 700 fault/psql
        rc=0
        PATH="$root/fault:$PATH" bash "$manager" retire "$base" @c || rc=$?
        [[ $rc == 80 && -s $base/retirement && $(cat "$base/state") == 'pgmms-v1 active 1' ]]
        read -r verb job _ _ _ index target stamp history extra <"$base/retirement"
        [[ $verb == retire-v2 && $index == 3 && $target == "$(sql c 'SELECT node_id FROM pgmms.node')" ]]
        [[ -n $stamp && $history =~ ^2:[0-9a-f]{64}$ && -z $extra ]]
        sha256sum "$base/retirement" >intent.sha
        reject bash "$manager" verify-retirement "$base"
        [[ $(cat "$base/state") == 'pgmms-v1 active 1' ]]
        [[ $(sql c 'SELECT retirement FROM pgmms.controller') == "$job" ]]
        [[ $(sql a 'SELECT retirement IS NULL FROM pgmms.controller') == t ]]
        once >/dev/null
        [[ $(cat "$base/state") == 'pgmms-v1 retired 1' && ! -e $base/g2 ]]
        for n in a b c; do
            [[ $(sql "$n" "SELECT retirement,generation,state FROM pgmms.controller c,pgmms.members m
                WHERE c.retired_id=m.member_id AND m.label='C'") == "$job|2|retired" ]]
        done
        sha256sum "$base"/{state,identity,control,retirement,g1/t{a,b,c}.{pgid,retired}} >retired.sha
        if ! $lab; then stop c; start c; fi
        check_retired_socket tc 17403
        echo 'PASS T05: restarted retired relay refused its original socket through pg_hba.conf'
        sql c "INSERT INTO items VALUES(52,'local-only')"
        sql a "INSERT INTO items VALUES(53,'survivors')"
        sql b "INSERT INTO items VALUES(54,'peer')"
        report=$(once)
        [[ $(grep -o '"path":"direct"' <<<"$report"|wc -l) == 2 ]]
        for n in a b; do
            [[ $(sql "$n" "SELECT string_agg(id::text,',' ORDER BY id) FROM items") == 1,2,3,4,51,53,54 ]]
        done
        [[ $(sql c "SELECT string_agg(id::text,',' ORDER BY id) FROM items") == 1,2,3,4,51,52 ]]
        for attempt in c/2 a/1; do
            rc=0
            PGMMS_CONTROL="$controller/${attempt#*/}" "$PGMMS" sync --db "@${attempt%/*}" --peer @b \
                >blocked.out 2>blocked.err || rc=$?
            [[ $rc == 1 && ! -s blocked.out ]]
            grep -Fq "hello on @${attempt%/*} failed" blocked.err
        done
        if "$PGMMS" status --db @c >retired.json; then exit 1; fi
        grep -q '"local_state": "retired"' retired.json
        [[ $(sql c "SELECT next_batch FROM pgmms.mesh") == 3 ]]
        # Restore C's pre-retirement packet from a matching
        # receipt on A. This never contacts C or authorizes a new C packet.
        sql a "DELETE FROM pgmms.packets WHERE origin=(SELECT retired_id FROM pgmms.controller) AND batch=1"
        reject bash "$manager" verify-retirement "$base"
        report=$(once)
        grep -q '"restored":1' <<<"$report"
        idle=$(once)
        [[ $(grep -o '"transactions":0' <<<"$idle" |wc -l) == 2 ]]
        same=''
        for n in a b; do
            stamp=$(sql "$n" "SELECT pgmms.digest(jsonb_build_array(
                (SELECT jsonb_agg(to_jsonb(i) ORDER BY id) FROM items i),
                (SELECT jsonb_agg(to_jsonb(v) ORDER BY entity_id,row_key) FROM pgmms.versions v),
                (SELECT jsonb_agg(to_jsonb(p) ORDER BY origin,batch) FROM pgmms.packets p),
                (SELECT jsonb_agg(to_jsonb(r) ORDER BY origin,batch) FROM pgmms.receipts r)))
                FROM pgmms.controller WHERE generation=2 AND retirement='$job'
                AND endpoint=pgmms.endpoint() AND pgmms.receipts_match() AND pgmms.ledger_ok()
                AND (SELECT count(*)=7 FROM pgmms.versions)
                AND (SELECT count(*)=6 AND bool_and(state='applied') FROM pgmms.packets)
                AND (SELECT count(*)=6 FROM pgmms.receipts)")
            [[ $stamp =~ ^[0-9a-f]{64}$ && ( -z $same || $same == "$stamp" ) ]]
            same=$stamp
        done
        [[ $(sql c "SELECT next_batch=3 AND generation=2 AND retirement='$job'
            AND pgmms.receipts_match() AND (SELECT count(*)=4 FROM pgmms.packets)
            AND (SELECT count(*)=1 AND bool_and(new_row->>'id'='52') FROM pgmms.outbox e
                WHERE entity_id IS NOT NULL AND NOT EXISTS
                (SELECT FROM pgmms.packets p WHERE p.origin=node_id AND p.tx=e.txid::text))
            FROM pgmms.node,pgmms.mesh,pgmms.controller") == t ]]
        audit=$(flock "$base" bash "$manager" verify-retirement "$base")
        [[ $audit == '{"ok":true,"survivors":2,"retired_batches":2}' ]]
        sha256sum -c --status intent.sha retired.sha
        echo 'PASS T05: interrupted retirement preserved the original two-batch history proof'
        [[ ! -e $base/g2 && $(business) == "$identity" ]]
        echo "PASS T05: survivors agree on 7 versions, 6 packets and 6 receipts after repair, retired write unsealed $same"
        echo "PASS T05: retirement $job resumed once, retired C fenced, A and B synchronized directly"
        ;;
    *) exit 64 ;;
esac
