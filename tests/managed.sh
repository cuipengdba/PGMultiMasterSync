#!/usr/bin/env bash
# Real PG18 + pgactive fault exercise. Only the disposable offline container.
set -euo pipefail
umask 077
[[ -f /.dockerenv && $(id -un) == postgres && $(ls /sys/class/net) == lo ]] || exit 64
export PATH=/usr/lib/postgresql/18/bin:$PATH LC_ALL=C TZ=UTC
root=$(mktemp -d /tmp/managed.XXXXXXXX)
cd "$root"
export PGSERVICEFILE=$root/services PGUSER=postgres PGCONNECT_TIMEOUT=4
export PGMMS=${PGMMS:-/opt/pgmms}
manager=/code/deploy/pgactive/managed.sh
base=$root/state
once(){ bash "$manager" once "$base"; }
sql(){ psql -XqAtw -v ON_ERROR_STOP=1 -d "service=$1" -c "$2"; }
relay(){ psql -XqAtw -v ON_ERROR_STOP=1 -h "$base/g$1" -p "$2" -d postgres -c "$3"; }
start(){ pg_ctl -D "$1" -l "$1.log" -w start >/dev/null; }
stop(){ pg_ctl -D "$1" -m fast -w stop >/dev/null; }
reject(){ if "$@" >/dev/null 2>&1; then echo 'expected failure'; exit 1; fi; }
cleanup(){
    rc=$?
    trap - EXIT
    set +e
    for d in "$base"/g*/t? a b c; do
        if [[ -e $d/postmaster.pid ]]; then pg_ctl -D "$d" -m immediate -w stop >/dev/null || rc=1; fi
        if ((rc)) && [[ -e $d.log ]]; then grep -E 'ERROR|FATAL|PANIC' "$d.log" | cut -c1-160 | tail -4; fi
    done
    exit "$rc"
}
trap cleanup EXIT
business(){
    for n in a b c; do sql "$n" 'SELECT node_id,group_id FROM pgmms.node,pgmms.mesh'; done
}
assert_same(){
    local n snapshot='' result expected=$1
    for n in a b c; do
        result=$(sql "$n" "SELECT string_agg(id::text||'='||note,',' ORDER BY id),
           (SELECT count(*) FROM pgmms.packets WHERE state<>'applied'),
           (SELECT count(*) FROM pgmms.packets),
           (SELECT md5(string_agg(digest,',' ORDER BY origin,batch)) FROM pgmms.packets)
           FROM items")
        [[ $result == "$expected|0|"* && ( -z $snapshot || $snapshot == "$result" ) ]]
        [[ $(sql "$n" 'SELECT count(*)=3 AND bool_and(first=1 AND n=last) FROM
            (SELECT origin,min(batch) AS first,max(batch) AS last,count(*) AS n FROM pgmms.packets GROUP BY origin) p') == t ]]
        snapshot=$result
        echo "guest=$n packets=${result#*|0|}"
    done
    [[ $(business) == "$identity" ]]
}
port=17301
for n in a b c; do
    initdb --no-locale -E UTF8 --auth-local=peer --auth-host=reject -D "$n" >/dev/null
    printf "listen_addresses=''\nunix_socket_directories='%s'\nport=%s\nshared_buffers='24MB'\n" "$root" "$port" >>"$n/postgresql.conf"
    printf '[%s]\nhost=%s\nport=%s\ndbname=postgres\nuser=postgres\n' "$n" "$root" "$port" >>"$PGSERVICEFILE"
    start "$n"
    port=$((port+1))
done
sql a 'CREATE TABLE items(id integer PRIMARY KEY,note text)'
"$PGMMS" init --db @a --node A --table public.items
"$PGMMS" invite --db @a | "$PGMMS" join --db @b --node B --from @a
"$PGMMS" invite --db @a | "$PGMMS" join --db @c --node C --from @a
identity=$(business)
echo "$identity"
reject bash "$manager" once "$root/a"
mkdir -m 700 "$base"
reject flock "$base" bash "$manager" once "$base"
once
[[ $(cat "$base/state") == 'pgmms-v1 active 1' ]]
PGMMS_PEERS=@b,@a,@c reject once
sql a "INSERT INTO items VALUES(1,'a')"
sql b "INSERT INTO items VALUES(2,'b')"
sql c "INSERT INTO items VALUES(3,'c'),(4,'remove')"
report=$(once)
[[ $(grep -o '"path":"pgactive"' <<<"$report" | wc -l) == 6 ]]
assert_same '1=a,2=b,3=c,4=remove'
echo 'PASS: protected business directories, exclusive controller, pinned services and six directions'

# Let A and B make progress without C, then let C write in isolation.
stop c
stop "$base/g1/tc"
sql a "INSERT INTO items VALUES(10,'A')"
sql b "INSERT INTO items VALUES(11,'B')"
reject once
[[ $(sql a 'SELECT count(*) FROM items') == 6 && $(sql b 'SELECT count(*) FROM items') == 6 ]]
start c
[[ $(sql c 'SELECT count(*) FROM items') == 4 ]]
relay 1 17401 "ALTER SYSTEM SET max_slot_wal_keep_size='16MB'"
relay 1 17401 'SELECT pg_reload_conf()'
for _ in {1..50}; do
    [[ $(relay 1 17401 'SHOW max_slot_wal_keep_size') == 16MB ]] && break
    sleep .2
done
for i in {1..10}; do
    relay 1 17401 "SELECT pg_logical_emit_message(false,'test','advance$i'),pg_switch_wal()" >/dev/null
    relay 1 17401 'CHECKPOINT'
    lost=$(relay 1 17401 "SELECT count(*) FROM pg_replication_slots WHERE plugin='pgactive' AND wal_status='lost' AND invalidation_reason='wal_removed'")
    ((lost>0)) && break
    sleep .3
done
((lost>0))
relay 1 17401 "SELECT slot_name,wal_status,invalidation_reason FROM pg_replication_slots WHERE plugin='pgactive'"
sql a "UPDATE items SET note='ax' WHERE id=1"
sql c "INSERT INTO items VALUES(12,'C'); UPDATE items SET note='cx' WHERE id=3; DELETE FROM items WHERE id=4"
# Inject failure between the first and second new clusters. The controller
# should already have drained the business histories and fenced generation 1.
mkdir fault
cat >fault/initdb <<'SH'
#!/usr/bin/env bash
if [[ $* == *'/g2/tb'* ]]; then exit 79; fi
exec /usr/lib/postgresql/18/bin/initdb "$@"
SH
chmod 700 fault/initdb
rc=0
PATH="$root/fault:$PATH" once >interrupted.log || rc=$?
cat interrupted.log
[[ $rc == 79 && $(cat "$base/state") == 'pgmms-v1 building 2' ]]
grep -q '"path":"direct"' interrupted.log
old_candidate=$(cat "$base/g2/ta.pgid")
assert_same '1=ax,2=b,3=cx,10=A,11=B,12=C'
for n in ta tb tc; do
    [[ ! -e $base/g1/$n/postmaster.pid && -f $base/g1/$n.retired ]]
done
start "$base/g1/ta"
reject relay 1 17401 'SELECT 1'
stop "$base/g1/ta"
echo 'PASS: WAL loss, direct catch-up, old socket rejected and partial replacement preserved'

# A new transaction during the cutover must be delivered by the replacement.
export REAL_BIN=$PGMMS
cat >fault/cutover <<'SH'
#!/usr/bin/env bash
set -euo pipefail
if [[ $* == *--via* ]]; then
    psql -XqAtw -v ON_ERROR_STOP=1 -d service=b -c "INSERT INTO items VALUES(13,'switch')"
fi
exec "$REAL_BIN" "$@"
SH
chmod 700 fault/cutover
sql c "INSERT INTO items VALUES(14,'retry')"
report=$(PGMMS="$root/fault/cutover" once)
echo "$report"
[[ $(grep -o '"path":"pgactive"' <<<"$report" | wc -l) == 2 ]]
[[ $(cat "$base/state") == 'pgmms-v1 active 2' && ! -e $base/g3 ]]
[[ $(cat "$base/g2/ta.pgid") == "$old_candidate" ]]
for n in ta tb tc; do [[ $(cat "$base/g1/$n.pgid") != "$(cat "$base/g2/$n.pgid")" ]]; done
assert_same '1=ax,2=b,3=cx,10=A,11=B,12=C,13=switch,14=retry'
sql a "INSERT INTO items VALUES(15,'newA')"
sql b "INSERT INTO items VALUES(16,'newB')"
sql c "INSERT INTO items VALUES(17,'newC')"
report=$(once)
[[ $(grep -o '"path":"pgactive"' <<<"$report" | wc -l) == 6 ]]
assert_same '1=ax,2=b,3=cx,10=A,11=B,12=C,13=switch,14=retry,15=newA,16=newB,17=newC'
idle=$(once)
[[ $(grep -o '"transactions":0' <<<"$idle" | wc -l) == 6 ]]
echo 'PASS: resumed generation 2, verified in-flight write, six pgactive paths, idle replay and stable business identities'

# A decision is an ordinary coordinator batch, including on a replacement
# relay group. No direct bypass, recapture or second generation change.
sql a "UPDATE items SET note='left-version' WHERE id=1"
sql b "UPDATE items SET note='right-version' WHERE id=1"
if once >pending.json; then exit 1; fi
grep -q '"state":"pending"' pending.json
"$PGMMS" conflicts --db @a >summary.json
case_id=$(grep -oE '"id": *"[a-f0-9]{64}"' summary.json | cut -d'"' -f4)
[[ $case_id =~ ^[a-f0-9]{64}$ ]]
"$PGMMS" resolve --db @a --conflict "$case_id" --keep B
report=$(once)
[[ $(grep -o '"path":"pgactive"' <<<"$report" | wc -l) == 2 && $report != *'"path":"direct'* ]]
assert_same '1=right-version,2=b,3=cx,10=A,11=B,12=C,13=switch,14=retry,15=newA,16=newB,17=newC'
for p in 17401 17402 17403; do
    [[ $(relay 2 "$p" "SELECT count(*) FROM pgmms_relay.packets WHERE body ? 'decision'") == 1 ]]
done
[[ $(cat "$base/state") == 'pgmms-v1 active 2' ]]
echo 'PASS: a single decision reached both peers over the rebuilt pgactive group'

# A concurrent write on C after review must survive a stale decision.
sql a "UPDATE items SET note='second-a' WHERE id=2"
sql b "UPDATE items SET note='second-b' WHERE id=2"
reject once
"$PGMMS" conflicts --db @a >second.json
second=$(grep -oE '"id": *"[a-f0-9]{64}"' second.json | cut -d'"' -f4)
[[ $second =~ ^[a-f0-9]{64}$ ]]
sql c "UPDATE items SET note='newer-c' WHERE id=2"
"$PGMMS" resolve --db @a --conflict "$second" --keep B
reject once
[[ $(sql c "SELECT note FROM items WHERE id=2") == newer-c ]]
[[ $(sql c "SELECT count(*) FROM pgmms.packets WHERE body ? 'decision' AND state='conflict' AND reason='decision no longer matches branches'") == 1 ]]
[[ $(sql c "SELECT count(*) FROM pgmms.replaying") == 0 ]]
echo 'PASS: stale decision quarantined at the receiver, newer local write retained'
bash "$manager" stop "$base"
for n in ta tb tc; do [[ ! -e $base/g2/$n/postmaster.pid ]]; done
[[ $(business) == "$identity" ]]
