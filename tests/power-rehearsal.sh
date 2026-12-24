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
args=(--lab)
if [[ $# == 1 && $1 == --repeat ]]; then
    export POWER_VOLUME=/power
    args+=(--repeat)
else
    [[ $# == 0 ]]
fi
bash /tests/power.sh "${args[@]}" &
pid=$!
interrupt(){
    local suffix=$1
    until [[ -s armed$suffix ]]; do kill -0 "$pid"; sleep 1; done
    [[ $(psql -XqAtw -d service=c -c "SELECT system_identifier FROM pg_control_system()
        WHERE (SELECT count(*)=1 FROM pg_stat_activity WHERE datname=current_database()
          AND application_name='power-sync' AND backend_xid IS NOT NULL AND wait_event='PgSleep')") == "$(cat "armed$suffix")" ]]
    local signal=armed$suffix
    # Exercise rejection in an isolated copy. The real witness stays intact.
    local bad
    bad=$(mktemp -d "$dir/rejected.XXXXXXXX")
    cp before "$signal" "$bad/"
    if [[ -n $suffix ]]; then
        cp armed armed.proof offline "$bad/"
        cp armed.proof "$bad/$signal.proof"
        ! cmp -s armed.proof "$signal.proof" || exit 1
    else
        printf '%064d\n' 0 >"$bad/$signal.proof"
    fi
    if (cd "$bad" && bash /tests/power-gate.sh --check "$signal"); then exit 1; fi
    echo "PASS T11: $signal rejected a mismatched transaction proof"
    bash /tests/power-gate.sh --check "$signal"
    pg_ctl -D c -m immediate -w stop >/dev/null
    until [[ -f offline$suffix ]]; do kill -0 "$pid"; sleep 1; done
    start c
}
interrupt ''
if [[ $# == 1 ]]; then interrupt -again; fi
wait "$pid"
[[ $(grep -c 'automatic recovery in progress' c.log) == "$((1+$#))" ]]
[[ $(grep -c 'power probe verified initial pre-commit state' c.log) == 1 ]]
[[ $(grep -c 'power probe verified retry before second interruption' c.log) == "$#" ]]
[[ $(grep -c 'power probe verified replay after restart' c.log) == 1 ]]
grep -E 'power probe verified|automatic recovery in progress|redo starts|redo done' c.log
for n in a b c; do
    pg_ctl -D "$n" -m fast -w stop >/dev/null
    pg_checksums --check -D "$n" >"$n.checksums"
    grep -Eq '^Bad checksums: +0$' "$n.checksums"
    echo "PASS T11: $n offline checksums clean"
done
echo 'PASS: independent cluster rehearsal complete'
