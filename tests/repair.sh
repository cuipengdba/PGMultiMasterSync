#!/usr/bin/env bash
# Only the networkless container or three empty, dedicated lab databases.
set -Eeuo pipefail
trap 'echo "repair failed line=$LINENO" >&2' ERR
umask 077
bin=${PGMMS:-/opt/pgmms}
unset PGMMS_ARCHIVE PGMMS_CONTROL PGMMS_BASELINE
sql(){ psql -XqAtw -v ON_ERROR_STOP=1 -d "service=$1" -c "$2"; }
if [[ ${1:-} == --lab ]]; then
    [[ $# == 1 && $EUID != 0 && ${CASE_DATABASE:-} =~ ^pgmms_repair_[a-z0-9]{1,16}$ ]]
    [[ -O . && $(stat -c %a .) == 700 && -r ${PGPASSFILE:-} && -r ${PGSERVICEFILE:-} ]]
    [[ ! -e archive && ! -e report && ! -e previous && ! -e old && ! -e rejected ]]
    seen=' '
    for n in a b c; do
        id=$(sql "$n" "SELECT system_identifier FROM pg_control_system()
           WHERE current_database()='$CASE_DATABASE' AND to_regnamespace('pgmms') IS NULL
           AND NOT EXISTS(SELECT FROM pg_class WHERE relnamespace='public'::regnamespace AND relkind IN ('r','p','v','m','f','S'))")
        [[ $id =~ ^[0-9]+$ && $seen != *" $id "* ]]
        seen+="$id "
        echo "node=$n cluster=$id"
    done
else
    [[ $# == 0 && -f /.dockerenv && $(id -un) == postgres && $(ls /sys/class/net) == lo ]] || exit 64
    export PGUSER=postgres
    PGHOST=$(mktemp -d /tmp/repair.XXXXXXXX)
    export PGHOST
    cd "$PGHOST"
    export PGPORT=15893 PGSERVICEFILE="$PWD/services" PGCONNECT_TIMEOUT=4
    initdb -D db --no-locale -E UTF8 --auth-local=peer --auth-host=reject >/dev/null
    pg_ctl -D db -o "-k $PGHOST -p $PGPORT -c listen_addresses=" -l "$PGHOST/server.log" -w start >/dev/null
    trap 'pg_ctl -D db -m fast -w stop >/dev/null' EXIT
    for n in a b c; do
        createdb "$n"
        printf '[%s]\nhost=%s\nport=%s\ndbname=%s\n' "$n" "$PGHOST" "$PGPORT" "$n" >>"$PGSERVICEFILE"
    done
fi
pg(){ "$bin" "$@"; }
run(){ pg run --once --peers @a,@b,@c >report; }
reject(){ if "$@" >rejected 2>&1; then echo "unexpected success line=${BASH_LINENO[0]}"; exit 1; fi; }
pg version
if [[ -n ${PGMMS_PREVIOUS:-} ]]; then
    [[ $# == 0 ]]
    for n in d e; do
        createdb "$n"
        printf '[%s]\nhost=%s\nport=%s\ndbname=%s\n' "$n" "$PGHOST" "$PGPORT" "$n" >>"$PGSERVICEFILE"
    done
    sql d 'CREATE TABLE previous_items(id int PRIMARY KEY)'
    "$PGMMS_PREVIOUS" init --db @d --node D --table public.previous_items >/dev/null
    sql d 'INSERT INTO previous_items VALUES (1),(2)'
    "$PGMMS_PREVIOUS" invite --db @d|"$PGMMS_PREVIOUS" join --db @e --from @d --node E >/dev/null
    [[ $(sql d 'SELECT count(*) FROM pgmms.receipts') == 1 ]]
    sql d 'CREATE TABLE saved AS WITH gone AS (DELETE FROM pgmms.packets RETURNING *) SELECT * FROM gone'
    reject pg init --db @d --node D --table public.previous_items
    [[ $(sql d "SELECT count(*) FROM pg_attribute WHERE attrelid='pgmms.receipts'::regclass AND attname='event_ids'") == 0 ]]
    sql d 'INSERT INTO pgmms.packets TABLE saved; DROP TABLE saved'
    for n in d e; do
        pg init --db "@$n" --node "${n^^}" --table public.previous_items >/dev/null
        [[ $(sql "$n" 'SELECT event_ids=ARRAY[1,2]::bigint[] AND pgmms.receipts_match() FROM pgmms.receipts') == t ]]
    done
    pg sync --db @d --peer @e >/dev/null
    echo 'PASS: original receipts upgraded with exact positions, incomplete history rolled the upgrade back'
fi
sql a "CREATE TABLE items(id int PRIMARY KEY,note text);
       INSERT INTO items SELECT i,'private-value' FROM generate_series(1,7) i;
       CREATE TABLE tags(tenant int,label text,qty numeric(28,6),PRIMARY KEY(tenant,label));
       INSERT INTO tags VALUES(1,'private-key',123456789123456789.123400)"
for t in items tags; do pg init --db @a --node A --table "public.$t" >/dev/null;done
for n in b c; do pg invite --db @a |pg join --db "@$n" --from @a --node "${n^^}" >/dev/null; done
run
mkdir -m700 archive
base(){ pg baseline --peers @a,@b,@c --dir "$PWD/archive" "$@"; }
capture(){ base |grep -oE '"baseline":"[0-9a-f]{64}"' |cut -d'"' -f4; }
id=$(capture)
[[ $id =~ ^[0-9a-f]{64}$ ]]
sql c "INSERT INTO items VALUES(11,'C-only'); DELETE FROM items WHERE id=3"
sql a "UPDATE items SET note=repeat('private-large',10000) WHERE id=1; DELETE FROM items WHERE id=2;
       INSERT INTO items VALUES(9,'private-source'); UPDATE tags SET qty=42.125 WHERE tenant=1"
sql a "INSERT INTO items VALUES(10,'second-batch')"
pg sync --db @a --peer @b >/dev/null
digests=$(sql a "SELECT string_agg(digest,',' ORDER BY batch) FROM pgmms.packets")
[[ $digests =~ ^[a-f0-9]{64},[a-f0-9]{64}$ ]]
for n in a b; do sql "$n" 'DELETE FROM pgmms.packets'; done
sql a "DELETE FROM pgmms.outbox"
export PGMMS_ARCHIVE="$PWD/archive"
reject run
[[ $(find archive -name '*.pgmms' |wc -l) == 0 ]]
reject pg run --once --peers @a,@b,@c --baseline "$(printf '%064d' 0)"
[[ $(find archive -name '*.pgmms' |wc -l) == 0 ]]
echo 'PASS: ordinary sync and unknown baseline preserved the unproven gap'
# The only old image of key 2 is on C. A missing deletion record
# cannot be interpreted as authorization for destructive replay.
sql a "CREATE TABLE held AS WITH moved AS (
    DELETE FROM pgmms.versions WHERE row_key=jsonb_build_object('id',2) RETURNING *) SELECT * FROM moved"
reject pg run --once --peers @a,@b,@c --baseline "$id"
[[ $(find archive -name '*.pgmms' |wc -l) == 0 ]]
[[ $(sql c 'SELECT count(*) FROM items WHERE id=2') == 1 ]]
sql a "INSERT INTO pgmms.versions TABLE held; DROP TABLE held"
echo 'PASS: incomplete deletion evidence rejected both batches, C retained its row'
export REAL_PSQL
REAL_PSQL=$(command -v psql)
mkdir -m700 fault
cat >fault/psql <<'SH'
#!/usr/bin/env bash
set -eu
cat >incoming
if grep -Fq 'DO $restore$' incoming; then
    touch interrupted
    exit 79
fi
exec "$REAL_PSQL" "$@" <incoming
SH
chmod 700 fault/psql
PATH="$PWD/fault:$PATH" reject pg run --once --peers @a,@b,@c --baseline "$id"
[[ -f interrupted && $(find archive -name '*.pgmms'|wc -l) == 2 ]]
for digest in ${digests//,/ }; do
    [[ $(sha256sum "archive/$digest.pgmms"|cut -d' ' -f1) == "$digest" ]]
done
for n in a b; do [[ $(sql "$n" 'SELECT count(*) FROM pgmms.packets') == 0 ]]; done
echo 'PASS: exactly two receipt-verified bodies durable before interrupted database restoration'
sql b "UPDATE items SET note='later' WHERE id=7"
export PGMMS_BASELINE="$id"
run
grep -q '"restored":4' report
for n in a b c; do
    [[ $(sql "$n" "SELECT pgmms.receipts_match() AND count(*)=8 AND
        count(*) FILTER (WHERE id IN (2,3))=0 AND count(*) FILTER (WHERE id IN (9,10,11))=3
        AND (SELECT length(note)=130000 FROM items WHERE id=1)
        AND (SELECT note='later' FROM items WHERE id=7)
        AND (SELECT qty=42.125 FROM tags WHERE tenant=1)
        AND (SELECT count(*) FROM pgmms.versions WHERE deleted)=2
        AND (SELECT count(*) FROM pgmms.packets)=4 FROM items") == t ]]
done
base --check "$id" >report
grep -q '"ok":true' report
run
if grep -Eq 'private-|restored|baseline_retry|"transactions":[1-9]' report;then exit 1;fi
echo 'PASS: cross-table replay preserved offline insertion, both deletes and later write, idle retry'

# A different writer edits a row and a composite key that already have
# other writers in their parent clocks. No manual archive step is used.
id=$(capture)
unset PGMMS_ARCHIVE PGMMS_BASELINE
sql b "UPDATE items SET note='from-B' WHERE id=11; UPDATE tags SET qty=7.625 WHERE tenant=1"
pg sync --db @a --peer @b >/dev/null
lose(){
    local writer=$1
    ref=$(sql "$writer" "SELECT digest FROM pgmms.packets,pgmms.node WHERE origin=node_id ORDER BY batch DESC LIMIT 1")
    [[ $ref =~ ^[0-9a-f]{64}$ && ! -e archive/$ref.pgmms ]]
    for n in a b; do
        [[ $(sql "$n" "DELETE FROM pgmms.packets WHERE digest='$ref' RETURNING 1") == 1 ]]
    done
    sql "$writer" "DELETE FROM pgmms.outbox WHERE txid::text=(SELECT tx FROM pgmms.receipts WHERE digest='$ref')"
}
lose b
export PGMMS_ARCHIVE="$PWD/archive" PGMMS_BASELINE="$id"
run
grep -q '"baseline_retry":true' report
[[ $(sha256sum "archive/$ref.pgmms"|cut -d' ' -f1) == "$ref" ]]
base --check "$id" >report
for n in a b c; do
    [[ $(sql "$n" "SELECT note='from-B' AND (SELECT qty=7.625 FROM tags) FROM items WHERE id=11") == t ]]
done
echo 'PASS: automatic same-round repair from B retained parent clocks and numeric precision'

if [[ ${1:-} != --lab ]]; then
    # The receiver writes after planning but before receipt restoration.
    # Its new value must conflict and the other update must not leak through.
    id=$(capture)
    unset PGMMS_ARCHIVE PGMMS_BASELINE
    sql a "UPDATE items SET note='private-sibling' WHERE id=6; UPDATE items SET note='private-A' WHERE id=5"
    pg sync --db @a --peer @b >/dev/null
    lose a
    export PGMMS_ARCHIVE="$PWD/archive"
    cat >fault/psql <<'SH'
#!/usr/bin/env bash
set -eu
cat >incoming
if [[ ! -f injected ]] && grep -Fq 'DO $restore$' incoming; then
    "$REAL_PSQL" -XqAtw -v ON_ERROR_STOP=1 -d service=c -c "UPDATE items SET note='private-C' WHERE id=5"
    touch injected
fi
exec "$REAL_PSQL" "$@" <incoming
SH
    PATH="$PWD/fault:$PATH" reject pg run --once --peers @a,@b,@c --baseline "$id"
    [[ -f injected && -f archive/$ref.pgmms ]]
    grep -q '"baseline_retry":true' rejected
    grep -q '"state":"pending"' rejected
    if grep -q 'private-' rejected; then exit 1;fi
    [[ $(sql c "SELECT (SELECT note='private-C' FROM items WHERE id=5)
       AND (SELECT note='private-value' FROM items WHERE id=6)
       AND (SELECT state='conflict' FROM pgmms.packets WHERE digest='$ref')") == t ]]
    echo 'PASS: post-proof concurrent write retained, conflicting transaction rolled back as a unit'
fi
