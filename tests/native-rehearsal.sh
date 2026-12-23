#!/usr/bin/env bash
# Exercise the same T12 controller and server commands over loopback only.
set -Eeuo pipefail
umask 077
[[ $# == 0 && -f /.dockerenv && $(id -un) == postgres && $(ls /sys/class/net) == lo ]] || exit 64
export PATH=/usr/lib/postgresql/18/bin:$PATH LC_ALL=C TZ=UTC
script=$(cd "$(dirname "$0")" && pwd -P)/native.sh
root=$(mktemp -d /tmp/native_tcp.XXXXXXXX)
cd "$root"
export CASE_DATABASE=pgmms_native_ci CASE_A=127.0.0.2 CASE_B=127.0.0.3 CASE_C=127.0.0.1
export CASE_KEY=$root/key PGMMS=/opt/pgmms
key(){ od -An -N32 -tx1 /dev/urandom | tr -d ' \n'; echo; }
key >key
key >wrong
mkdir -m700 a b
declare -A workers
cleanup(){
    local rc=$? n
    trap - EXIT
    for n in a b; do
        if [[ -n ${workers[$n]:-} ]]; then
            touch "$n/stop"
            wait "${workers[$n]}" || rc=1
            [[ ! -f $n/db/postmaster.pid ]] || rc=1
        fi
    done
    exit "$rc"
}
trap cleanup EXIT
for n in a b; do
    (cd "$n" && exec bash "$script" --serve "$n") &
    workers[$n]=$!
done
for n in a b; do
    for i in {1..300}; do
        [[ -f $n/ready ]] && break
        kill -0 "${workers[$n]}"
        sleep .2
    done
    [[ -f $n/ready ]]
done
reject(){
    local name=$1
    shift
    mkdir -m700 "$name"
    if (cd "$name" && env "$@" bash "$script" --lab) >"$name.log" 2>&1; then
        echo "unexpected success: $name" >&2
        exit 1
    fi
    if grep -q 'PASS T12: TCP preflight' "$name.log"; then exit 1; fi
}
CASE_ID_A=$(cat a/identity)
CASE_ID_B=$(cat b/identity)
export CASE_ID_A CASE_ID_B
reject alias CASE_A="$CASE_B"
reject external CASE_A=203.0.113.5
reject invalid CASE_A=127.0.0.256
reject mislabeled CASE_ID_B=1
grep -q 'T12 refused service b' mislabeled.log
reject wrong_client CASE_C=127.0.0.4
grep -q 'T12 refused service a' wrong_client.log
chmod 644 wrong
reject permissions CASE_KEY="$root/wrong"
[[ ! -e permissions/pgpass ]]
chmod 600 wrong
[[ ! -e alias/pgpass && ! -e external/pgpass && ! -e invalid/pgpass ]]
echo 'PASS T12: rejected malformed and public addresses, untrusted file mode, wrong identity and controller'
reject swapped CASE_A="$CASE_B" CASE_B="$CASE_A"
grep -q 'T12 refused service a' swapped.log
reject auth CASE_KEY="$root/wrong"
grep -q 'password authentication failed' auth.log
export PGPASSFILE=$root/a/pgpass
sql(){ psql -XqAtw -v ON_ERROR_STOP=1 -U pgmms_native -p 17512 -h "$1" -d "$2" -c "$3"; }
sql "$CASE_B" "${CASE_DATABASE}_next" 'CREATE TABLE occupied(id int)'
reject occupied
grep -q 'T12 refused service new_b' occupied.log
for ip in "$CASE_A" "$CASE_B"; do
    [[ $(sql "$ip" "$CASE_DATABASE" "SELECT to_regclass('public.items') IS NULL AND to_regnamespace('pgmms') IS NULL
        AND NOT EXISTS(SELECT FROM pg_extension WHERE extname='pgactive')") == t ]]
done
[[ $(sql "$CASE_A" "${CASE_DATABASE}_probe" "SELECT to_regclass('public.items') IS NULL") == t ]]
sql "$CASE_B" "${CASE_DATABASE}_next" 'DROP TABLE occupied'
echo 'PASS T12: alias, swapped endpoints, incorrect key and occupied successor rejected before registration'
mkdir -m700 controller
(cd controller && bash "$script" --lab) 2>&1 | tee controller.log
grep -Fxq "PASS T12: TCP preflight verified four empty databases, SCRAM and distinct systems a=$(cat a/identity) b=$(cat b/identity)" controller.log
reject used
grep -q 'T12 refused service a' used.log
if grep -Fq -f key controller/services a/server.log b/server.log *.log; then exit 1; fi
echo 'PASS T12: identities matched, reuse blocked, no test key in service definitions or logs'
