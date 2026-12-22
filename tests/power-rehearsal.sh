#!/usr/bin/env bash
# CI exercises the same transaction boundary without a hypervisor.
# Only the new socket-only instance C is stopped, never a host service.
set -euo pipefail
umask 077
[[ -f /.dockerenv && $(id -un) == postgres && $(ls /sys/class/net) == lo ]]
export PGUSER=postgres PGCONNECT_TIMEOUT=3 CASE_DATABASE=pgmms_power_ci
dir=$(mktemp -d /tmp/power.XXXXXXXX)
cd "$dir"
export PATH=/usr/lib/postgresql/18/bin:$PATH PGSERVICEFILE="$dir/services" PGPASSFILE="$dir/pgpass" PGHOST="$dir" PGMMS="/opt/pgmms"
touch pgpass
start(){ pg_ctl -D "$1" -l "$dir/$1.log" -t 150 -w start >/dev/null; }
cleanup(){
    rc=$?
    trap - EXIT
    set +e
    for n in a b c;do
        if [[ -s "$n/postmaster.pid" ]];then pg_ctl -D "$n" -m fast -w stop >/dev/null || rc=1;fi
        if ((rc));then grep -E 'ERROR|FATAL|PANIC' "$n.log"|head -5;fi
    done
    if ((rc)) && [[ -f rounds.jsonl ]];then tail -1 rounds.jsonl|cut -c 1-160;fi
    exit "$rc"
}
trap cleanup EXIT
port=15441
for n in a b c;do
    initdb -D "$n" --no-locale -E UTF8 --auth-local=trust --auth-host=reject --data-checksums >/dev/null
    printf "listen_addresses=''\nunix_socket_directories='%s'\nport=%s\n" "$dir" "$port" >>"$n/postgresql.conf"
    printf '[%s]\nhost=%s\nport=%s\ndbname=%s\n' "$n" "$dir" "$port" "$CASE_DATABASE" >>services
    start "$n"
    createdb -p "$port" "$CASE_DATABASE"
    port=$((port+1))
done
bash /tests/power.sh --lab &
pid=$!
until [[ -s armed ]];do kill -0 "$pid";sleep 1;done
[[ $(psql -XqAtw -d service=c -c 'SELECT system_identifier FROM pg_control_system()') == "$(cat armed)" ]]
pg_ctl -D c -m immediate -w stop >/dev/null
until [[ -f offline ]];do kill -0 "$pid";sleep 1;done
start c
grep -q 'automatic recovery in progress' c.log
wait "$pid"
grep -q 'power probe verified initial pre-commit state' c.log
grep -q 'power probe verified replay after restart' c.log
grep -E 'power probe verified|automatic recovery in progress|redo starts|redo done' c.log
echo 'PASS: independent cluster rehearsal complete'
