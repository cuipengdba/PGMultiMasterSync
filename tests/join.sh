#!/usr/bin/env bash
# Two independent invitations, one destination under two connection names.
set -euo pipefail
umask 077
[[ $# == 0 && -f /.dockerenv && $(id -un) == postgres && $(ls /sys/class/net) == lo ]] || exit 64
cd "$(mktemp -d /tmp/join.XXXXXXXX)"
export PGDATA=$PWD/data PGHOST=$PWD PGPORT=15340 PGUSER=postgres PGSERVICEFILE=$PWD/services
export REAL_PSQL
REAL_PSQL=$(command -v psql)
bin=${PGMMS:-/opt/pgmms}
cleanup(){
    local rc=$?
    touch proceed
    if [[ -n ${first:-} ]]; then wait "$first" || true; fi
    if [[ -s "$PGDATA/postmaster.pid" ]]; then pg_ctl -m fast -w stop >/dev/null || rc=1; fi
    exit "$rc"
}
trap cleanup EXIT
trap 'echo "join contention test failed line=$LINENO" >&2' ERR
initdb --no-locale -E UTF8 --auth-local=peer --auth-host=reject >/dev/null
pg_ctl -l server.log -o "-k $PWD -c listen_addresses=''" -w start >/dev/null
for db in source_db target_db other_db; do createdb "$db"; done
printf '[alias_b]\ndbname=target_db\n' >services
query(){ psql -XqAtw -v ON_ERROR_STOP=1 -d "$1" -c "$2"; }
counts(){ query source_db 'SELECT count(*),count(redeemed_by),(SELECT count(*) FROM pgmms.members) FROM pgmms.invites'; }
query source_db 'CREATE TABLE public.items(id int primary key); INSERT INTO public.items VALUES (17)'
"$bin" init --db source_db --table public.items --node A >/dev/null
"$bin" invite --db source_db >ticket_b
"$bin" invite --db source_db >ticket_c
[[ $(counts) == '2|0|1' ]]

# Pause the first join at its first source call, after checking the target.
# Do not read or copy the SQL or invitation on stdin.
mkdir pause
cat >pause/psql <<'END'
#!/usr/bin/env bash
set -euo pipefail
if [[ " $* " == *" -d source_db "* && ! -e waiting ]]; then
    touch waiting
    for n in {1..600}; do
        if [[ -e proceed ]]; then break; fi
        sleep .1
    done
    [[ -e proceed ]] || exit 90
fi
exec "$REAL_PSQL" "$@"
END
chmod 700 pause/psql
PATH="$PWD/pause:$PATH" "$bin" join --db target_db --node B --from source_db <ticket_b >b.out 2>b.err &
first=$!
for n in {1..300}; do
    if [[ -e waiting ]]; then break; fi
    sleep .1
done
[[ -e waiting ]]
"$bin" join --check --db @alias_b --from source_db >report
grep -q '"ok":true' report
rc_c=0
timeout 25s "$bin" join --db @alias_b --node C --from source_db <ticket_c >c.out 2>c.err || rc_c=$?
mid=$(counts)
touch proceed
rc_b=0
wait "$first" || rc_b=$?
first=''
after=$(counts)
echo "join results first=$rc_b second=$rc_c counts during=$mid after=$after"
[[ $rc_b == 0 && $rc_c == 1 && $mid == '2|0|1' && $after == '2|1|2' ]]
grep -q 'join target busy' c.err
[[ ! -s c.out && $(query target_db 'SELECT node_name FROM pgmms.node') == B ]]
[[ $(query target_db 'SELECT id FROM public.items') == 17 ]]
if grep -Fq -f ticket_b -f ticket_c *.out *.err report || grep -Eq 'alias_b|source_db|target_db' c.err; then exit 1; fi
echo 'PASS: same target under two names admitted one join, competing ticket intact'

# Source rejection must end the target transaction and release its lock.
rc=0
"$bin" join --db other_db --node C --from source_db <ticket_b >retry.out 2>retry.err || rc=$?
[[ $rc == 1 && $(counts) == '2|1|2' ]]
[[ $(query other_db "SELECT to_regnamespace('pgmms') IS NULL AND pg_try_advisory_xact_lock(hashtextextended('PGMultiMasterSync/init',0))") == t ]]
# Forward the preflight line, then discard only the final reply. PostgreSQL
# must still finish the original transaction successfully.
mkdir lost
cat >lost/psql <<'END'
#!/usr/bin/env bash
set -euo pipefail
if [[ " $* " == *" -d other_db "* ]]; then
    "$REAL_PSQL" "$@" | {
        IFS= read -r line
        printf '%s\n' "$line"
        IFS= read -r receipt
        [[ $receipt == *'"initialized"'* ]]
    }
    touch discarded
else
    exec "$REAL_PSQL" "$@"
fi
END
chmod 700 lost/psql
rc=0
PATH="$PWD/lost:$PATH" "$bin" join --db other_db --node C --from source_db <ticket_c >lost.out 2>lost.err || rc=$?
[[ $rc == 1 && -f discarded && ! -s lost.out && $(counts) == '2|2|3' ]]
grep -q 'join installation unconfirmed after snapshot' lost.err
[[ $(query other_db 'SELECT node_name FROM pgmms.node') == C ]]
echo 'PASS: source refusal released target lock, unused invitation admitted C elsewhere'
echo 'PASS: target committed, final installation reply deliberately lost'

verify(){
    local expected=$1 db=$2 label=$3 source=${4:-source_db} ok=false want=1 got=0
    if [[ $expected == matched ]]; then ok=true; want=0; fi
    PGOPTIONS='-c default_transaction_read_only=on' "$bin" join --verify --db "$db" --from "$source" --node "$label" \
        </dev/null >verify.out 2>verify.err || got=$?
    if [[ $got != "$want" ]]; then echo "expected $expected exit $want got $got" >&2; return 1; fi
    [[ ! -s verify.err && $(cat verify.out) == "{\"ok\":$ok,\"state\":\"$expected\"}" ]]
}
verify matched other_db C
verify matched @alias_b B
verify mismatch @alias_b C
verify mismatch other_db C @alias_b
verify unknown missing_db C
createdb empty_db
verify source_only empty_db C
verify unassigned empty_db D
query empty_db 'CREATE SCHEMA pgmms'
verify unknown empty_db C
[[ $(counts) == '2|2|3' ]]
echo 'PASS: read-only join verification identified committed membership, missing target, wrong service and unknown metadata'
query target_db 'INSERT INTO public.items VALUES (20)'
query other_db 'INSERT INTO public.items VALUES (30)'
"$bin" run --once --peers source_db,target_db,other_db >round
"$bin" run --once --peers source_db,target_db,other_db >idle
[[ $(grep -o '"transactions":0' idle |wc -l) == 6 ]]
for n in source_db target_db other_db; do
    [[ $(query "$n" "SELECT string_agg(id::text,',' ORDER BY id) FROM public.items") == 17,20,30 ]]
    [[ $(query "$n" 'SELECT count(*)=3 FROM pgmms.members') == t ]]
done
echo 'PASS: three real members converged, all six directions idle'

# Change only disposable metadata after checking all data paths.
query other_db "UPDATE pgmms.members SET state='isolated' WHERE label='C'"
verify inactive other_db C
[[ $(query other_db "SELECT state FROM pgmms.members WHERE label='C'") == isolated ]]
query other_db "UPDATE pgmms.members SET state='active' WHERE label='C'"
query source_db "UPDATE pgmms.invites SET redeemed_by=NULL WHERE redeemed_by=(SELECT member_id FROM pgmms.members WHERE label='C')"
verify mismatch other_db C
[[ $(counts) == '2|1|3' ]]
echo 'PASS: inactive member and missing redemption rejected without metadata edits'
