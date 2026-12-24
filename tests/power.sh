#!/usr/bin/env bash
# Run on A with three fresh PG18 services. The external lab operator controls
# only the dedicated test machine C. No VM or service action is performed here.
set -Eeuo pipefail
trap 'echo "power test failed line=$LINENO" >&2' ERR
umask 077
export LC_ALL=C TZ=UTC PGCONNECT_TIMEOUT=3
repeat=false
if [[ $# == 2 && $2 == --repeat ]]; then repeat=true; fi
[[ $# == 1 || $repeat == true ]]
[[ $1 == --lab && $EUID != 0 && ${CASE_DATABASE:-} =~ ^pgmms_power_[a-z0-9]{1,16}$ ]]
[[ -O . && $(stat -c %a .) == 700 && $PGMMS == /* && -x $PGMMS ]]
[[ $PGSERVICEFILE == /* && -r $PGSERVICEFILE && $PGPASSFILE == /* && -r $PGPASSFILE ]]
[[ -z ${PGHOSTADDR:-} && -z ${PGSERVICE:-} && -z ${PGMMS_BASELINE:-} ]]
test_dir=$(cd "$(dirname "$0")" && pwd -P)
source "$test_dir/check-routes.sh"
for f in before armed{,-again}{,.tmp,.proof,.proof.tmp} offline{,-again} rounds.jsonl; do
    [[ ! -e $f && ! -L $f ]]
done
if $repeat; then
    # Never put the filler on the controller's root or data filesystem.
    [[ ${POWER_VOLUME:-} == /* && $(realpath -e "$POWER_VOLUME") == "$POWER_VOLUME" ]]
    mountpoint -q "$POWER_VOLUME"
    [[ $(stat -fc '%T %S %b' "$POWER_VOLUME") == 'tmpfs 4096 4096' && -z $(ls -A "$POWER_VOLUME") ]]
    [[ $(stat -c %d "$POWER_VOLUME") != "$(stat -c %d .)" ]]
    scratch=$(mktemp -d "$POWER_VOLUME/pgmms.XXXXXXXX")
    export PGMMS_ARCHIVE="$scratch/vault"
else
    export PGMMS_ARCHIVE="$PWD/vault"
fi
mkdir -m700 "$PGMMS_ARCHIVE"
sql(){ psql -XqAtw -v ON_ERROR_STOP=1 -d "service=$1" -c "$2"; }
seen=' '
for n in a b c; do
    id=$(sql "$n" "SELECT system_identifier FROM pg_control_system()
        WHERE current_database()='$CASE_DATABASE' AND current_setting('server_version_num')::int/10000=18
          AND current_setting('fsync')='on' AND current_setting('synchronous_commit')='on'
          AND current_setting('full_page_writes')='on' AND current_setting('data_checksums')='on'
          AND to_regnamespace('pgmms') IS NULL AND NOT EXISTS(
              SELECT FROM pg_class WHERE relnamespace='public'::regnamespace AND relkind IN ('r','p','v','m','f','S'))")
    [[ $id =~ ^[0-9]+$ && $seen != *" $id "* ]]
    seen+="$id "
done
c_id=$id
sql a 'CREATE TABLE items(id integer PRIMARY KEY,qty integer,note text)'
"$PGMMS" init --db @a --node A --table public.items >/dev/null
"$PGMMS" invite --db @a | "$PGMMS" join --db @b --node B --from @a >/dev/null
"$PGMMS" invite --db @a | "$PGMMS" join --db @c --node C --from @a >/dev/null
sql a "INSERT INTO items VALUES (1,0,'old'),(2,0,'lock'),(3,0,'remove')"
"$PGMMS" run --once --peers @a,@b,@c >seed.json
identity(){
    for n in a b c; do
        sql "$n" 'SELECT system_identifier,node_id,group_id,pgmms.transfer_digest()
            FROM pg_control_system(),pgmms.node,pgmms.mesh'
    done
}
identity >before
startup=$(sql c 'SELECT pg_postmaster_start_time()')
sql a "BEGIN; UPDATE items SET note='merged' WHERE id=1; UPDATE items SET qty=9 WHERE id=2;
    INSERT INTO items VALUES (4,4,'packet'); COMMIT"
# With a dedicated small mount, force both failures before starting the
# continuous worker. A has committed. B and C must not acknowledge it yet.
pressure(){
    local reason=$1 n rc=0
    "$PGMMS" run --once --peers @a,@b,@c >"$reason.json" 2>"$reason.err" || rc=$?
    [[ $rc == 1 ]]
    [[ $(psql -XqAtw -v ON_ERROR_STOP=1 -d service=a -v report="$(<"$reason.json")" -v why="$reason" <<'SQL'
SELECT count(*)=2 AND count(DISTINCT pair->>'right')=2
  AND bool_and((pair->>'state'='retry' AND pair->>'reason'=:'why') IS TRUE)
FROM jsonb_array_elements(:'report'::jsonb) AS r(pair)
WHERE pair->>'left'='@a' AND pair->>'right' IN ('@b','@c');
SQL
) == t ]]
    for n in b c; do
        [[ $(sql "$n" "SELECT array_agg(id ORDER BY id)=ARRAY[1,2,3] AND bool_and(qty=0)
            AND (SELECT count(*) FROM pgmms.packets)=1 AND (SELECT count(*) FROM pgmms.receipts)=1
            AND pgmms.receipts_match() FROM items") == t ]]
    done
    [[ $(sql a "SELECT count(*)=4 AND (SELECT count(*) FROM pgmms.outbox)=6
        AND count(*) FILTER (WHERE (id=1 AND note='merged') OR (id=2 AND qty=9) OR id=4)=3 FROM items") == t ]]
    [[ $(find "$PGMMS_ARCHIVE" -type f |wc -l) == 1 ]]
    sha256sum -c --status seed.sha
}
sealed=''
if $repeat; then
    sha256sum "$PGMMS_ARCHIVE"/*.pgmms >seed.sha
    chmod 500 "$PGMMS_ARCHIVE"
    [[ ! -w $PGMMS_ARCHIVE ]]
    pressure archive-unavailable
    chmod 700 "$PGMMS_ARCHIVE"
    dd if=/dev/zero of="$scratch/fill" bs=1K count=15600 status=none
    rc=0
    "$PGMMS" archive --space >space.json || rc=$?
    [[ $rc == 1 ]]
    [[ $(psql -XqAtw -v ON_ERROR_STOP=1 -d service=a -v space="$(<space.json)" <<'SQL'
SELECT :'space'::jsonb @> '{"level":"protected","used_percent":95,"total_bytes":16777216}';
SQL
) == t ]]
    pressure archive-space
    sealed=$(sql a "SELECT digest FROM pgmms.packets WHERE origin=(SELECT node_id FROM pgmms.node) AND batch=2")
    [[ $sealed =~ ^[0-9a-f]{64}$ ]]
    rm -- "$scratch/fill"
    "$PGMMS" archive --space >released.json
    grep -Fq '"level":"ok"' released.json
    echo "PASS T11: read-only archive and 95% block pressure stopped both deliveries, sealed=$sealed"
fi
sql c "BEGIN; UPDATE items SET qty=7 WHERE id=1; DELETE FROM items WHERE id=3;
    INSERT INTO items VALUES (5,5,'committed'); COMMIT"
[[ $(sql c "SELECT xmax='0'::xid AND qty=7 AND note='old' FROM items WHERE id=1") == t ]]

pending=$(sql c "SELECT min(txid::text),array_agg(event_id ORDER BY event_id) FROM pgmms.outbox
    HAVING count(DISTINCT txid)=1 AND string_agg(op,',' ORDER BY event_id)='UPDATE,DELETE,INSERT'")
[[ -n $pending ]]
# A disposable, deferred trigger checks the effects inside the transaction.
# The probe records each planned interruption outside the receive transaction.
psql -XqAtw -v ON_ERROR_STOP=1 -v repeat="$repeat" -v sealed="$sealed" -d service=c <<'SQL'
CREATE SCHEMA power_probe;
CREATE TABLE power_probe.first_boot AS
    SELECT pg_postmaster_start_time() AS started, :'repeat'::boolean AS twice,
           NULL::timestamptz AS replay_boot, :'sealed'::text AS expected, origin AS sender
    FROM pgmms.packets WHERE batch=1;
CREATE FUNCTION power_probe.at_commit() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE
    probe power_probe.first_boot%ROWTYPE;
BEGIN
    SELECT * INTO STRICT probe FROM power_probe.first_boot;
    IF NEW.origin<>probe.sender THEN RETURN NULL; END IF;
    IF probe.twice AND NEW.digest IS DISTINCT FROM probe.expected THEN
        RAISE EXCEPTION 'different packet on retry';
    END IF;
    IF (SELECT count(*) FROM public.items WHERE
           (id=1 AND note='merged' AND qty=7) OR (id=2 AND qty=9)
           OR (id=4 AND note='packet')) <> 3 OR NOT EXISTS(
         SELECT FROM pgmms.receipts WHERE origin=NEW.origin AND batch=NEW.batch
           AND digest=NEW.digest AND state='applied') THEN
        RAISE EXCEPTION 'incomplete pre-commit state';
    END IF;
    IF pg_postmaster_start_time()=probe.started THEN
        RAISE LOG 'power probe verified initial pre-commit state';
    ELSIF probe.twice AND (probe.replay_boot IS NULL OR probe.replay_boot=pg_postmaster_start_time()) THEN
        RAISE LOG 'power probe verified retry before second interruption';
    ELSE
        RAISE LOG 'power probe verified replay after restart';
        RETURN NULL;
    END IF;
    -- Only a receiver that passed the checks above can hold this probe lock.
    IF NOT pg_try_advisory_xact_lock(1118,2) THEN RAISE EXCEPTION 'probe in use'; END IF;
    PERFORM pg_sleep(150);
    RAISE EXCEPTION 'missed power cut';
END $$;
CREATE CONSTRAINT TRIGGER power_probe_pause AFTER UPDATE ON pgmms.packets
    DEFERRABLE INITIALLY DEFERRED FOR EACH ROW
    WHEN (OLD.state='waiting' AND NEW.state='applied' AND NEW.batch=2)
    EXECUTE FUNCTION power_probe.at_commit();
SQL
owns(){
    local pid comm state parent rest
    [[ -r /proc/$worker/stat ]] || return 1
    read -r pid comm state parent rest <"/proc/$worker/stat" || return 1
    [[ $pid == "$worker" && $parent == "$$" && $state != Z ]]
}
cleanup(){
    if owns; then kill -TERM "$worker" || true; fi
    wait "$worker" || true
}
PGAPPNAME=power-sync "$PGMMS" run --peers @a,@b,@c --interval 1s >rounds.jsonl 2>worker.log &
worker=$!
trap cleanup EXIT
guard(){ owns && (( SECONDS < deadline )) || exit 1; sleep 1; }
blocked(){
    sql c "SELECT count(*)=1 FROM pg_stat_activity WHERE datname=current_database()
        AND application_name='power-sync' AND state='active' AND backend_xid IS NOT NULL
        AND wait_event='PgSleep'
        AND (SELECT xmax<>'0'::xid AND qty=7 AND note='old' FROM items WHERE id=1)
        AND (SELECT qty=0 FROM items WHERE id=2)
        AND (SELECT qty=5 AND note='committed' FROM items WHERE id=5)
        AND NOT EXISTS(SELECT FROM items WHERE id IN (3,4,7))
        AND NOT EXISTS(SELECT FROM pgmms.receipts r, power_probe.first_boot f
                       WHERE r.origin=f.sender AND r.batch=2)
        AND (SELECT count(*)=3 FROM pgmms.outbox)"
}
# Publishing either signal requires a live, paused transaction after a
# checkpoint. The external operator verifies the target again before acting.
arm(){
    local signal=$1 proof
    sql c 'CHECKPOINT'
    proof=$(bash "$test_dir/power-gate.sh" --observe "$signal")
    [[ $proof =~ ^[0-9a-f]{64}$ ]]
    mark=$(wc -l <rounds.jsonl)
    echo "$proof" >"$signal.proof.tmp"
    mv "$signal.proof.tmp" "$signal.proof"
    echo "$c_id" >"$signal.tmp"
    mv "$signal.tmp" "$signal"
}
wait_down(){
    local rc=0
    deadline=$((SECONDS+210))
    until awk -v from="$mark" 'NR>from && /"right":"@c","state":"retry","reason":"connection"/ {found=1}
        END {exit !found}' rounds.jsonl; do guard; done
    pg_isready -q -d service=c -t 2 || rc=$?
    [[ $rc == 2 ]]
}
wait_up(){
    deadline=$((SECONDS+1000))
    until pg_isready -q -d service=c -t 2; do guard; done
    returned=$SECONDS
    boot=$(sql c 'SELECT pg_postmaster_start_time()')
    [[ $boot != "$startup" && $(sql c 'SELECT system_identifier FROM pg_control_system()') == "$c_id" ]]
}
deadline=$((SECONDS+90))
until [[ $(blocked) == t ]]; do guard; done
[[ $(sql c 'SELECT array_agg(id ORDER BY id)=ARRAY[1,2,5] AND (SELECT count(*) FROM pgmms.packets)=1 FROM items') == t ]]
sha256sum "$PGMMS_ARCHIVE"/*.pgmms >before.sha
[[ $(wc -l <before.sha) == 2 ]]
if $repeat; then
    sha256sum -c --status seed.sha
    grep -Fq "$sealed  $PGMMS_ARCHIVE/$sealed.pgmms" before.sha
fi
arm armed
echo 'PASS: applied three changes inside the uncommitted transaction, checkpoint completed, two durable archives'
wait_down
sql a "INSERT INTO items VALUES(7,7,'A')"
sql b "INSERT INTO items VALUES(8,8,'B')"
for n in a b; do
    until [[ $(sql "$n" 'SELECT array_agg(id ORDER BY id) FROM items') == '{1,2,3,4,7,8}' ]]; do guard; done
done
echo 'PASS: A and B continued to write and synchronize during the outage'
touch offline
wait_up
qty=8
extra=0
if $repeat; then
    # B may deliver its independent insert before A gets its next turn.
    # Only A's second transaction and its receipt must still be invisible.
    until [[ $(blocked) == t ]]; do guard; done
    retry_boot=$boot
    [[ $(sql c "UPDATE power_probe.first_boot SET replay_boot=pg_postmaster_start_time()
        WHERE replay_boot IS NULL AND started<>pg_postmaster_start_time() RETURNING replay_boot") == "$retry_boot" ]]
    sha256sum -c --status before.sha
    arm armed-again
    echo 'PASS T11: recovery paused on the original packet, no partial data or receipt visible'
    wait_down
    sql b "UPDATE items SET qty=18 WHERE id=8"
    until [[ $(sql a 'SELECT qty FROM items WHERE id=8') == 18 ]]; do guard; done
    sha256sum -c --status before.sha
    echo 'PASS T11: second outage confirmed, new B update reached A before C restarted'
    touch offline-again
    wait_up
    [[ $boot != "$retry_boot" ]]
    qty=18
    extra=1
fi
verify(){
    local n proof ref='' expected=$1 packets=$2 events=$3
    for n in a b c; do
        proof=$(sql "$n" "SELECT pgmms.digest(jsonb_agg(to_jsonb(i) ORDER BY id)),
            (SELECT pgmms.digest(jsonb_agg(to_jsonb(v) ORDER BY entity_id,row_key)) FROM pgmms.versions v),
            (SELECT pgmms.digest(jsonb_agg(to_jsonb(p) ORDER BY origin,batch)) FROM pgmms.packets p),
            (SELECT pgmms.digest(jsonb_agg(to_jsonb(r) ORDER BY origin,batch)) FROM pgmms.receipts r)
            FROM items i HAVING count(*)=$expected AND count(*) FILTER (WHERE
                (id=1 AND qty=7 AND note='merged') OR (id=2 AND qty=9 AND note='lock')
                OR (id=4 AND qty=4 AND note='packet') OR (id=5 AND qty=5 AND note='committed')
                OR (id=7 AND qty=7 AND note='A') OR (id=8 AND qty=$qty AND note='B')
                OR (id=9 AND qty=9 AND note='after'))=$expected
            AND count(*) FILTER (WHERE id IN (3,6))=0
            AND (SELECT count(*)=1 AND bool_and(row_key=jsonb_build_object('id',3)) FROM pgmms.versions WHERE deleted)
            AND (SELECT count(*)=$packets AND bool_and(state='applied' AND digest=pgmms.digest(body))
                 AND sum(jsonb_array_length(body->'events'))=$events FROM pgmms.packets)
            AND (SELECT count(*) FROM pgmms.receipts)=$packets
            AND pgmms.receipts_match() AND pgmms.ledger_ok()")
        [[ -n $proof && ( -z $ref || $ref == "$proof" ) ]]
        ref=$proof
        [[ $(sql "$n" "SELECT tx,event_ids FROM pgmms.receipts r JOIN pgmms.members m ON m.member_id=r.origin
            WHERE m.label='C' AND r.batch=1 AND r.state='applied'") == "$pending" ]]
        "$PGMMS" status --db "@$n" >/dev/null
        PGOPTIONS='-c default_transaction_read_only=on' "$PGMMS" archive --verify --db "@$n" >"verify-$n-$packets.json"
        [[ $(psql -XqAtw -d "service=$n" -v ON_ERROR_STOP=1 -v packets="$packets" \
            -v report="$(<"verify-$n-$packets.json")" <<'SQL'
SELECT :'report'::jsonb @> jsonb_build_object('ok',true,'history_ok',true,'unsealed',false,
    'receipts',:'packets'::int,'verified',:'packets'::int,'missing_files',0,'invalid_files',0,
    'missing_packets',0,'invalid_packets',0);
SQL
) == t ]]
    done
    echo "PASS T11: read-only archive verification on three writers packets=$packets"
    [[ $(sql c 'SELECT count(*) FROM pgmms.outbox') == "$((expected-3))" ]]
    identity >after
    cmp before after
    sha256sum -c --status before.sha
    [[ $(find "$PGMMS_ARCHIVE" -type f | wc -l) == "$packets" ]]
    sql a "SELECT digest||'  '||digest||'.pgmms' FROM pgmms.packets ORDER BY digest" >"archive-$packets.sha"
    (cd "$PGMMS_ARCHIVE" && sha256sum -c --status -) <"archive-$packets.sha"
    echo "PASS T11: matched C's original transaction and event order, $packets verified archives"
    echo "PASS: rows=$expected packets=$packets events=$events unchanged identities, equal data/version/packet/receipt digests $ref"
}
idle(){
    local mark report duplicate
    mark=$(wc -l <rounds.jsonl)
    until report=$(awk -v from="$mark" 'NR>from && gsub(/"state":"ok"/,"&")==3 &&
        gsub(/"transactions":0/,"&")==6 {print;ok=1;exit} END {exit !ok}' rounds.jsonl); do guard; done
    [[ $(routes "$report" 0) == t ]]
    duplicate=$(psql -XqAtw -v ON_ERROR_STOP=1 -d service=a -v report="$report" <<'SQL'
SELECT jsonb_set(:'report'::jsonb,'{0,result,links,1}',:'report'::jsonb#>'{0,result,links,0}');
SQL
)
    [[ $(routes "$duplicate" 0) == f ]]
    echo 'PASS T11: six distinct idle directions, duplicate direction rejected'
}
idle
verify 6 "$((5+extra))" "$((11+extra))"
echo "PASS: automatic catch-up verified $((SECONDS-returned))s after the final restart probe"
sql c "INSERT INTO items VALUES(9,9,'after')"
for n in a b; do
    until [[ $(sql "$n" "SELECT count(*) FROM items WHERE id=9 AND note='after'") == 1 ]]; do guard; done
done
idle
verify 7 "$((6+extra))" "$((12+extra))"
owns
kill -TERM "$worker"
wait "$worker"
trap - EXIT
sql c 'DROP TRIGGER power_probe_pause ON pgmms.packets;
       DROP FUNCTION power_probe.at_commit();
       DROP TABLE power_probe.first_boot;
       DROP SCHEMA power_probe'
echo 'PASS: uninterrupted worker, post-recovery C write replicated to both peers'
