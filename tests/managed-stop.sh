#!/usr/bin/env bash
# Exercise the packaged stop command against disposable, socket-only PG18 servers.
set -Eeuo pipefail
umask 077
[[ $# == 0 && -f /.dockerenv && $(id -un) == postgres && $(ls /sys/class/net) == lo ]] || exit 64
ctl=$(command -v pg_ctl)
manager=/bundle/deploy/pgactive/managed.sh
root=$(mktemp -d /tmp/stop.XXXXXXXX)
cd "$root"
base=$root/relays
mkdir -m700 -p "$base/g1" "$base/g2" fault
nodes=(g1/ta g1/tb g1/tc g2/ta)
cleanup(){
    local rc=$? n
    trap - EXIT
    for n in "${nodes[@]}"; do
        if [[ -f $base/$n/postmaster.pid ]]; then
            "$ctl" -D "$base/$n" -m fast -w -t 60 stop >/dev/null || rc=1
        fi
    done
    exit "$rc"
}
trap cleanup EXIT
trap 'echo "stop test failed at line $LINENO" >&2' ERR
start(){
    local d=$base/$1
    "$ctl" -D "$d" -l "$d.log" -o "-c listen_addresses= -k $d -c shared_buffers=16MB" -w -t 60 start >/dev/null
}
for n in "${nodes[@]}"; do
    d=$base/$n
    initdb -D "$d" --no-locale -E UTF8 --auth-local=peer --auth-host=reject >/dev/null
    LC_ALL=C pg_controldata "$d" | awk '/^Database system identifier:/{print $NF}' >"$d.pgid"
    start "$n"
done
# Hold one pg_ctl result until the other three requests have arrived. Model a
# timeout by returning failure for this one target, leaving its server alive.
ln -s "$ctl" fault/real-ctl
cat >fault/pg_ctl <<'SH'
#!/usr/bin/env bash
set -euo pipefail
[[ $1 == -D && $2 == "$PWD"/relays/g[12]/t[abc] && ${*:3} == '-m fast -w -t 240 stop' ]]
if flock -n "$PWD/relays" true; then
    echo 'controller lock was released before pg_ctl returned' >&2
    exit 1
fi
tag=${2#"$PWD/relays/"}
touch "fault/${tag/\//-}.requested"
if [[ $tag == g2/ta ]]; then
    for ((i=0; i<100; i++)); do
        if [[ -f fault/g1-ta.requested && -f fault/g1-tb.requested && -f fault/g1-tc.requested ]]; then
            touch fault/overlap
            break
        fi
        sleep .05
    done
    exit 1
fi
exec "$PWD/fault/real-ctl" "$@"
SH
chmod 700 fault/pg_ctl
echo 'pgmms-v1 building 2' >"$base/state"
if PATH="$root/fault:$PATH" bash "$manager" stop "$base" >stop.log 2>&1; then
    echo 'stop failure was hidden' >&2
    exit 1
fi
[[ -f fault/overlap && -f $base/g2/ta/postmaster.pid ]]
grep -q 'transport shutdown incomplete' stop.log
for n in ta tb tc; do [[ ! -e $base/g1/$n/postmaster.pid ]]; done
[[ $(cat "$base/state") == 'pgmms-v1 building 2' ]]
echo 'PASS: blocked stop did not prevent shutdown of all three previous-generation servers'
bash "$manager" stop "$base"
bash "$manager" stop "$base"
for n in "${nodes[@]}"; do
    [[ ! -e $base/$n/postmaster.pid && ! -e $base/$n.retired ]]
done
echo 'PASS: repeated stop finished without retiring or creating relays'

echo 'pgmms-v1 active 1' >"$base/state"
for n in ta tb tc; do start "g1/$n"; done
cp "$base/g1/tc.pgid" "$root/id"
printf '0\n' >"$base/g1/tc.pgid"
if bash "$manager" stop "$base" >identity.log 2>&1; then exit 1; fi
grep -q 'system identifier mismatch' identity.log
for n in ta tb tc; do "$ctl" -D "$base/g1/$n" status >/dev/null; done
cp "$root/id" "$base/g1/tc.pgid"
bash "$manager" stop "$base"
for n in ta tb tc; do [[ ! -e $base/g1/$n/postmaster.pid ]]; done
echo 'PASS: mismatched final identity refused before stopping any active relay'
