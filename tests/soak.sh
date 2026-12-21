#!/usr/bin/env bash
# Three clean, dedicated lab databases. No business database or credentials
# in command-line arguments. Stop on the first discrepancy or scheduling gap.
set -euo pipefail
umask 077
duration=${SOAK_SECONDS:-259200}
interval=${SOAK_INTERVAL:-60}
database=${SOAK_DATABASE:-pgmms_soak}
[[ $database =~ ^pgmms_soak(_[a-z0-9]{1,24})?$ ]] || exit 2
[[ $duration =~ ^[1-9][0-9]*$ && $interval =~ ^[1-9][0-9]*$ ]] || exit 2
(( interval>=5 && interval<=300 )) || exit 2
export PGCONNECT_TIMEOUT=5
: "${PGSERVICEFILE:?provide a dedicated lab service file}"
: "${PGPASSFILE:?provide a lab password file}"
BIN=$(command -v pgmms)
hash=$(sha256sum "$BIN" | cut -d' ' -f1)
relay_dir=${SOAK_RELAY_DIR:-}
route=direct
if [[ -n $relay_dir ]]; then
    [[ $relay_dir == /* && ! -e $relay_dir && ! -L $relay_dir ]] || exit 2
    manager=$(cd "$(dirname "$0")/../deploy/pgactive" && pwd)/managed.sh
    relay_hash=$(sha256sum "$manager" "$(dirname "$manager")/relay.sql")
    printf '%s\n' "$relay_hash"
    export PGMMS="$BIN" PGMMS_PEERS=@soak_a,@soak_b,@soak_c
    route=pgactive
fi
db(){ psql -X -w -qAt -v ON_ERROR_STOP=1 -d "service=soak_$1" -c "$2"; }
echo "version=$("$BIN" version) binary=$hash duration=$duration interval=$interval database=$database route=$route"
io_total(){
    if [[ -r /proc/pressure/io ]]; then
        awk '/^full /{sub(/^total=/,"",$NF);print $NF}' /proc/pressure/io
    else
        echo unavailable
    fi
}
phase=preflight
round=0
start=$SECONDS
trap 'rc=$?; echo "finish=$(date -u +%FT%TZ) seconds=$((SECONDS-start)) rounds=$round phase=$phase exit=$rc io_full_us=$(io_total)"' EXIT
declare -A ids
for n in a b c; do
    [[ $(db "$n" 'SELECT current_database()') == "$database" ]]
    [[ $(db "$n" "SELECT NOT EXISTS (SELECT FROM pg_namespace WHERE nspname='pgmms') AND NOT EXISTS (SELECT FROM pg_class WHERE relnamespace='public'::regnamespace AND relkind IN ('r','p','v','m','S','f'))") == t ]]
    id=$(db "$n" 'SELECT system_identifier FROM pg_control_system()')
    [[ $id =~ ^[0-9]+$ && ! -v ids[$id] ]]
    ids[$id]=$n
    echo "guest=$n postgres=$(db "$n" 'SHOW server_version') cluster=$id"
done
phase=bootstrap
db a 'CREATE TABLE public.probes(site text, seq bigint, value text NOT NULL, PRIMARY KEY(site,seq))'
"$BIN" init --db @soak_a --node A --table public.probes
for n in b c; do
    "$BIN" invite --db @soak_a | "$BIN" join --db "@soak_$n" --from @soak_a --node "${n^^}"
done
if [[ -n $relay_dir ]]; then
    # Provisioning creates three data directories before the clock starts.
    # Keep the same 100-second sync budget for the warm-up and every sample.
    phase=provision
    timeout 600 bash "$manager" once "$relay_dir" >provision.json
    [[ $(cat "$relay_dir/state") == 'pgmms-v1 active 1' ]]
fi
phase=warmup
reconcile(){
    if [[ -n $relay_dir ]]; then
        timeout 100 bash "$manager" once "$relay_dir" >round.json
    else
        timeout 100 "$BIN" run --peers @soak_a,@soak_b,@soak_c --once >round.json
    fi
    if ((round>0)); then
        local count
        count=$(grep -o "\"path\":\"$route\"" round.json | wc -l || :)
        [[ $count == 6 ]] || { echo "unexpected route round=$round expected=$route paths=$count"; exit 1; }
    fi
}
reconcile
start=$SECONDS
last=$start
echo "start=$(date -u +%FT%TZ) io_full_us=$(io_total)"
while true; do
    phase=schedule
    now=$SECONDS
    (( now-last<=interval+120 )) || { echo "sampling gap"; exit 1; }
    last=$now
    round=$((round+1))
    for n in a b c; do
        phase=write_$n
        db "$n" "BEGIN;
          INSERT INTO probes VALUES('$n',$round,'initial'),('$n',-$round,'temporary');
          UPDATE probes SET value=md5(site || seq::text) WHERE site='$n' AND seq=$round;
          DELETE FROM probes WHERE site='$n' AND seq=-$round;
          COMMIT;"
    done
    phase=sync
    sync_start=$SECONDS
    reconcile
    sync_s=$((SECONDS-sync_start))
    digest=''
    for n in a b c; do
        phase=verify_$n
        state=$(db "$n" "SELECT count(*), count(*) FILTER (WHERE site NOT IN ('a','b','c') OR seq NOT BETWEEN 1 AND $round OR value<>md5(site||seq::text)),
           (SELECT count(*) FROM pgmms.packets WHERE state<>'applied'),
           (SELECT count(*) FROM pgmms.packets), (SELECT count(*) FROM pgmms.outbox),
           md5(string_agg(site||seq::text||value,chr(10) ORDER BY site,seq)) FROM probes")
        want="$((round*3))|0|0|$((round*3))|$((round*4))|"
        if [[ $state != "$want"* || ( -n $digest && $state != "$digest" ) ]]; then
            echo "divergence round=$round guest=$n state=$state"
            exit 1
        fi
        digest=$state
    done
    echo "utc=$(date -u +%FT%TZ) round=$round elapsed=$((SECONDS-start)) round_s=$((SECONDS-now)) sync_s=$sync_s io_full_us=$(io_total) state=$digest"
    phase=sleep
    if (( SECONDS-start>=duration ));then break;fi
    delay=$((interval-(SECONDS-now)))
    if ((delay>0));then sleep "$delay";fi
done
phase=checksum
[[ $(sha256sum "$BIN" | cut -d' ' -f1) == "$hash" ]]
if [[ -n $relay_dir ]]; then
    [[ $(sha256sum "$manager" "$(dirname "$manager")/relay.sql") == "$relay_hash" ]]
fi
phase=complete
echo 'PASS: configured duration and data checks complete'
