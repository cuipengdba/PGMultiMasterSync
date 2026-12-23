#!/usr/bin/env bash
# T11. Only the new, bounded tmpfs mounts in a disposable container may fill.
set -Eeuo pipefail
trap 'echo "storage test failed line=$LINENO caller=${BASH_LINENO[0]:-main}" >&2' ERR
umask 077
[[ $# == 0 && -f /.dockerenv && $(id -un) == postgres && $(ls /sys/class/net) == lo ]] || exit 64
[[ $(stat -fc '%T %S %b' /events) == 'tmpfs 4096 4096' &&
   $(stat -fc '%T %S %b' /wal) == 'tmpfs 4096 16384' &&
   $(stat -fc '%T' /tmp) == tmpfs ]] || exit 64
for volume in /events /wal; do
    [[ ! -L $volume && $(stat -c %d "$volume") != "$(stat -c %d /tmp)" && -z $(ls -A "$volume") ]]
    mkdir -m700 "$volume/case"
done
unset PGHOSTADDR PGSERVICE PGDATA PGOPTIONS PGPORT
root=$(mktemp -d /tmp/storage.XXXXXXXX)
cd "$root"
export PGHOST="$root" PGUSER=postgres PGSERVICEFILE="$root/services" PGCONNECT_TIMEOUT=4
export PGMMS_ARCHIVE="$root/vault" LC_ALL=C TZ=UTC
mkdir -m700 vault /events/case/space
bin=/opt/pgmms
sql(){ psql -XqAtw -v ON_ERROR_STOP=1 -d "service=$1" -c "$2"; }
start(){ pg_ctl -D "$1" -l "$root/$1.log" -t 120 -w start >/dev/null; }
cleanup(){
    local rc=$? n
    trap - EXIT ERR
    set +e
    for n in events wal; do
        if [[ -f /$n/case/fill ]]; then truncate -s 0 "/$n/case/fill"; fi
    done
    for n in b a; do
        if [[ -f $n/postmaster.pid ]]; then pg_ctl -D "$n" -m immediate -w stop >/dev/null || rc=1; fi
        if ((rc)); then grep -E 'PANIC|ERROR|FATAL|No space left' "$n.log" | cut -c1-150 | tail -5; fi
    done
    exit "$rc"
}
trap cleanup EXIT
fill(){
    local volume=$1 blocks
    [[ $volume == /events || $volume == /wal ]]
    blocks=$(stat -fc %a "$volume")
    ((blocks > 0 && blocks <= 16384))
    dd if=/dev/zero of="$volume/case/fill" bs=4096 count="$blocks" status=none
    [[ $(stat -fc %a "$volume") == 0 ]]
}
port=17541
for n in a b; do
    extra=()
    if [[ $n == b ]]; then extra=(--waldir=/wal/case/log --wal-segsize=1); fi
    initdb -D "$n" --no-locale -E UTF8 --auth-local=peer --auth-host=reject --data-checksums "${extra[@]}" >/dev/null
    printf "listen_addresses=''\nunix_socket_directories='%s'\nport=%s\nshared_buffers='24MB'\n" "$root" "$port" >>"$n/postgresql.conf"
    if [[ $n == b ]]; then
        # Keep the failed postmaster down until space is available again.
        printf 'wal_recycle=off\nrestart_after_crash=off\nmin_wal_size=2MB\nmax_wal_size=48MB\n' >>b/postgresql.conf
    fi
    printf '[%s]\nhost=%s\nport=%s\ndbname=postgres\n' "$n" "$root" "$port" >>services
    start "$n"
    [[ $(sql "$n" "SELECT current_setting('fsync')='on' AND current_setting('synchronous_commit')='on'
        AND current_setting('data_checksums')='on' AND current_setting('full_page_writes')='on'") == t ]]
    port=$((port+1))
done
[[ $(readlink -f b/pg_wal) == /wal/case/log ]]
sql a 'CREATE TABLE items(id int PRIMARY KEY, note text)'
"$bin" init --db @a --node A --table public.items >/dev/null
"$bin" invite --db @a | "$bin" join --db @b --node B --from @a >/dev/null
identity(){
    local n
    for n in a b; do
        sql "$n" 'SELECT system_identifier,node_id,group_id,pgmms.transfer_digest()
                    FROM pg_control_system(),pgmms.node,pgmms.mesh'
    done
}
identity >before
# The business heap still has room. Only the capture table cannot extend.
sql a "CREATE TABLESPACE event_space LOCATION '/events/case/space'"
sql a 'ALTER TABLE pgmms.outbox SET TABLESPACE event_space'
outbox=$(sql a "SELECT pg_relation_filepath('pgmms.outbox')")
[[ $outbox == pg_tblspc/* ]]
fill /events
rc=0
sql a "INSERT INTO items VALUES(1,'aborted')" >write.out 2>write.err || rc=$?
[[ $rc != 0 ]]
grep -Fq "$outbox" write.err
grep -q 'No space left on device' write.err
[[ $(sql a 'SELECT NOT EXISTS(SELECT FROM items) AND NOT EXISTS(SELECT FROM pgmms.outbox)
    AND NOT EXISTS(SELECT FROM pgmms.versions) AND NOT EXISTS(SELECT FROM pgmms.packets)') == t ]]
truncate -s 0 /events/case/fill
sql a "INSERT INTO items VALUES(1,'seed'),(2,'remove')"
"$bin" sync --db @a --peer @b >first.json
sha256sum vault/*.pgmms >first.sha
[[ $(wc -l <first.sha) == 1 ]]
echo 'PASS T11: full outbox tablespace rolled back the business write, same key committed after space returned'

# More than a WAL segment of incompressible data in a single transaction.
sql a "BEGIN; UPDATE items SET note='changed' WHERE id=1; DELETE FROM items WHERE id=2;
    INSERT INTO items SELECT 3,string_agg(md5(i::text),'' ORDER BY i) FROM generate_series(1,65536) i; COMMIT"
# initdb can leave several preallocated segments. Consume them with test
# writes and ordinary switches. Never remove or truncate any WAL file.
sql b 'CREATE SCHEMA cut; CREATE TABLE cut.advance(id int)'
sql b CHECKPOINT
for k in {1..64}; do
    sql b "INSERT INTO cut.advance VALUES($k)"
    ahead=$(sql b "SELECT count(*) FROM pg_ls_waldir() WHERE name ~ '^[A-F0-9]{24}$'
        AND name > pg_walfile_name(pg_current_wal_insert_lsn())")
    if [[ $ahead == 0 ]]; then break; fi
    sql b 'SELECT pg_switch_wal()' >/dev/null
done
[[ $ahead == 0 ]]
echo "WAL prepared after $((k-1)) switches, no preallocated future segment"
fill /wal
rc=0
"$bin" sync --db @a --peer @b >full.json 2>full.err || rc=$?
[[ $rc == 1 ]]
grep -Eq 'PANIC:.*pg_wal/.*No space left on device' b.log
sha256sum -c --status first.sha
sha256sum vault/*.pgmms >sealed.sha
[[ $(wc -l <sealed.sha) == 2 ]]
[[ $(sql a 'SELECT count(*)=5 AND (SELECT count(*) FROM pgmms.packets)=2 FROM pgmms.outbox') == t ]]
truncate -s 0 /wal/case/fill
for k in {1..300}; do
    if [[ ! -e b/postmaster.pid ]]; then break; fi
    sleep .1
done
[[ ! -e b/postmaster.pid ]]
prior(){
    [[ $(sql b "SELECT string_agg(id::text||'='||note,',' ORDER BY id)='1=seed,2=remove'
        AND (SELECT count(*)=1 FROM pgmms.packets) AND (SELECT count(*)=1 FROM pgmms.receipts)
        AND (SELECT count(*)=2 FROM pgmms.versions) AND pgmms.receipts_match() FROM items") == t ]]
    sha256sum -c --status sealed.sha
}
start b
grep -q 'automatic recovery in progress' b.log
prior
echo 'PASS T11: receiver WAL ENOSPC caused PANIC, no partial application or receipt, both original archives intact'

# Interrupt the retry after all effects and the receipt exist inside its
# transaction. Another session must still see only the previous commit.
psql -XqAtw -v ON_ERROR_STOP=1 -d service=b <<'SQL'
CREATE TABLE cut.boot AS SELECT pg_postmaster_start_time() AS started;
CREATE FUNCTION cut.pause() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    IF (SELECT count(*) FROM public.items WHERE id=1 AND note='changed'
        OR id=3 AND length(note)=2097152)<>2 OR EXISTS(SELECT FROM public.items WHERE id=2)
        OR NOT EXISTS(SELECT FROM pgmms.receipts WHERE origin=NEW.origin AND batch=NEW.batch
            AND digest=NEW.digest AND state='applied') THEN
        RAISE EXCEPTION 'incomplete retry';
    END IF;
    IF pg_postmaster_start_time()=(SELECT started FROM cut.boot) THEN
        RAISE LOG 'storage retry paused';
        PERFORM pg_sleep(120);
        RAISE EXCEPTION 'missed interruption';
    END IF;
    RAISE LOG 'storage retry complete';
    RETURN NULL;
END $$;
CREATE CONSTRAINT TRIGGER storage_retry AFTER UPDATE ON pgmms.packets
    DEFERRABLE INITIALLY DEFERRED FOR EACH ROW
    WHEN (OLD.state='waiting' AND NEW.state='applied' AND NEW.batch=2)
    EXECUTE FUNCTION cut.pause();
SQL
"$bin" sync --db @a --peer @b >retry.json 2>retry.err &
worker=$!
for k in {1..300}; do
    if grep -q 'storage retry paused' b.log; then break; fi
    kill -0 "$worker"
    sleep .2
done
grep -q 'storage retry paused' b.log
sql b CHECKPOINT
prior
pg_ctl -D b -m immediate -w stop >/dev/null
rc=0
wait "$worker" || rc=$?
[[ $rc == 1 ]]
start b
[[ $(grep -c 'automatic recovery in progress' b.log) == 2 ]]
prior
"$bin" sync --db @a --peer @b >final.json
grep -q 'storage retry complete' b.log
idle=$("$bin" sync --db @a --peer @b)
[[ $(grep -o '"transactions":0' <<<"$idle" | wc -l) == 2 ]]
sha256sum -c --status sealed.sha
[[ $(find vault -type f | wc -l) == 2 ]]
identity >after
cmp before after
same=''
for n in a b; do
    "$bin" status --db "@$n" >/dev/null
    proof=$(sql "$n" "SELECT pgmms.digest(jsonb_agg(to_jsonb(i) ORDER BY id)),
        (SELECT pgmms.digest(jsonb_agg(to_jsonb(v) ORDER BY entity_id,row_key)) FROM pgmms.versions v),
        (SELECT pgmms.digest(jsonb_agg(to_jsonb(p) ORDER BY origin,batch)) FROM pgmms.packets p),
        (SELECT pgmms.digest(jsonb_agg(to_jsonb(r) ORDER BY origin,batch)) FROM pgmms.receipts r)
        FROM items i HAVING count(*)=2 AND bool_and((id=1 AND note='changed') OR (id=3 AND length(note)=2097152))
        AND (SELECT count(*)=3 AND count(*) FILTER(WHERE deleted)=1 FROM pgmms.versions)
        AND (SELECT count(*)=2 AND bool_and(state='applied') FROM pgmms.packets)
        AND (SELECT count(*)=2 FROM pgmms.receipts) AND pgmms.ledger_ok() AND pgmms.receipts_match()")
    [[ -n $proof && ( -z $same || $proof == "$same" ) ]]
    same=$proof
done
for n in a b; do
    pg_ctl -D "$n" -m fast -w stop >/dev/null
    pg_checksums --check -D "$n" >"$n.checksums"
    grep -E 'Blocks scanned|Bad checksums' "$n.checksums"
done
echo "PASS T11: interrupted retry recovered, 2 rows, 3 versions, 2 packets and 2 receipts agree $same"
