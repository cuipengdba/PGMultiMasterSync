#!/usr/bin/env bash
# Disposable container or three empty, dedicated databases. In lab mode
# only the test's new socket-only transport instances are started/stopped.
set -euo pipefail
trap 'echo "managed test failed line=$LINENO caller=${BASH_LINENO[0]:-main}" >&2' ERR
umask 077
export LC_ALL=C TZ=UTC PGCONNECT_TIMEOUT=5 PGMMS_PEERS=@a,@b,@c
manager=$(cd "$(dirname "$0")/../deploy/pgactive" && pwd -P)/managed.sh
test_dir=$(cd "$(dirname "$0")" && pwd -P)
scenario=${PGMMS_SCENARIO:-wal}
service_pid=''
daemon=false
damage=false
if [[ $scenario == damage ]]; then
    damage=true
    scenario=wal
    source "$test_dir/managed-damage.sh"
fi
if [[ $scenario == daemon ]];then
    daemon=true
    scenario=compound
    source "$test_dir/daemon.sh"
fi
[[ $scenario =~ ^(wal|retire|unknown|clone|ddl|compound|upgrade|catchup)$ ]]
lab=false
resume=false
if [[ ${1:-} == --lab ]]; then
    [[ $scenario != ddl && $EUID != 0 && ${CASE_DATABASE:-} =~ ^pgmms_recovery_[a-z0-9]{1,16}$ ]]
    [[ -O . && $(stat -c %a .) == 700 && ${PGMMS:-} == /* && -x $PGMMS ]]
    [[ ${PGSERVICEFILE:-} == /* && -r $PGSERVICEFILE && ${PGPASSFILE:-} == /* && -r $PGPASSFILE ]]
    [[ -z ${PGHOSTADDR:-} && -z ${PGSERVICE:-} && -z ${PGDATA:-} ]]
    if [[ $scenario == clone ]]; then
        [[ $# == 1 && ${PGMMS_CLONE_SERVICEFILE:-} == /* && -s $PGMMS_CLONE_SERVICEFILE &&
           -f $PGMMS_CLONE_SERVICEFILE && ! -L $PGMMS_CLONE_SERVICEFILE && -O $PGMMS_CLONE_SERVICEFILE &&
           ! $PGMMS_CLONE_SERVICEFILE -ef $PGSERVICEFILE && $(stat -c %a "$PGMMS_CLONE_SERVICEFILE") == 600 ]]
    fi
    lab=true
    if [[ $# == 3 && $2 == --resume-empty && $3 =~ ^t02\.[A-Za-z0-9]{8}$ ]]; then
        root=$PWD/$3
        [[ -O $root && $(stat -c %a "$root") == 700 && $(realpath "$root") == "$root" ]]
        [[ $(cat "$root/state/state") == 'pgmms-v1 building 1' && ! -e $root/state/g2 ]]
        [[ -z $(find "$root/state" -name postmaster.pid -print -quit) && -d $root/vault ]]
        resume=true
    else
        [[ $# == 1 ]]
        root=$(mktemp -d "$PWD/t02.XXXXXXXX")
    fi
    echo "isolated test directory=${root##*/}"
else
    [[ $# == 0 && -f /.dockerenv && $(id -un) == postgres && $(ls /sys/class/net) == lo ]] || exit 64
    export PATH=/usr/lib/postgresql/18/bin:$PATH
    root=$(mktemp -d /tmp/managed.XXXXXXXX)
    export PGSERVICEFILE=$root/services PGUSER=postgres
fi
cd "$root"
export PGMMS=${PGMMS:-/opt/pgmms}
if [[ $scenario == upgrade ]]; then
    [[ $resume == false && -z ${PGMMS_BASELINE:-} ]]
    package=${PGMMS_PREVIOUS_ARCHIVE:-/input/previous.tgz}
    [[ $package == /* && -f $package && ! -L $package ]]
    # Pin the exact bytes we unpack, independent of the input filename.
    cp -- "$package" previous.tgz
    checksum=$(sha256sum previous.tgz)
    case ${checksum%% *} in
        e7fd78f5d3118bd843ee22fd4ce00d61c81491ae6d4ffc96c8c589a553295df9) previous_version=0.8.0 ;;
        dd3251e16d959bb2657a0e613b8e9f73fe2b4c29e45ac48345ba7cfe80c14ceb) previous_version=0.9.0 ;;
        *) echo 'unknown previous release checksum' >&2; exit 1 ;;
    esac
    prior=$root/previous
    mkdir -m700 "$prior"
    tar -xzf previous.tgz -C "$prior"
    candidate=$PGMMS
    candidate_version=$("$PGMMS" version)
    candidate_version=${candidate_version#pgmms }
    candidate_manager=$manager
    PGMMS=$prior/pgmms
    manager=$prior/deploy/pgactive/managed.sh
    [[ $("$PGMMS" version) == "pgmms $previous_version" && $candidate_version != "$previous_version" ]]
    echo "upgrading from $previous_version to $candidate_version"
fi
if [[ -n ${PGMMS_BASELINE:-} ]]; then
    [[ $lab == false && $scenario != catchup && $PGMMS_BASELINE == /tmp/v050 ]]
    candidate=$PGMMS
    candidate_manager=$manager
    PGMMS=$PGMMS_BASELINE/pgmms
    manager=$PGMMS_BASELINE/deploy/pgactive/managed.sh
    [[ $("$PGMMS" version) == 'pgmms 0.5.0' ]]
fi
export PGMMS_ARCHIVE="$root/vault"
if ! $resume; then mkdir -m 700 "$PGMMS_ARCHIVE"; fi
base=$root/state
once(){ bash "$manager" once "$base"; }
sql(){ psql -XqAtw -v ON_ERROR_STOP=1 -d "service=$1" -c "$2"; }
relay(){ psql -XqAtw -v ON_ERROR_STOP=1 -h "$base/g$1" -p "$2" -d postgres -c "$3"; }
start(){ pg_ctl -D "$1" -l "$1.log" -w -t 240 start >/dev/null; }
stop(){ pg_ctl -D "$1" -m fast -w -t 240 stop >/dev/null; }
reject(){ if "$@" >/dev/null 2>&1; then echo 'expected failure'; exit 1; fi; }

# Use only on a single controller invocation. C stays available for writes.
prepare_offline_c(){
    [[ $PWD == "$root" && -O $root && ! -e offline ]]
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
}

# Exercise only an identified, retired relay in this test's private root.
# A stopped postmaster or a missing socket must not count as a rejection.
check_retired_socket(){
    local d=$base/g1/$1 port=$2 rc=0 live='' expected=''
    [[ $base == "$root/state" && $PWD == "$root" && -O $d && $(realpath "$d") == "$d" ]]
    [[ ! -e $d/postmaster.pid && $(cat "$d.retired") == retired ]]
    [[ $(pg_controldata "$d" | awk '/^Database system identifier:/{print $NF}') == "$(cat "$d.pgid")" ]]
    if [[ $(cat "$base/state") == 'pgmms-v1 active 2' ]]; then
        expected=$(cat "$base/g2/$1.pgid")
        [[ $expected =~ ^[0-9]+$ && $expected != "$(cat "$d.pgid")" ]]
    fi
    start "$d"
    relay 1 "$port" 'SELECT 1' >retired-socket.out 2>retired-socket.err || rc=$?
    if [[ -n $expected ]]; then
        live=$(relay 2 "$port" 'SELECT system_identifier FROM pg_control_system()') || live=failed
    fi
    stop "$d"
    [[ $rc == 2 && ! -s retired-socket.out && $live == "$expected" ]]
    grep -Fq 'pg_hba.conf rejects connection' retired-socket.err
}
cleanup(){
    rc=$?
    trap - EXIT
    set +e
    if [[ -n $service_pid ]];then stop_service || rc=1;fi
    if $lab; then
        if [[ -f $base/state ]]; then bash "$manager" stop "$base" || rc=1; fi
        exit "$rc"
    fi
    for d in "$base"/g*/t? a b c; do
        if [[ -e $d/postmaster.pid ]]; then pg_ctl -D "$d" -m immediate -w stop >/dev/null || rc=1; fi
        if ((rc)) && [[ -e $d.log ]]; then grep -E 'ERROR|FATAL|PANIC' "$d.log" | cut -c1-160 | tail -4; fi
    done
    exit "$rc"
}
if $resume; then
    expected=$PGMMS_PEERS
    seen=' '
    for n in a b c; do
        id=$(sql "$n" "SELECT system_identifier FROM pg_control_system()
            WHERE current_database()='$CASE_DATABASE' AND NOT EXISTS(SELECT FROM public.items)
            AND NOT EXISTS(SELECT FROM pgmms.packets) AND NOT EXISTS(SELECT FROM pgmms.outbox)
            AND NOT EXISTS(SELECT FROM pgmms.receipts)
            AND EXISTS(SELECT FROM pgmms.controller WHERE generation=1 AND retirement IS NULL)")
        [[ $id =~ ^[0-9]+$ && $seen != *" $id "* ]]
        seen+="$id "
        expected+=" $(sql "$n" 'SELECT node_id FROM pgmms.node')"
    done
    [[ $(cat "$base/identity") == "$expected $(sql a 'SELECT group_id FROM pgmms.mesh')" ]]
    echo 'resuming verified empty bootstrap'
fi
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
        [[ $(sql "$n" 'SELECT pgmms.receipts_match()') == t ]]
        echo "guest=$n packets=${result#*|0|}"
    done
    [[ $(business) == "$identity" ]]
}
port=17301
seen=' '
if ! $resume; then
for n in a b c; do
    if $lab; then
        id=$(sql "$n" "SELECT system_identifier FROM pg_control_system()
           WHERE current_database()='$CASE_DATABASE' AND to_regnamespace('pgmms') IS NULL
           AND NOT EXISTS(SELECT FROM pg_class WHERE relnamespace='public'::regnamespace AND relkind IN ('r','p','v','m','f','S'))")
        [[ $id =~ ^[0-9]+$ && $seen != *" $id "* ]]
        seen+="$id "
        echo "node=$n cluster=$id"
        continue
    fi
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
mkdir -m 700 "$base"
fi
identity=$(business)
echo "$identity"
if ! $lab; then reject bash "$manager" once "$root/a"; fi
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
[[ $(find vault -name '*.pgmms' |wc -l) == 3 ]]
[[ $(grep -o '"archived":1' <<<"$report" |wc -l) == 6 ]]
echo 'PASS: protected business directories, exclusive controller, pinned services and six directions'
if [[ $scenario == catchup ]]; then
    source "$test_dir/managed-catchup.sh"
    exit 0
fi
if [[ $scenario == upgrade ]]; then
    source "$test_dir/managed-upgrade.sh"
    exit 0
fi
if [[ -n ${PGMMS_BASELINE:-} ]]; then
    PGMMS=$candidate
    manager=$candidate_manager
    previous=$(cat "$base/g1/ta.pgid")
    reject "$PGMMS" sync --db @a --peer @b
    for n in a b c; do
        "$PGMMS" init --db "@$n" --node "${n^^}" --table public.items >/dev/null
    done
    reject once
    [[ ! -e $base/control ]]
    bash "$manager" bind "$base" >/dev/null
    binding=$(cat "$base/control")
    bash "$manager" bind "$base" >/dev/null
    [[ $(cat "$base/control") == "$binding" && $(cat "$base/g1/ta.pgid") == "$previous" ]]
    [[ $(cat "$base/state") == 'pgmms-v1 active 1' && ! -e $base/g2 ]]
    assert_same '1=a,2=b,3=c,4=remove'
    echo 'PASS: v0.5.0 managed upgrade and repeated bind preserved all identities, packets and generation'
fi
if [[ $scenario == ddl ]]; then
    # C keeps an unsealed edit in the old format. Only this disposable
    # container may stop the business cluster and remove a received packet.
    sql c "UPDATE items SET note='from-c' WHERE id=1"
    stop c
    printf '%s\n' 'ALTER TABLE public.items RENAME COLUMN note TO label;' \
        'ALTER TABLE public.items ADD COLUMN note text;' >001.sql
    "$PGMMS" migrate --db @a 001.sql
    sql a "UPDATE items SET note='from-a' WHERE id=1"
    reject once
    [[ $(sql b "SELECT label='a' AND note='from-a' FROM items WHERE id=1") == t ]]
    [[ $(sql b 'SELECT ddl_revision FROM pgmms.mesh') == 1 ]]
    start c
    [[ $(sql c 'SELECT ddl_revision FROM pgmms.mesh') == 0 ]]
    report=$(once)
    [[ $(grep -o '"path":"pgactive"' <<<"$report" | wc -l) == 3 ]]
    for n in a b c; do
        [[ $(sql "$n" "SELECT label='from-c' AND note='from-a' FROM items WHERE id=1") == t ]]
        [[ $(sql "$n" "SELECT ddl_revision=1 AND pgmms.ledger_ok() FROM pgmms.mesh") == t ]]
    done
    echo 'PASS: managed reconnect merged a pre-stop edit and a new same-name column through pgactive'
    for n in a b c; do sql "$n" "INSERT INTO items(id,label) VALUES(ascii('$n'),'$n')"; done
    report=$(once)
    [[ $(grep -o '"path":"pgactive"' <<<"$report" | wc -l) == 6 ]]
    [[ $(find vault -name '*.pgmms' | wc -l) == 8 ]]
    # Remove the body of C's old-format UPDATE from B after migration.
    legacy=$(sql b "DELETE FROM pgmms.packets WHERE batch=2 AND origin=(SELECT member_id
        FROM pgmms.members WHERE label='C') AND body->'events'->0->>'revision'='0' RETURNING digest")
    [[ $legacy =~ ^[a-f0-9]{64}$ ]]
    mv "vault/$legacy.pgmms" prior-body
    reject "$PGMMS" status --db @b
    report=$(once)
    [[ $(grep -o '"restored":1' <<<"$report" | wc -l) == 1 ]]
    [[ $(grep -o '"from_peer":1' <<<"$report" | wc -l) == 1 ]]
    cmp prior-body "vault/$legacy.pgmms"
    [[ $(grep -o '"transactions":0' <<<"$report" | wc -l) == 6 ]]
    ref=''
    for n in a b c; do
        "$PGMMS" status --db "@$n" >/dev/null
        stamp=$(sql "$n" "SELECT pgmms.sync_digest(),pgmms.digest(jsonb_agg(to_jsonb(i) ORDER BY id)),
            (SELECT pgmms.digest(jsonb_agg(to_jsonb(p) ORDER BY origin,batch)) FROM pgmms.packets p),
            (SELECT pgmms.digest(jsonb_agg(to_jsonb(v) ORDER BY entity_id,row_key)) FROM pgmms.versions v)
            FROM items i HAVING count(*)=7 AND (SELECT count(*) FROM pgmms.packets)=8")
        [[ -n $stamp && ( -z $ref || $ref == "$stamp" ) ]]
        ref=$stamp
    done
    [[ $(business) == "$identity" && $(cat "$base/state") == 'pgmms-v1 active 1' ]]
    echo 'PASS: six pgactive paths after migration, peer restored legacy packet and archive without replay'
    # Rebuild a new transaction from the agreed baseline while using
    # the real managed controller for the subsequent retry and delivery.
    ctl="$(cut -d' ' -f1 "$base/control")/1"
    agreed=$(PGMMS_CONTROL="$ctl" "$PGMMS" baseline --peers @a,@b,@c |
        grep -oE '"baseline":"[0-9a-f]{64}"'|cut -d'"' -f4)
    [[ $agreed =~ ^[a-f0-9]{64}$ ]]
    sql a "UPDATE items SET label='managed-proof' WHERE id=2"
    PGMMS_CONTROL="$ctl" "$PGMMS" sync --db @a --peer @b >/dev/null
    ref=$(sql a 'SELECT digest FROM pgmms.packets,pgmms.node WHERE origin=node_id ORDER BY batch DESC LIMIT 1')
    [[ $ref =~ ^[a-f0-9]{64}$ ]]
    mv "vault/$ref.pgmms" withheld-proof
    for n in a b;do
        [[ $(sql "$n" "DELETE FROM pgmms.packets WHERE digest='$ref' RETURNING 1") == 1 ]]
    done
    sql a "DELETE FROM pgmms.outbox WHERE txid::text=(SELECT tx FROM pgmms.receipts WHERE digest='$ref')"
    report=$(PGMMS_BASELINE="$agreed" once)
    grep -q '"baseline_retry":true' <<<"$report"
    grep -q '"path":"pgactive"' <<<"$report"
    cmp withheld-proof "vault/$ref.pgmms"
    PGMMS_CONTROL="$ctl" "$PGMMS" baseline --peers @a,@b,@c --check "$agreed" >checked
    grep -q '"ok":true' checked
    for n in a b c;do
        [[ $(sql "$n" "SELECT label='managed-proof' AND pgmms.receipts_match() FROM items WHERE id=2") == t ]]
    done
    echo 'PASS: bound controller recovered an absent transaction and delivered via pgactive'
    exit 0
fi
if [[ $scenario != wal && $scenario != compound ]]; then
    source "$test_dir/membership.sh"
    exit 0
fi

# Let A and B make progress without C, then let C write in isolation.
if ! $lab; then stop c; fi
if [[ $scenario == compound ]]; then
    printf '%s\n' 'ALTER TABLE public.items RENAME COLUMN note TO label;' \
        'ALTER TABLE public.items ADD COLUMN note text;' >001.sql
    "$PGMMS" migrate --db @a 001.sql
    sql a "UPDATE items SET note='fresh-a' WHERE id=1"
fi
sql a "INSERT INTO items VALUES(10,'A')"
sql b "INSERT INTO items VALUES(11,'B')"
if $lab; then
    # C stays writable but is disconnected from both peers. Only the
    # dedicated TC is stopped. No business service or firewall is changed.
    PGMMS_CONTROL="$(cut -d' ' -f1 "$base/control")/1" "$PGMMS" run --once --peers @a,@b
else
    reject once
fi
stop "$base/g1/tc"
[[ $(sql a 'SELECT count(*) FROM items') == 6 && $(sql b 'SELECT count(*) FROM items') == 6 ]]
if ! $lab; then start c; fi
[[ $(sql c 'SELECT count(*) FROM items') == 4 ]]
[[ $(relay 1 17401 "SELECT system_identifier FROM pg_control_system()
    WHERE current_setting('data_directory')='$base/g1/ta'
    AND current_setting('listen_addresses')='' AND inet_server_addr() IS NULL
    AND to_regnamespace('pgmms') IS NULL") == "$(cat "$base/g1/ta.pgid")" ]]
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
if [[ $scenario == compound ]]; then
    # C still uses the original column. The new note on A has a different
    # identity even though its name equals C's old column name.
    [[ $(sql c 'SELECT ddl_revision FROM pgmms.mesh') == 0 ]]
    [[ $(sql b "SELECT label='a' AND note='fresh-a' FROM items WHERE id=1") == t ]]
    sql c "INSERT INTO items VALUES(12,'C'); UPDATE items SET note='old-c' WHERE id=1;
           UPDATE items SET note='cx' WHERE id=3; DELETE FROM items WHERE id=4"
    [[ $(sql c 'SELECT count(*) FROM items') == 4 ]]
    [[ $(sql c "SELECT count(*) FROM pgmms.packets WHERE origin=(SELECT node_id FROM pgmms.node)") == 1 ]]
    echo 'PASS: isolated C retained revision zero writes while A and B used a newly allocated column'
    # Only the controller may detach the lost transport member. No edits to
    # pgactive catalogs or generation files, no invitation or manual repair.
    if $daemon;then start_recovery;else report=$(once);fi
    grep -q '"path":"direct"' <<<"$report"
    [[ $(cat "$base/state") == 'pgmms-v1 active 2' && ! -e $base/g3 ]]
    [[ $(cut -d' ' -f1 "$base/g1/maintenance") == wal_removed ]]
    [[ $(cut -d' ' -f6-7 "$base/g1/maintenance") == 'ta tc' ]]
    [[ $(cat "$base/g1/confirmed") == "$(sha256sum "$base/g1/maintenance"|cut -d' ' -f1)" ]]
    for n in ta tb tc;do
        [[ ! -e $base/g1/$n/postmaster.pid && -f $base/g1/$n.retired ]]
        [[ $(cat "$base/g1/$n.pgid") != "$(cat "$base/g2/$n.pgid")" ]]
    done
    [[ $(business) == "$identity" ]]
    PGMMS_CONTROL="$(cut -d' ' -f1 "$base/control")/1" reject "$PGMMS" sync --db @a --peer @c
    for n in a b c;do
        [[ $(sql "$n" "SELECT string_agg(id::text||'='||label,',' ORDER BY id) FROM items") == '1=old-c,2=b,3=cx,10=A,11=B,12=C' ]]
        [[ $(sql "$n" "SELECT count(note)=1 AND max(note) FILTER (WHERE id=1)='fresh-a' FROM items") == t ]]
        [[ $(sql "$n" "SELECT ddl_revision=1 AND pgmms.ledger_ok() AND pgmms.receipts_match()
             AND (SELECT generation=2 FROM pgmms.controller)
             AND NOT EXISTS(SELECT FROM pgmms.packets WHERE state<>'applied' OR digest<>pgmms.digest(body))
             FROM pgmms.mesh") == t ]]
        sql "$n" "INSERT INTO items(id,label) VALUES(ascii('$n'),'$n')"
    done
    if $daemon;then
        await_service_writes
    else
        report=$(once)
        [[ $(grep -o '"path":"pgactive"' <<<"$report" |wc -l) == 6 ]]
        idle=$(once)
        [[ $(grep -o '"transactions":0' <<<"$idle" |wc -l) == 6 ]]
    fi
    snapshot=''
    for n in a b c;do
        result=$(sql "$n" "SELECT count(*),pgmms.digest(jsonb_agg(to_jsonb(i) ORDER BY id)),
           (SELECT count(*) FROM pgmms.packets WHERE state<>'applied'),
           (SELECT pgmms.digest(jsonb_agg(digest ORDER BY origin,batch)) FROM pgmms.packets),
           pgmms.receipts_match(),pgmms.ledger_ok() FROM items i")
        [[ $result == 9\|*\|0\|*\|t\|t && ( -z $snapshot || $snapshot == "$result" ) ]]
        echo "node=$n $result"
        snapshot=$result
    done
    [[ $(cat "$base/state") == 'pgmms-v1 active 2' && ! -e $base/g3 && $(business) == "$identity" ]]
    if $daemon;then
        stop_service
        [[ -z $(find "$base/g2" -name postmaster.pid -print -quit) ]]
        echo 'PASS: daemon stopped its own relays cleanly'
    fi
    echo 'PASS: T10 WAL loss, confirmed automatic detach, migrated old edits and deletion, six paths restored'
    exit 0
fi
sql a "UPDATE items SET note='ax' WHERE id=1"
sql c "INSERT INTO items VALUES(12,'C'); UPDATE items SET note='cx' WHERE id=3; DELETE FROM items WHERE id=4"
# Lose every business copy of C's first sealed packet as well as the transport WAL.
# Without proof, no new generation, reassignment or partial replay.
hash=$(sql c "SELECT digest FROM pgmms.packets WHERE origin=(SELECT node_id FROM pgmms.node) AND batch=1")
[[ $hash =~ ^[a-f0-9]{64}$ ]]
mv "vault/$hash.pgmms" original
# Withhold the writer's matching change events too. Never alter pending
# writes. These disposable test databases were empty before this test.
sql c "CREATE TABLE withheld_events AS WITH moved AS (
    DELETE FROM pgmms.outbox WHERE txid::text=(SELECT tx FROM pgmms.receipts WHERE digest='$hash')
    RETURNING *) SELECT * FROM moved"
[[ $(sql c "SELECT count(*)>0 FROM withheld_events") == t ]]
for n in a b c; do
    [[ $(sql "$n" "DELETE FROM pgmms.packets WHERE digest='$hash' RETURNING 1") == 1 ]]
done
if once >gap.json 2>&1; then exit 1; fi
grep -q '"reason":"archive-unavailable"' gap.json
[[ $(cat "$base/state") == 'pgmms-v1 active 1' && ! -e $base/g2 ]]
[[ $(sql c 'SELECT next_batch FROM pgmms.mesh') == 2 ]]
[[ $(sql c 'SELECT count(*) FROM pgmms.packets WHERE origin=(SELECT node_id FROM pgmms.node)') == 0 ]]
mv original "vault/$hash.pgmms"
echo 'PASS: absent packets, source events and WAL blocked relay replacement until archive returned'
# Inject failure between the first and second new clusters. The controller
# should already have drained the business histories and fenced generation 1.
mkdir fault
cat >fault/psql <<'SH'
#!/usr/bin/env bash
export PATH=${PATH#*:}
if [[ $* == *pgactive_detach_nodes* ]]; then
    psql "$@" || exit 1
    exit 78
fi
exec psql "$@"
SH
chmod 700 fault/psql
rc=0
PATH="$root/fault:$PATH" once >detached.log || rc=$?
[[ $rc == 78 && $(cat "$base/state") == 'pgmms-v1 active 1' && -s $base/g1/maintenance ]]
grep -q '"path":"direct"' detached.log
grep -q '"restored":2' detached.log
grep -q '"restored":1' detached.log
if grep -Eq '"from_peer"|"from_outbox"' detached.log; then exit 1; fi
sql c "INSERT INTO pgmms.outbox OVERRIDING SYSTEM VALUE TABLE withheld_events; DROP TABLE withheld_events"
[[ $(relay 1 17401 "SELECT node_status FROM pgactive.pgactive_nodes WHERE node_name='tc'") == k ]]
[[ $(relay 1 17401 "SELECT count(*) FROM pgmms_relay.packets WHERE body ? 'maintenance'") == 1 ]]
task=$(cut -d' ' -f2 "$base/g1/maintenance")
cp "$base/g1/maintenance" intent
sed -i 's/ 1 ta tc / 2 ta tc /' "$base/g1/maintenance"
reject once
cp intent "$base/g1/maintenance"
sed -i 's/ tc / tb /' "$base/g1/maintenance"
reject once
cp intent "$base/g1/maintenance"
[[ ! -e $base/g2 ]]
echo "PASS: lost detach acknowledgement task=$task, k and receipt persisted, wrong generation and destination refused"
cat >fault/initdb <<'SH'
#!/usr/bin/env bash
if [[ $* == *'/g2/tb.init.'* ]]; then
    [[ ${!#} == */g2/tb.init.???????? && -O ${!#} ]] || exit 1
    printf '18\n' >"${!#}/PG_VERSION"
    exit 79
fi
export PATH=${PATH#*:}
exec initdb "$@"
SH
chmod 700 fault/initdb
rc=0
PATH="$root/fault:$PATH" once >interrupted.log || rc=$?
cat interrupted.log
[[ $rc == 79 && $(cat "$base/state") == 'pgmms-v1 building 2' ]]
[[ ! -e $base/g2/tb && ! -e $base/g2/tb.pgid && $(cat "$base"/g2/tb.init.*/PG_VERSION) == 18 ]]
[[ $(cut -d' ' -f2 "$base/g1/maintenance") == "$task" ]]
[[ $(cat "$base/g1/confirmed") == "$(sha256sum intent|cut -d' ' -f1)" ]]
old_candidate=$(cat "$base/g2/ta.pgid")
assert_same '1=ax,2=b,3=cx,10=A,11=B,12=C'
for n in ta tb tc; do
    [[ ! -e $base/g1/$n/postmaster.pid && -f $base/g1/$n.retired ]]
done
check_retired_socket ta 17401
echo 'PASS: WAL loss, direct catch-up, old socket rejected and partial replacement preserved'

# Simulate interruption after publication, before saving the final pin.
mv -T fault/initdb fault/failed-initdb
cat >fault/mv <<'SH'
#!/usr/bin/env bash
export PATH=${PATH#*:}
if [[ $* == *'/g2/tb.init.'* && ${!#} == */g2/tb ]]; then
    mv "$@" || exit 1
    exit 80
fi
exec mv "$@"
SH
chmod 700 fault/mv
rc=0
PATH="$root/fault:$PATH" once >published.log || rc=$?
[[ $rc == 80 && $(cat "$base/state") == 'pgmms-v1 building 2' ]]
[[ -e $base/g2/tb/PG_VERSION && ! -e $base/g2/tb.pgid && ! -e $base/g2/tb/postmaster.pid ]]
pending_id=$(cat "$base/g2/tb.install")
[[ $pending_id =~ ^[0-9]+$ ]]
printf '0\n' >"$base/g2/tb.install"
reject once
[[ ! -e $base/g2/tb.pgid && ! -e $base/g2/tb/postmaster.pid ]]
printf '%s\n' "$pending_id" >"$base/g2/tb.install"
if $damage; then damage_candidate; fi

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
if $damage; then
    check_replacement
    check_retired_socket ta 17401
    sha256sum -c --status task.sha
    echo 'PASS T04: retired generation 1 refused its socket while the pinned generation 2 relay answered on the same port'
else
    [[ $(cat "$base/g2/tb.pgid") == "$pending_id" && ! -e $base/g2/tb.install ]]
    echo 'PASS: partial initdb isolated, incorrect pin rejected and published candidate resumed without replacement'
fi
PGMMS_CONTROL="$(cut -d' ' -f1 "$base/control")/1" reject "$PGMMS" sync --db @a --peer @c
for n in a b c; do [[ $(sql "$n" 'SELECT generation FROM pgmms.controller') == 2 ]]; done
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
if $damage; then check_replacement_history; fi
if $lab; then
    echo "$report"
    for p in 17401 17402 17403; do
        [[ $(relay 2 "$p" "SELECT count(*) FROM pg_replication_slots WHERE plugin='pgactive' AND active AND wal_status<>'lost'") == 2 ]]
    done
    [[ $(find vault -name '*.pgmms' |wc -l) == 12 ]]
    bash "$manager" stop "$base"
    for n in ta tb tc; do [[ ! -e $base/g2/$n/postmaster.pid ]]; done
    echo 'PASS: six active slots and twelve archive objects verified, test transports stopped'
    exit 0
fi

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
