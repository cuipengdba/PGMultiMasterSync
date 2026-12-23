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
"$bin" join --db other_db --node C --from source_db <ticket_c >/dev/null
[[ $(counts) == '2|2|3' ]]
echo 'PASS: source refusal released target lock, unused invitation admitted C elsewhere'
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
