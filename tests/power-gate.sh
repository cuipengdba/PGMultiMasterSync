#!/usr/bin/env bash
# T11 witness on A. Read the disposable C instance without controlling it.
set -euo pipefail
export LC_ALL=C TZ=UTC PGCONNECT_TIMEOUT=3
[[ $# == 2 && ( $1 == --observe || $1 == --check ) && ( $2 == armed || $2 == armed-again ) ]]
[[ $EUID != 0 && -O . && $(stat -c %a .) == 700 && ${CASE_DATABASE:-} =~ ^pgmms_power_[a-z0-9]{1,16}$ ]]
[[ $PGSERVICEFILE == /* && -r $PGSERVICEFILE && $PGPASSFILE == /* && -r $PGPASSFILE ]]
[[ -z ${PGHOSTADDR:-} && -z ${PGSERVICE:-} ]]
signal=$2
private(){ [[ -f $1 && -O $1 && ! -L $1 ]]; }
absent(){ [[ ! -e $1 && ! -L $1 ]]; }
current_stage(){
    absent offline-again || return 1
    if [[ $signal == armed ]]; then
        absent offline && absent armed-again
    else
        private armed && private armed.proof && private offline
    fi
}
current_stage
private before
mapfile -t baseline <before
[[ ${#baseline[@]} == 3 ]]
IFS='|' read -r _ sender _ _ <<<"${baseline[0]}"
IFS='|' read -r system node group manifest <<<"${baseline[2]}"
[[ $system =~ ^[0-9]+$ && $manifest =~ ^[0-9a-f]{64}$ ]]
# A system identifier survives restart. Bind it to the particular postmaster,
# backend and transaction that reached the probe after checking all effects.
proof=$(psql -XqAtw -v ON_ERROR_STOP=1 -d service=c -v db="$CASE_DATABASE" -v stage="$signal" \
    -v system="$system" -v node="$node" -v grp="$group" -v manifest="$manifest" -v sender="$sender" <<'SQL'
BEGIN READ ONLY;
SET LOCAL statement_timeout='5s';
SET LOCAL lock_timeout='2s';
SET LOCAL timezone='UTC';
SET LOCAL datestyle='ISO, YMD';
SELECT pgmms.digest(jsonb_build_array(:'stage',current_database(),s.system_identifier,n.node_id,
           m.group_id,pg_postmaster_start_time(),to_jsonb(f),p.pid,p.backend_start,p.xact_start,p.backend_xid::text))
FROM pg_stat_activity p,pg_control_system() s,pgmms.node n,pgmms.mesh m,power_probe.first_boot f
WHERE current_database()=:'db' AND s.system_identifier=:'system'::bigint AND n.node_id=:'node'::uuid
  AND m.group_id=:'grp'::uuid AND pgmms.transfer_digest()=:'manifest' AND f.sender=:'sender'::uuid
  AND ((:'stage'='armed' AND f.started=pg_postmaster_start_time() AND f.replay_boot IS NULL)
    OR (:'stage'='armed-again' AND f.twice AND f.started<>pg_postmaster_start_time()
        AND f.replay_boot=pg_postmaster_start_time()))
  AND p.datname=current_database() AND p.backend_type='client backend' AND p.application_name='power-sync'
  AND p.state='active' AND p.backend_xid IS NOT NULL AND p.wait_event='PgSleep'
  AND clock_timestamp()-p.xact_start BETWEEN interval '0' AND interval '90 seconds'
  AND EXISTS (SELECT FROM pg_locks l WHERE l.pid=p.pid AND l.locktype='advisory'
              AND l.classid=1118 AND l.objid=2 AND l.objsubid=2 AND l.granted)
  AND NOT EXISTS (SELECT FROM pg_stat_activity q WHERE q.backend_type='client backend'
                  AND q.pid NOT IN (pg_backend_pid(),p.pid) AND q.state IS DISTINCT FROM 'idle')
  AND (SELECT xmax<>'0'::xid AND qty=7 AND note='old' FROM public.items WHERE id=1)
  AND (SELECT qty=0 FROM public.items WHERE id=2)
  AND (SELECT qty=5 AND note='committed' FROM public.items WHERE id=5)
  AND NOT EXISTS (SELECT FROM public.items WHERE id IN (3,4,7))
  AND NOT EXISTS (SELECT FROM pgmms.receipts WHERE origin=f.sender AND batch=2)
  AND (SELECT count(*)=3 FROM pgmms.outbox);
COMMIT;
SQL
)
[[ $proof =~ ^[0-9a-f]{64}$ ]]
current_stage
if [[ $1 == --observe ]]; then
    absent "$signal" && absent "$signal.proof" || exit 1
    printf '%s\n' "$proof"
else
    private "$signal"
    private "$signal.proof"
    cmp -s "$signal" <(printf '%s\n' "$system")
    cmp -s "$signal.proof" <(printf '%s\n' "$proof")
    echo "PASS T11: $signal matches the live pre-commit transaction"
fi
