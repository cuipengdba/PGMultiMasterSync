#!/usr/bin/env bash
# A separate, bounded tmpfs in a disposable networkless container only.
set -Eeuo pipefail
trap 'echo "archive pressure failed line=$LINENO caller=${BASH_LINENO[0]:-main}" >&2' ERR
umask 077
[[ $# == 0 && -f /.dockerenv && $(id -un) == postgres && $(ls /sys/class/net) == lo ]]
[[ $(stat -fc '%T %S %b' /pressure) == 'tmpfs 4096 4096' && ! -e /pressure/case ]]
mkdir -m700 /pressure/case
root=$(mktemp -d /tmp/pressure.XXXXXXXX)
cd "$root"
install -m700 /opt/pgmms pgmms
export PGHOST="$root" PGUSER=postgres PGSERVICEFILE="$root/services"
export PGMMS_ARCHIVE=/pressure/case/vault
mkdir -m700 "$PGMMS_ARCHIVE"
initdb -D db --no-locale -E UTF8 --auth-local=peer --auth-host=reject >/dev/null
pg_ctl -D db -o "-k $root -c listen_addresses=" -l "$root/server.log" -w start >/dev/null
trap 'pg_ctl -D db -m fast -w stop >/dev/null' EXIT
for n in a b;do
    createdb "$n"
    printf '[%s]\nhost=%s\ndbname=%s\n' "$n" "$root" "$n" >>"$PGSERVICEFILE"
done
sql(){ psql -XqAtw -v ON_ERROR_STOP=1 -d "$1" -c "$2"; }
run(){ ./pgmms run --once --peers @a,@b >report.json 2>report.err; }
retry(){
    local rc=0
    run || rc=$?
    [[ $rc == 1 ]]
    grep -q "\"reason\":\"$1\"" report.json
    ! grep -Eq 'private-marker|/pressure' report.json report.err || exit 1
}
level(){
    local rc=0
    ./pgmms archive --space >space.json || rc=$?
    [[ $rc == "$2" ]]
    grep -q "\"level\":\"$1\"" space.json
    cat space.json
}
sql a 'CREATE TABLE items(id int PRIMARY KEY, note text)'
./pgmms init --db @a --node A --table public.items >/dev/null
./pgmms invite --db @a | ./pgmms join --db @b --node B --from @a >/dev/null
sql a "INSERT INTO items VALUES(1,'private-marker-1')"
run
sha256sum "$PGMMS_ARCHIVE"/*.pgmms >first.sha
[[ $(wc -l <first.sha) == 1 ]]
level ok 0
base=$(./pgmms baseline --peers @a,@b |grep -oE '"baseline":"[0-9a-f]{64}"' |cut -d'"' -f4)
[[ $base =~ ^[0-9a-f]{64}$ ]]
fill=/pressure/case/fill
dd if=/dev/zero of="$fill" bs=1M count=12 status=none
level warning 0
dd if=/dev/zero of="$fill" bs=1M count=14 status=none
level high 0
dd if=/dev/zero of="$fill" bs=1K count=15600 status=none
level protected 1
./pgmms baseline --peers @a,@b --check "$base" |grep -q '"ok":true'
./pgmms archive --db @a |grep -q '"verified":1'
sql a "INSERT INTO items VALUES(2,'private-marker-2')"
retry archive-space
[[ $(sql a "SELECT count(*) FROM pgmms.outbox") == 2 ]]
[[ $(sql b "SELECT count(*) FROM items") == 1 ]]
[[ $(find "$PGMMS_ARCHIVE" -type f |wc -l) == 2 ]]
sha256sum -c first.sha >/dev/null
echo 'PASS: archive thresholds, existing history readable, new transmission blocked before acknowledgement'
mv "$PGMMS_ARCHIVE" /pressure/case/offline
sql a "INSERT INTO items VALUES(3,'private-marker-3')"
retry archive-unavailable
[[ ! -e "$PGMMS_ARCHIVE" ]]
mv /pressure/case/offline "$PGMMS_ARCHIVE"
truncate -s 0 "$fill"
level ok 0
run
run
sha256sum -c first.sha >/dev/null
[[ $(find "$PGMMS_ARCHIVE" -type f |wc -l) == 4 ]]
for n in a b;do
    [[ $(sql "$n" "SELECT count(*)=3 AND bool_and(note='private-marker-'||id::text)
          AND pgmms.receipts_match() AND (SELECT count(*)=3 FROM pgmms.packets WHERE state='applied') FROM items") == t ]]
done
echo 'PASS: unavailable volume not recreated, retained source writes replayed exactly once after recovery'

# Stop only our disposable cluster once the fourth packet is durable but
# the target still waits for a row write lock. Two rows share one transaction.
sql a "INSERT INTO items VALUES(4,'private-marker-4'),(5,'private-marker-5')"
psql -XqAtw -v ON_ERROR_STOP=1 -d b -c 'BEGIN; LOCK items IN SHARE MODE; SELECT pg_sleep(120)' >locker.log 2>&1 &
locker=$!
wait_lock(){
    for ((i=0;i<150;i++));do
        if [[ $(sql b "SELECT EXISTS(SELECT FROM pg_locks WHERE database=(SELECT oid FROM pg_database
            WHERE datname=current_database()) AND relation='items'::regclass AND $1)") == t ]];then return 0; fi
        sleep 0.1
    done
    return 1
}
wait_lock "mode='ShareLock' AND granted"
./pgmms run --once --peers @a,@b >interrupted.json 2>interrupted.err &
worker=$!
wait_lock "NOT granted"
sha256sum "$PGMMS_ARCHIVE"/*.pgmms >before-crash.sha
[[ $(wc -l <before-crash.sha) == 4 ]]
[[ $(sql b 'SELECT count(*) FROM items') == 3 ]]
kill -KILL "$worker"
rc=0
wait "$worker" 2>/dev/null || rc=$?
[[ $rc == 137 ]]
pg_ctl -D db -m immediate -w stop >/dev/null
wait "$locker" 2>/dev/null || true
pg_ctl -D db -o "-k $root -c listen_addresses=" -l "$root/server.log" -w start >/dev/null
grep -q 'automatic recovery in progress' server.log
[[ $(sql a "SELECT count(*)=5 AND (SELECT count(*)=5 FROM pgmms.outbox) FROM items") == t ]]
[[ $(sql b 'SELECT count(*) FROM items') == 3 ]]
run
run
sha256sum -c before-crash.sha >/dev/null
[[ $(find "$PGMMS_ARCHIVE" -type f |wc -l) == 5 ]]
sha256sum -c <(echo "$base  $PGMMS_ARCHIVE/$base.baseline") >/dev/null
for n in a b; do
    [[ $(sql "$n" "SELECT count(*)=5 AND bool_and(note='private-marker-'||id::text)
       AND pgmms.receipts_match() AND (SELECT count(*)=4 FROM pgmms.packets WHERE state='applied')
       AND (SELECT count(*)=4 FROM pgmms.receipts) FROM items") == t ]]
done
echo 'PASS: killed worker, PostgreSQL crash recovery and atomic replay of the interrupted two-row transaction'
