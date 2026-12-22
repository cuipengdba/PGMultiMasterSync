#!/usr/bin/env bash
# Only the networkless container or three strictly empty dedicated lab DBs.
# Check incompatible column proposals against old writes, including NULL and Unicode.
set -Eeuo pipefail
trap 'echo "shadow test failed line=$LINENO caller=${BASH_LINENO[0]:-main}" >&2' ERR
umask 077
unset PGMMS_ARCHIVE PGMMS_CONTROL
lab=false
bin=${PGMMS:-/opt/pgmms}
sql(){ psql -XqAtw -v ON_ERROR_STOP=1 -d "service=$1" -c "$2"; }
check(){ [[ $(sql "$1" "$2") == t ]] || { echo "failed node=$1 line=${BASH_LINENO[0]}"; exit 1; }; }
reject(){ if "$@" >rejected.log 2>&1; then echo "unexpected success line=${BASH_LINENO[0]}"; exit 1; fi; }
if [[ ${1:-} == --lab ]];then
    [[ $# == 1 && $EUID != 0 && ${CASE_DATABASE:-} =~ ^pgmms_shadow_[a-z0-9]{1,16}$ ]]
    [[ -O . && $(stat -c %a .) == 700 && -r ${PGPASSFILE:-} && -r ${PGSERVICEFILE:-} ]]
    [[ ! -e vault && ! -e report.json && ! -e rejected.log && -z ${PGMMS_PREVIOUS:-} ]]
    lab=true
    seen=' '
    for n in a b c;do
        id=$(sql "$n" "SELECT system_identifier FROM pg_control_system()
           WHERE current_database()='$CASE_DATABASE' AND to_regnamespace('pgmms') IS NULL
           AND NOT EXISTS(SELECT FROM pg_class WHERE relnamespace='public'::regnamespace AND relkind IN ('r','p','v','m','f','S'))")
        [[ $id =~ ^[0-9]+$ && $seen != *" $id "* ]]
        seen+="$id "
        echo "node=$n cluster=$id"
    done
else
    [[ $# == 0 && -f /.dockerenv && $(id -un) == postgres && $(ls /sys/class/net) == lo ]] || exit 64
    root=$(mktemp -d /tmp/shadow.XXXXXXXX)
    cd "$root"
    install -m700 "$bin" pgmms
    bin="$root/pgmms"
    export PGHOST="$root" PGUSER=postgres PGSERVICEFILE="$root/services"
    initdb -D db --no-locale -E UTF8 --auth-local=peer --auth-host=reject >/dev/null
    pg_ctl -D db -o "-k $root -c listen_addresses=" -l "$root/server.log" -w start >/dev/null
    stop(){
        rc=$?
        trap - ERR EXIT
        pg_ctl -D db -m fast -w stop >/dev/null || rc=1
        if ((rc)); then grep -E 'ERROR|FATAL|CONTEXT' server.log | cut -c1-140 | tail -14; fi
        exit "$rc"
    }
    trap stop EXIT
    for n in a b c;do
        createdb "$n"
        printf '[%s]\nhost=%s\ndbname=%s\n' "$n" "$root" "$n" >>"$PGSERVICEFILE"
    done
fi
run(){ "$bin" run --once --peers @a,@b,@c >report.json; }

prior=${PGMMS_PREVIOUS:-$bin}
sql a "CREATE TABLE items(id integer PRIMARY KEY,name varchar(100),remark text,optional text);
    CREATE TABLE counts(id integer PRIMARY KEY,qty integer);
    INSERT INTO items VALUES(1,'initial','first','known'),(2,'ok','second','known'),(3,'safe','third','known');
    INSERT INTO counts VALUES(1,1)"
for t in items counts;do "$prior" init --db @a --node A --table "public.$t" >/dev/null;done
for n in b c;do "$prior" invite --db @a | "$prior" join --db "@$n" --node "${n^^}" --from @a >/dev/null;done
"$prior" run --once --peers @a,@b,@c >/dev/null
for n in a b c;do "$bin" init --db "@$n" --node "${n^^}" --table public.items >/dev/null;done
echo 'ALTER TABLE public.items ALTER COLUMN name TYPE varchar(40);' >001.sql
echo 'ALTER TABLE public.items ALTER COLUMN optional SET NOT NULL;' >002.sql
echo 'ALTER TABLE public.items DROP COLUMN remark;' >003.sql
echo 'ALTER TABLE public.items RENAME COLUMN name TO title;' >005.sql
echo 'ALTER TABLE public.items DROP COLUMN id;' >bad.sql
stage(){ "$bin" migrate --db @a --stage "$1"; }
withdraw(){ "$bin" migrate --db @a --withdraw "$1"; }
reject "$bin" migrate --db @a 001.sql
reject "$bin" migrate --db @a 002.sql
reject "$bin" migrate --db @a 003.sql
reject "$bin" migrate --db @c --stage 001.sql
reject stage bad.sql
reject withdraw 001.sql
check a "SELECT ddl_revision=0 FROM pgmms.mesh"
for p in 001.sql 002.sql 003.sql; do stage "$p"; done
stage 003.sql >retry.json
grep -Eq '"applied": *false' retry.json
"$bin" sync --db @a --peer @b >/dev/null
check b "SELECT count(*)=9 FROM pgmms.shadow_values"
check b "SELECT count(*)=3 AND bool_and(candidate IS NULL AND latest=original) FROM pgmms.shadow_values WHERE plan='003.sql'"
check c "SELECT ddl_revision=0 FROM pgmms.mesh"
# C is disconnected from synchronization. No restrictive DDL was applied
# to its real business table, even after catching up to the proposals.
sql c "UPDATE counts SET qty=2 WHERE id=1; UPDATE items SET name=repeat('甲',52) WHERE id=1"
sql c "UPDATE counts SET qty=3 WHERE id=1"
sql c "UPDATE items SET optional=NULL WHERE id=2"
sql c "UPDATE items SET remark='preserve-me' WHERE id=3"
sql c "INSERT INTO counts VALUES(4,40)"
sql a "INSERT INTO counts VALUES(5,50)"
reject run
reject run
for n in a b; do
    check "$n" "SELECT count(*)=3 FROM pgmms.packets WHERE reason='conversion' AND state='waiting'"
    check "$n" "SELECT count(*)=1 FROM pgmms.packets WHERE reason='predecessor'"
    check "$n" "SELECT qty=1 AND (SELECT name='initial' FROM items WHERE id=1) FROM counts WHERE id=1"
    check "$n" "SELECT count(*)=2 FROM counts WHERE id IN (4,5)"
    reject "$bin" status --db "@$n"
    grep -Eq '"conversion_holds": *3' rejected.log
done
check c "SELECT count(*)=2 FROM pgmms.shadow_values WHERE issue IS NOT NULL AND candidate IS NULL"
check c "SELECT original=to_jsonb(repeat('甲',52)) AND latest=original FROM pgmms.shadow_values WHERE plan='001.sql' AND issue='too_long'"
check c "SELECT original='null'::jsonb FROM pgmms.shadow_values WHERE plan='002.sql' AND issue='required'"
check c "SELECT count(*)=2 FROM counts WHERE id IN (4,5)"
reject "$bin" status --db @c
grep -Eq '"unrepresentable": *2' rejected.log
"$bin" conflicts --db @a >summary.json
if grep -q 'preserve-me\|甲' summary.json;then exit 1;fi
hold=$(sql a "SELECT digest FROM pgmms.schema_holds WHERE rules->>'003.sql'='retiring'")
[[ ${#hold} == 64 ]]
"$bin" conflicts --db @a --export "$hold" >private.json
grep -q 'preserve-me' private.json
grep -q 'retiring' private.json
echo 'PASS: 52 characters, missing required value and retired-field edit retained, independent writes delivered'

# A controlled rename must keep the rule attached to the immutable field.
"$bin" migrate --db @a 005.sql
reject run
check c "SELECT column_name='title' FROM pgmms.proposals WHERE plan='001.sql'"
echo 'ALTER TABLE public.items ALTER COLUMN title TYPE varchar(80);' >004.sql
stage 004.sql
reject withdraw 001.sql
reject run
for n in a b c;do
    check "$n" "SELECT title=repeat('甲',52) AND (SELECT qty=3 FROM counts WHERE id=1) FROM items WHERE id=1"
    check "$n" "SELECT candidate=to_jsonb(repeat('甲',52)) AND latest=candidate AND issue IS NULL
        FROM pgmms.shadow_values WHERE plan='004.sql' AND row_key=jsonb_build_object('id',1)"
done
check a "SELECT count(*)=2 FROM pgmms.packets WHERE reason='conversion'"
withdraw 002.sql
reject run
check b "SELECT optional IS NULL FROM items WHERE id=2"
check b "SELECT count(*)=1 FROM pgmms.packets WHERE reason='conversion'"
withdraw 003.sql
withdraw 003.sql >retry.json
grep -Eq '"applied": *false' retry.json
run
run
[[ $(grep -o '"transactions":0' report.json|wc -l) == 6 ]]
ref=''
for n in a b c;do
    "$bin" status --db "@$n" >status.json
    check "$n" "SELECT remark='preserve-me' FROM items WHERE id=3"
    check "$n" "SELECT count(*)=1 AND min(plan)='004.sql' FROM pgmms.proposals"
    check "$n" "SELECT ddl_revision=7 AND pgmms.ledger_ok() AND pgmms.receipts_match() AND
        NOT EXISTS(SELECT FROM pgmms.packets WHERE state<>'applied' OR digest<>pgmms.digest(body)) FROM pgmms.mesh"
    check "$n" "SELECT character_maximum_length=100 FROM information_schema.columns WHERE table_name='items' AND column_name='title'"
    stamp=$(sql "$n" "SELECT pgmms.sync_digest(),pgmms.digest(jsonb_agg(to_jsonb(p) ORDER BY origin,batch)),
        (SELECT pgmms.digest(jsonb_agg(to_jsonb(v) ORDER BY entity_id,row_key)) FROM pgmms.versions v),
        (SELECT pgmms.digest(jsonb_agg(to_jsonb(i) ORDER BY id)) FROM items i),
        (SELECT pgmms.digest(jsonb_agg(to_jsonb(c) ORDER BY id)) FROM counts c)
        FROM pgmms.packets p")
    echo "restored=$n stamp=$stamp"
    [[ -z $ref || $ref == "$stamp" ]]
    ref=$stamp
done
check a "SELECT count(*)=3 FROM pgmms.schema_holds"
check c "SELECT count(*)=2 FROM pgmms.shadow_values WHERE issue IS NOT NULL AND plan IN ('001.sql','002.sql')"
echo 'PASS: revised width and withdrawals released whole transactions across a rename with no new writes'
if ! $lab;then
    createdb d
    printf '[d]\nhost=%s\ndbname=d\n' "$PGHOST" >>"$PGSERVICEFILE"
    "$bin" invite --db @a | "$bin" join --db @d --from @a --node D >/dev/null
    check d "SELECT count(*)=3 AND bool_and(latest=candidate) FROM pgmms.shadow_values"
    sql d "UPDATE items SET title=repeat('x',81) WHERE id=1"
    reject "$bin" status --db @d
    check d "SELECT original=to_jsonb(repeat('甲',52)) AND latest=to_jsonb(repeat('x',81)) AND candidate IS NULL FROM pgmms.shadow_values WHERE issue='too_long'"
    sql d "DELETE FROM items WHERE id=1"
    check d "SELECT original=to_jsonb(repeat('甲',52)) AND latest IS NULL AND issue IS NULL FROM pgmms.shadow_values WHERE row_key=jsonb_build_object('id',1)"
    echo 'PASS: snapshot rebuilt the active shadow and a later deletion retained its original'
fi
