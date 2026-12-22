#!/usr/bin/env bash
# Three independent clusters. No host network, passwords or business data.
set -euo pipefail
umask 077
[[ -f /.dockerenv && $(id -un) == postgres && $(ls /sys/class/net) == lo ]] || exit 64
bin=${PGMMS:-/opt/pgmms}
tests=$(cd "$(dirname "$0")" && pwd)
root=$(mktemp -d /tmp/mesh.XXXXXX)
cd "$root"
export PGUSER=postgres PGHOST="$root" PGPORT=15441 PGSERVICEFILE="$root/services" PGCONNECT_TIMEOUT=3
stop(){
    rc=$?
    trap - EXIT
    set +e
    for n in a b c; do
        if [[ -f "$n/postmaster.pid" ]]; then pg_ctl -D "$n" -m fast -w stop >/dev/null || rc=1; fi
        if ((rc)) && [[ -e "$n.log" ]]; then grep -E 'ERROR|FATAL|DETAIL' "$n.log" | cut -c1-160 | tail -n 8; fi
    done
    exit "$rc"
}
trap stop EXIT
start(){ pg_ctl -D "$1" -l "$root/$1.log" -w start >/dev/null; }
sql(){ local n=$1; shift; psql -X -qAt -v ON_ERROR_STOP=1 -d "service=$n" "$@"; }
check(){ [[ $(sql "$1" -c "$2") == t ]] || { echo "failed on $1: $2"; exit 1; }; }
reject(){ if "$@" >/dev/null 2>&1; then echo 'expected failure'; exit 1; fi; }
port=15441
for n in a b c; do
    initdb -D "$n" --no-locale -E UTF8 --auth-local=trust --auth-host=reject >/dev/null
    printf "listen_addresses=''\nunix_socket_directories='%s'\nport=%s\n" "$root" "$port" >>"$n/postgresql.conf"
    printf '[%s]\nhost=%s\nport=%s\ndbname=shop\n' "$n" "$root" "$port" >> "$PGSERVICEFILE"
    start "$n"
    createdb -p "$port" shop
    port=$((port+1))
done
sql a <<'SQL'
CREATE TABLE items(id bigint PRIMARY KEY, name text, qty integer, price numeric(12,2), payload bytea);
INSERT INTO items VALUES(1,'seed',1,1.23,decode('0000ff','hex'));
CREATE TABLE tags(sku int,warehouse int, note text, PRIMARY KEY(warehouse,sku));
SQL
"$bin" init --db shop --node A --table public.items
"$bin" init --db shop --node A --table public.tags
sql a -c "INSERT INTO items VALUES(2,'before join',2)"
"$bin" invite --db @a > ticket
sql b -c 'CREATE TABLE existing(i int)'
reject "$bin" join --db @b --node B --from @a <ticket
check b "SELECT to_regnamespace('pgmms') IS NULL"
sql b -c 'DROP TABLE existing'
"$bin" join --db @b --node B --from @a <ticket
reject "$bin" join --db @c --node C --from @a <ticket
check b "SELECT count(*)=2 AND min(price)=1.23 AND max(encode(payload,'hex'))='0000ff' FROM items"
check b 'SELECT count(*)=0 FROM pgmms.outbox'
echo 'PASS: atomic bootstrap, existing data protected, one-use invitation'
sql b -c "INSERT INTO items VALUES(3,'from b',5); INSERT INTO tags VALUES(3,42,'B')"
sql a -c "INSERT INTO items VALUES(4,'from a',4); UPDATE items SET name=repeat('x',10000) WHERE id=1"
"$bin" sync --db @a --peer @b
# An idle round only needs the two read-only inventories.
mkdir idle
export REAL_PSQL
REAL_PSQL=$(command -v psql)
cat >idle/psql <<'WRAP'
#!/usr/bin/env bash
echo inventory >>idle/calls
export PGOPTIONS='-c default_transaction_read_only=on'
exec "$REAL_PSQL" "$@"
WRAP
chmod 700 idle/psql
PATH="$root/idle:$PATH" "$bin" sync --db @a --peer @b
[[ $(wc -l <idle/calls) == 2 ]]
echo 'PASS: idle exchange needs only two read-only inventories'
check b 'SELECT count(*)=4 AND max(length(name))=10000 FROM items'
check a "SELECT count(*)=1 AND min(note)='B' FROM tags"
check a 'SELECT count(*)=3 FROM pgmms.outbox'
check b 'SELECT count(*)=2 FROM pgmms.outbox'
sql b -c "UPDATE items SET qty=9 WHERE id=2; DELETE FROM items WHERE id=3"
"$bin" sync --db @b --peer @a
check a 'SELECT count(*)=0 FROM items WHERE id=3'
check a 'SELECT qty=9 FROM items WHERE id=2'
echo 'PASS: bidirectional delivery, updates, deletes, composite keys, no echo'
sql a -c "UPDATE items SET name='editA' WHERE id=1"
sql b -c "UPDATE items SET qty=123 WHERE id=1"
# Another worker can seal and deliver after A's snapshot but before B's.
# Keep A's real older reply, then let a second sync finish before returning it.
mkdir racing
cat >racing/psql <<'WRAP'
#!/usr/bin/env bash
set -euo pipefail
export PATH=${PATH#*:}
if [[ ! -e racing/first ]]; then
    "$REAL_PSQL" "$@" >racing/first
    "$RACE_BIN" sync --db @a --peer @b >racing/delivered
    cat racing/first
    exit 0
fi
exec "$REAL_PSQL" "$@"
WRAP
chmod 700 racing/psql
RACE_BIN="$bin" PATH="$root/racing:$PATH" "$bin" sync --db @a --peer @b >racing/result
grep -q '"transactions":1' racing/delivered
[[ $(grep -o '"transactions":0' racing/result |wc -l) == 2 ]]
echo 'PASS: concurrent seal and delivery between inventories verified without duplicate replay'
for n in a b; do check "$n" "SELECT name='editA' AND qty=123 FROM items WHERE id=1"; done
# Lose the acknowledgement after the receiver commits. Replay the exact
# same COPY input against the real target, then retry using the regular CLI.
mkdir fault
cat >fault/psql <<'WRAP'
#!/usr/bin/env bash
set -euo pipefail
cat >incoming.sql
if grep -q 'PERFORM pgmms.drain' incoming.sql; then
    "$REAL_PSQL" "$@" <incoming.sql >/dev/null
    "$REAL_PSQL" "$@" <incoming.sql >/dev/null
    touch ack-lost
    exit 1
fi
exec "$REAL_PSQL" "$@" <incoming.sql
WRAP
chmod 700 fault/psql
sql a -c "INSERT INTO items VALUES(55,'ack',0)"
PATH="$root/fault:$PATH" reject "$bin" sync --db @a --peer @b
test -f ack-lost
check b "SELECT count(*)=1 FROM items WHERE id=55"
"$bin" sync --db @a --peer @b
check b "SELECT count(*)=0 FROM pgmms.packets WHERE state<>'applied'"
echo 'PASS: lost acknowledgement and duplicate delivery'

# Keep the smaller event ID uncommitted through a complete sync round.
mkfifo tx-in
psql -X -qAt -v ON_ERROR_STOP=1 -d service=a <tx-in > tx-out &
writer=$!
exec 4>tx-in
printf "%s\n" "BEGIN; INSERT INTO items VALUES(60,'late',0);" '\! touch ready' >&4
for _ in {1..200}; do [[ -f ready ]] && break; sleep 0.02; done
test -f ready
sql a -c "INSERT INTO items VALUES(61,'early',0)"
"$bin" sync --db @a --peer @b
check b 'SELECT count(*)=1 AND min(id)=61 FROM items WHERE id IN (60,61)'
echo 'COMMIT;' >&4
exec 4>&-
wait "$writer"
"$bin" sync --db @a --peer @b
check b 'SELECT count(*)=2 FROM items WHERE id IN (60,61)'
echo 'PASS: lower event ID committed after a higher one'

# Lose history after issuing a ticket. Only damage this disposable founder.
# Keep a complete copy outside the replication scope for exact restoration.
"$bin" invite --db @a >late-ticket
sql a -c 'CREATE TABLE saved_packets AS TABLE pgmms.packets'
through=$(sql a -c 'SELECT next_batch-1 FROM pgmms.mesh')
((through>1))
for missing in 1 "$through";do
    sql a -c "DELETE FROM pgmms.packets WHERE origin=(SELECT node_id FROM pgmms.node) AND batch=$missing"
    reject "$bin" invite --db @a
    reject "$bin" join --db @c --node C --from @a <late-ticket
    check c "SELECT to_regnamespace('pgmms') IS NULL"
    check a "SELECT next_batch=$through+1 AND (SELECT count(*) FROM pgmms.members)=2
             AND (SELECT count(*) FROM pgmms.invites WHERE redeemed_by IS NULL)=1
             AND NOT EXISTS(SELECT FROM pgmms.packets WHERE origin=(SELECT node_id FROM pgmms.node) AND batch=$missing)
             FROM pgmms.mesh"
    sql a -c "INSERT INTO pgmms.packets SELECT * FROM saved_packets WHERE origin=(SELECT node_id FROM pgmms.node) AND batch=$missing"
done
sql a -c "UPDATE pgmms.packets SET digest='damaged' WHERE origin=(SELECT node_id FROM pgmms.node) AND batch=1"
reject "$bin" join --db @c --node C --from @a <late-ticket
check c "SELECT to_regnamespace('pgmms') IS NULL"
check a "SELECT count(*)=2 FROM pgmms.members"
sql a -c "UPDATE pgmms.packets p SET digest=s.digest FROM saved_packets s WHERE (p.origin,p.batch)=(s.origin,s.batch) AND p.digest='damaged'"
check a "SELECT NOT EXISTS(TABLE saved_packets EXCEPT TABLE pgmms.packets) AND NOT EXISTS(TABLE pgmms.packets EXCEPT TABLE saved_packets)"
sql a -c 'DROP TABLE saved_packets'
"$bin" join --db @c --node C --from @a <late-ticket
echo 'PASS: missing first or last packet and damaged digest blocked bootstrap without consuming the invitation'
history="SELECT jsonb_agg(to_jsonb(v) ORDER BY entity_id,row_key) FROM pgmms.versions v"
[[ $(sql a -c "$history") == "$(sql c -c "$history")" ]]
check c "SELECT bool_or(edits<>'{}') AND bool_or(deleted AND barrier=clock) FROM pgmms.versions"
echo 'PASS: snapshot preserved column edits and tombstone boundaries'
check b 'SELECT count(*)=2 FROM pgmms.members'
"$bin" run --peers @a,@b,@c --once
check b 'SELECT count(*)=3 FROM pgmms.members'
pg_ctl -D c -m fast -w stop >/dev/null
check_offline(){
    local rc=0
    "$bin" "$@" >offline.out 2>offline.err || rc=$?
    [[ $rc == 1 && ! -s offline.out ]]
    [[ $(cat offline.err) == 'database connection failed' ]]
}
check_offline doctor --db @c --table public.items
check_offline init --db @c --node C --table public.items
check_offline status --db @c
echo 'PASS: doctor, init and status hide connection details when a service is offline'
sql a -c "INSERT INTO items SELECT i,'origin a',1 FROM generate_series(10000,14999) i"
sql b -c "INSERT INTO items SELECT i,'origin b',2 FROM generate_series(15000,19999) i"
rc=0
"$bin" run --peers @a,@b,@c --once >offline.json 2>offline.err || rc=$?
[[ $rc == 1 && ! -s offline.err ]]
[[ $(grep -o '"reason":"connection"' offline.json | wc -l) == 2 ]]
if grep -Fq -e "$root" -e 'retry_after_ms' offline.json; then exit 1; fi
echo 'PASS: one-shot run reports two connection failures without local paths or deferral'
check a 'SELECT count(*)=10000 FROM items WHERE id>=10000'
"$bin" run --peers @a,@b,@c --interval 1s >run.log 2>&1 &
worker=$!
for _ in {1..120}; do grep -q '"retry"' run.log && break; sleep 1; done
grep -q '"retry"' run.log
start c
for _ in {1..180}; do
    [[ $(sql c -c 'SELECT count(*) FROM items WHERE id>=10000') == 10000 ]] && break
    kill -0 "$worker"
    sleep 1
done
kill -TERM "$worker"
wait "$worker"
"$bin" run --peers @a,@b,@c --once
sig='SELECT md5(string_agg(to_jsonb(i)::text,chr(10) ORDER BY id)) FROM items i'
for n in a b c; do
    check "$n" 'SELECT count(*)=10000 FROM items WHERE id>=10000'
    check "$n" "SELECT count(*)=3 FROM pgmms.members"
    [[ $(sql "$n" -c "$sig") == "$(sql a -c "$sig")" ]]
done
echo 'PASS: independent three-node stop/restart with 10,000 rows and matching digests'
# Damage only this disposable copy, while the sender has no new writes.
origin=$(sql a -c 'SELECT node_id FROM pgmms.node')
sql c -c "UPDATE pgmms.members SET state='isolated' WHERE member_id='$origin'"
reject "$bin" sync --db @a --peer @c
sql c -c "UPDATE pgmms.members SET state='active' WHERE member_id='$origin'"
sql c -c "UPDATE pgmms.packets SET batch=batch+1000 WHERE origin='$origin' AND batch=1"
check c "SELECT count(*)=1 FROM pgmms.packets WHERE origin='$origin' AND batch=1001"
reject "$bin" sync --db @a --peer @c
sql c -c "UPDATE pgmms.packets SET batch=1 WHERE origin='$origin' AND batch=1001"
"$bin" sync --db @a --peer @c
echo 'PASS: gaps in retained packet history fail closed'
sql a -c "INSERT INTO tags VALUES(4,42,'rollback'); UPDATE items SET qty=88 WHERE id=1"
sql b -c "UPDATE items SET qty=99 WHERE id=1"
reject "$bin" sync --db @a --peer @b
check b "SELECT count(*)=0 FROM tags WHERE sku=4"
check b 'SELECT qty=99 FROM items WHERE id=1'
check a 'SELECT qty=88 FROM items WHERE id=1'
for n in a b; do check "$n" "SELECT count(*)=1 FROM pgmms.packets WHERE state='conflict'"; done
reject "$bin" sync --db @a --peer @b
reject "$bin" sync --db @a --peer @c
reject "$bin" status --db @b
check a "SELECT NOT EXISTS (SELECT FROM pgmms.replaying)"
check b "SELECT NOT EXISTS (SELECT FROM pgmms.replaying)"
echo 'PASS: disjoint merge and transaction-wide conflict quarantine'
sql c -c 'ALTER TABLE items DROP COLUMN name; ALTER TABLE items ADD COLUMN name text'
reject "$bin" sync --db @a --peer @c
reject "$bin" status --db @c
reject "$bin" init --db @c --node C --table public.items
echo 'PASS: unmanaged drop/recreate rejected'

# Exercise the long-run harness with a short, explicitly separate CI run.
install -m 700 "$bin" "$root/pgmms"
export PATH="$root:$PATH" SOAK_SECONDS=1 SOAK_INTERVAL=5 PGPASSFILE="$root/pass"
touch "$PGPASSFILE"
port=15441
for n in a b c; do
    createdb -p "$port" pgmms_soak_ci
    printf '[soak_%s]\nhost=%s\nport=%s\ndbname=pgmms_soak_ci\n' "$n" "$root" "$port" >>"$PGSERVICEFILE"
    port=$((port+1))
done
SOAK_DATABASE=shop reject bash "$tests/soak.sh"
SOAK_DATABASE=pgmms_soak_other reject bash "$tests/soak.sh"
SOAK_DATABASE=pgmms_soak_ci bash "$tests/soak.sh" >short.log
grep -q 'phase=complete exit=0' short.log
grep -q '"elapsed_ms":' round.json
SOAK_DATABASE=pgmms_soak_ci reject bash "$tests/soak.sh"
echo 'PASS: short sampling, database guards and refusal to overwrite evidence'
