#!/usr/bin/env bash
# Run on A with three fresh PG18 services. The external lab operator controls
# only the dedicated test machine C. No VM or service action is performed here.
set -Eeuo pipefail
trap 'echo "power test failed line=$LINENO" >&2' ERR
umask 077
export LC_ALL=C TZ=UTC PGCONNECT_TIMEOUT=3
[[ $# == 1 && $1 == --lab && $EUID != 0 && ${CASE_DATABASE:-} =~ ^pgmms_power_[a-z0-9]{1,16}$ ]]
[[ -O . && $(stat -c %a .) == 700 && $PGMMS == /* && -x $PGMMS ]]
[[ $PGSERVICEFILE == /* && -r $PGSERVICEFILE && $PGPASSFILE == /* && -r $PGPASSFILE ]]
[[ -z ${PGHOSTADDR:-} && -z ${PGSERVICE:-} && -z ${PGMMS_BASELINE:-} ]]
[[ ! -e armed && ! -e offline && ! -e rounds.jsonl ]]
export PGMMS_ARCHIVE="$PWD/vault"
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
sql c "BEGIN; UPDATE items SET qty=7 WHERE id=1; DELETE FROM items WHERE id=3;
    INSERT INTO items VALUES (5,5,'committed'); COMMIT"
sql a "BEGIN; UPDATE items SET note='merged' WHERE id=1; UPDATE items SET qty=9 WHERE id=2;
    INSERT INTO items VALUES (4,4,'packet'); COMMIT"
[[ $(sql c "SELECT xmax='0'::xid AND qty=7 AND note='old' FROM items WHERE id=1") == t ]]

# A disposable, deferred trigger checks the effects inside the transaction.
# Pause only on this boot. On recovery the same checks must pass again.
psql -XqAtw -v ON_ERROR_STOP=1 -d service=c <<'SQL'
CREATE SCHEMA power_probe;
CREATE TABLE power_probe.first_boot AS SELECT pg_postmaster_start_time() AS started;
CREATE FUNCTION power_probe.at_commit() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    IF (SELECT count(*) FROM public.items WHERE
           (id=1 AND note='merged' AND qty=7) OR (id=2 AND qty=9)
           OR (id=4 AND note='packet')) <> 3 OR NOT EXISTS(
         SELECT FROM pgmms.receipts WHERE origin=NEW.origin AND batch=NEW.batch
           AND digest=NEW.digest AND state='applied') THEN
        RAISE EXCEPTION 'incomplete pre-commit state';
    END IF;
    IF pg_postmaster_start_time()=(SELECT started FROM power_probe.first_boot) THEN
        RAISE LOG 'power probe verified initial pre-commit state';
        PERFORM pg_sleep(150);
        RAISE EXCEPTION 'missed power cut';
    END IF;
    RAISE LOG 'power probe verified replay after restart';
    RETURN NULL;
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
    sql c "SELECT EXISTS (SELECT FROM pg_stat_activity WHERE datname=current_database()
        AND application_name='power-sync' AND state='active' AND backend_xid IS NOT NULL
        AND wait_event='PgSleep')
        AND (SELECT xmax<>'0'::xid AND qty=7 AND note='old' FROM items WHERE id=1)
        AND (SELECT array_agg(id ORDER BY id)=ARRAY[1,2,5] FROM items)
        AND (SELECT count(*)=3 FROM pgmms.outbox) AND (SELECT count(*)=1 FROM pgmms.packets)"
}
deadline=$((SECONDS+90))
until [[ $(blocked) == t ]]; do guard; done
sha256sum vault/*.pgmms >before.sha
[[ $(wc -l <before.sha) == 2 ]]
sql c 'CHECKPOINT'
[[ $(blocked) == t ]]
echo 'PASS: applied three changes inside the uncommitted transaction, checkpoint completed, two durable archives'
echo "$c_id" >armed

# Wait for evidence of an actual outage. The operator can start C as soon
# as offline exists. No further writes to C are needed to resume delivery.
deadline=$((SECONDS+210))
until grep -q '"reason":"connection"' rounds.jsonl; do guard; done
rc=0
pg_isready -q -d service=c -t 2 || rc=$?
[[ $rc == 2 ]]
sql a "INSERT INTO items VALUES(7,7,'A')"
sql b "INSERT INTO items VALUES(8,8,'B')"
for n in a b; do
    until [[ $(sql "$n" 'SELECT array_agg(id ORDER BY id) FROM items') == '{1,2,3,4,7,8}' ]]; do guard; done
done
echo 'PASS: A and B continued to write and synchronize during the outage'
touch offline
deadline=$((SECONDS+1000))
until pg_isready -q -d service=c -t 2; do guard; done
returned=$SECONDS
[[ $(sql c 'SELECT pg_postmaster_start_time()') != "$startup" ]]
verify(){
    local n proof ref='' expected=$1 packets=$2 events=$3
    for n in a b c; do
        proof=$(sql "$n" "SELECT pgmms.digest(jsonb_agg(to_jsonb(i) ORDER BY id)),
            (SELECT pgmms.digest(jsonb_agg(to_jsonb(v) ORDER BY entity_id,row_key)) FROM pgmms.versions v),
            (SELECT pgmms.digest(jsonb_agg(to_jsonb(p) ORDER BY origin,batch)) FROM pgmms.packets p)
            FROM items i HAVING count(*)=$expected AND count(*) FILTER (WHERE
                (id=1 AND qty=7 AND note='merged') OR (id=2 AND qty=9 AND note='lock')
                OR (id=4 AND qty=4 AND note='packet') OR (id=5 AND qty=5 AND note='committed')
                OR (id=7 AND qty=7 AND note='A') OR (id=8 AND qty=8 AND note='B'))=6
            AND count(*) FILTER (WHERE id IN (3,6))=0
            AND (SELECT count(*) FROM pgmms.versions WHERE deleted)=1
            AND (SELECT count(*)=$packets AND bool_and(state='applied')
                 AND sum(jsonb_array_length(body->'events'))=$events FROM pgmms.packets)
            AND (SELECT count(*) FROM pgmms.receipts)=$packets
            AND pgmms.receipts_match() AND pgmms.ledger_ok()")
        [[ -n $proof && ( -z $ref || $ref == "$proof" ) ]]
        ref=$proof
        "$PGMMS" status --db "@$n" >/dev/null
    done
    [[ $(sql c 'SELECT count(*) FROM pgmms.outbox') == "$((expected-3))" ]]
    identity >after
    cmp before after
    sha256sum -c --status before.sha
    [[ $(find vault -type f -name '*.pgmms' | wc -l) == "$packets" ]]
    echo "PASS: rows=$expected packets=$packets events=$events unchanged identities, equal data/version/packet digests $ref"
}
idle(){
    local mark
    mark=$(wc -l <rounds.jsonl)
    until awk -v from="$mark" 'NR>from && gsub(/"state":"ok"/,"&")==3 &&
        gsub(/"transactions":0/,"&")==6 {ok=1} END {exit !ok}' rounds.jsonl; do guard; done
}
idle
verify 6 5 11
echo "PASS: automatic catch-up verified $((SECONDS-returned))s after first successful probe"
sql c "INSERT INTO items VALUES(9,9,'after')"
for n in a b; do
    until [[ $(sql "$n" "SELECT count(*) FROM items WHERE id=9 AND note='after'") == 1 ]]; do guard; done
done
idle
verify 7 6 12
owns
kill -TERM "$worker"
wait "$worker"
trap - EXIT
sql c 'DROP TRIGGER power_probe_pause ON pgmms.packets;
       DROP FUNCTION power_probe.at_commit();
       DROP TABLE power_probe.first_boot;
       DROP SCHEMA power_probe'
echo 'PASS: uninterrupted worker, post-recovery C write replicated to both peers'
