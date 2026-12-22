#!/usr/bin/env bash
# Synthetic data only. A coordinator, a second writer and a lagging writer.
set -Eeuo pipefail
trap 'echo "migration test failed line=$LINENO caller=${BASH_LINENO[0]:-main}" >&2' ERR
umask 077
unset PGMMS_ARCHIVE PGMMS_CONTROL
bin=${PGMMS:-/opt/pgmms}
prior=${PGMMS_PREVIOUS:-$bin}
sql(){ psql -XqAtw -v ON_ERROR_STOP=1 -d "service=$1" -c "$2"; }
check(){ [[ $(sql "$1" "$2") == t ]] || { echo "failed node=$1 line=${BASH_LINENO[0]}"; exit 1; }; }
reject(){ if "$@" >rejected.log 2>&1; then echo "unexpected success line=${BASH_LINENO[0]}"; exit 1; fi; }
sync_pair(){ "$bin" sync --db "@$1" --peer "@$2" >sync.json; }
migrate(){ "$bin" migrate --db @a "$1"; }
lab=false
if [[ ${1:-} == --lab ]]; then
    lab=true
    [[ $# == 1 && $EUID != 0 && ${CASE_DATABASE:-} =~ ^pgmms_ddl_[a-z0-9]{1,16}$ ]]
    [[ -O . && $(stat -c %a .) == 700 && -r ${PGPASSFILE:-} && -r ${PGSERVICEFILE:-} ]]
    [[ ! -e 001.sql && ! -e rejected.log && ! -e sync.json ]]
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
    root=$(mktemp -d /tmp/migrations.XXXXXXXX)
    cd "$root"
    export PGHOST="$root" PGUSER=postgres PGSERVICEFILE="$root/services"
    start(){ pg_ctl -D "$1" -l "$root/$1.log" -w start >/dev/null; }
    stop(){
        rc=$?
        trap - EXIT ERR
        set +e
        for n in a b c; do
            if [[ -f "$n/postmaster.pid" ]]; then pg_ctl -D "$n" -m fast -w stop >/dev/null || rc=1; fi
            if ((rc)) && [[ -e "$n.log" ]]; then grep -E 'ERROR|FATAL|CONTEXT' "$n.log" | cut -c1-140 | tail -n 12; fi
        done
        exit "$rc"
    }
    trap stop EXIT
    port=15501
    for n in a b c; do
        initdb -D "$n" --no-locale -E UTF8 --auth-local=peer --auth-host=reject >/dev/null
        printf "listen_addresses=''\nunix_socket_directories='%s'\nport=%s\n" "$root" "$port" >>"$n/postgresql.conf"
        printf '[%s]\nhost=%s\nport=%s\ndbname=shop\n' "$n" "$root" "$port" >> "$PGSERVICEFILE"
        start "$n"
        createdb -p "$port" shop
        port=$((port+1))
    done
    createdb -p 15501 later
    printf '[d]\nhost=%s\nport=15501\ndbname=later\n' "$root" >>"$PGSERVICEFILE"
fi

"$prior" version
"$bin" version
sql a "CREATE TABLE items(id int PRIMARY KEY, note varchar(12), qty integer);
    CREATE TABLE stock(sku int,site int,qty smallint,PRIMARY KEY(site,sku));
    INSERT INTO items VALUES(1,'seed',1),(2,'delete',1),(3,'race',1),(4,'base',1)"
for t in items stock; do "$prior" init --db @a --node A --table "public.$t" >/dev/null; done
for n in b c; do "$prior" invite --db @a | "$prior" join --db "@$n" --node "${n^^}" --from @a >/dev/null; done
# The old writer has both a sealed packet known to B alone and two unsealed
# transactions. Its changes must survive both the installer and the migration.
"$prior" sync --db @a --peer @b >/dev/null
sql c "INSERT INTO items VALUES(5,'sealed',5)"
"$prior" sync --db @c --peer @b >/dev/null
sealed=$(sql c "SELECT digest FROM pgmms.packets WHERE origin=(SELECT node_id FROM pgmms.node) AND batch=1")
[[ ${#sealed} == 64 ]]
sql c "UPDATE items SET note='old-writer' WHERE id=1; DELETE FROM items WHERE id=2;
    INSERT INTO items VALUES(6,'pending',6); INSERT INTO stock VALUES(7,8,9)"
sql c "UPDATE items SET note='C' WHERE id=3"
old_id=$(sql c "SELECT wire->1->>'id' FROM pgmms.tables WHERE table_name='items'")
for n in a b c; do "$bin" init --db "@$n" --node "${n^^}" --table public.items >/dev/null; done
if ! $lab; then pg_ctl -D c -m fast -w stop >/dev/null; fi
cat >001.sql <<'SQL'
ALTER TABLE public.items RENAME COLUMN note TO title;
ALTER TABLE public.items ADD COLUMN note text;
ALTER TABLE public.items ALTER COLUMN title TYPE varchar(80);
SQL
cat >002.sql <<'SQL'
ALTER TABLE public.items ALTER COLUMN qty TYPE bigint;
ALTER TABLE public.stock ALTER COLUMN qty TYPE integer;
ALTER TABLE public.items ADD COLUMN extra text;
SQL
reject "$bin" migrate --db @b 001.sql
echo "ALTER TABLE public.items ADD COLUMN tmp text; ALTER TABLE public.items ALTER COLUMN note TYPE varchar(2);" >bad.sql
reject migrate bad.sql
echo "ALTER TABLE public.items RENAME COLUMN id TO other_id;" >bad.sql
reject migrate bad.sql
check a "SELECT ddl_revision=0 AND pgmms.ledger_ok() AND NOT EXISTS(SELECT FROM pg_attribute
    WHERE attrelid='items'::regclass AND attname='tmp') FROM pgmms.mesh"
migrate 001.sql
migrate 001.sql >retry.json
grep -Eq '"applied": *false' retry.json
echo "ALTER TABLE public.items ADD COLUMN other text;" >>001.sql
reject migrate 001.sql
if [[ $prior != "$bin" ]]; then reject "$prior" sync --db @a --peer @b; fi
sql a "UPDATE items SET note='new-column',qty=10 WHERE id=1; UPDATE items SET title='longer than twelve' WHERE id=4"
sync_pair b a
sql b "INSERT INTO items VALUES(7,'revision one',10,'survives')"
migrate 002.sql
sql a "UPDATE items SET extra='after',qty=9000000000 WHERE id=1"
sql a "UPDATE items SET title='A' WHERE id=3"
sync_pair a b
check b "SELECT qty=9000000000 AND extra='after' FROM items WHERE id=1"
echo 'PASS: coordinator-only atomic DDL, replay by name and intermediate revision writes'

if ! $lab; then start c; fi
reject sync_pair b c
check c "SELECT ddl_revision=0 AND (SELECT count(*) FROM pgmms.packets)=1 FROM pgmms.mesh"
# Failure during the second revision must roll back the first and its seal.
sql c "CREATE VIEW hold_qty AS SELECT qty FROM items"
reject sync_pair a c
check c "SELECT ddl_revision=0 AND (SELECT count(*) FROM pgmms.packets)=1
    AND (SELECT note='old-writer' FROM items WHERE id=1) FROM pgmms.mesh"
sql c "DROP VIEW hold_qty"
# A and C edited the same original column on row 3. Preserve both branches.
reject sync_pair c a
for n in a c; do
    check "$n" "SELECT ddl_revision=2 AND pgmms.ledger_ok() AND pgmms.receipts_match() FROM pgmms.mesh"
    check "$n" "SELECT wire->1->>'id'='$old_id' AND wire->3->>'id'<>'$old_id' FROM pgmms.tables WHERE table_name='items'"
    check "$n" "SELECT title='old-writer' AND note='new-column' AND extra='after' AND qty=9000000000 FROM items WHERE id=1"
    check "$n" "SELECT (SELECT count(*) FROM items WHERE id=2)=0 AND (SELECT qty=9 FROM stock WHERE sku=7 AND site=8)"
    check "$n" "SELECT count(*)=1 FROM pgmms.packets WHERE state='conflict' AND reason='overlapping edit'"
done
echo 'PASS: failed suffix rolled back, old and new columns merged by ID, true overlap isolated'
"$bin" conflicts --db @a >conflicts.json
case_id=$(grep -oE '"id": *"[a-f0-9]{64}"' conflicts.json | cut -d'"' -f4)
[[ ${#case_id} == 64 ]]
"$bin" resolve --db @a --conflict "$case_id" --keep C >/dev/null
# Advance the schema before the decision reaches C. B receives the
# decision first and must wait for C's actual conflicting branch.
echo 'ALTER TABLE public.items RENAME COLUMN title TO headline;' >003.sql
migrate 003.sql
sync_pair a c
reject sync_pair a b
check b "SELECT count(*)=1 FROM pgmms.packets WHERE state='waiting' AND body ? 'decision'"
sync_pair b c
sync_pair a b
if ! $lab; then
    "$bin" invite --db @a | "$bin" join --db @d --node D --from @a >/dev/null
    sql d "UPDATE items SET extra='after' WHERE id=7"
    sync_pair d a
    sync_pair a b
    sync_pair a c
    sync_pair d b
    sync_pair d c
    members='a b c d'
else
    members='a b c'
fi
ref=''
for n in $members; do
    "$bin" status --db "@$n" >status.json
    grep -Eq '"ddl_revision": *3' status.json
    check "$n" "SELECT headline='C' AND note IS NULL FROM items WHERE id=3"
    check "$n" "SELECT headline='old-writer' AND note='new-column' AND extra='after' AND qty=9000000000 FROM items WHERE id=1"
    check "$n" "SELECT count(*)=1 AND bool_and(sku=7 AND site=8 AND qty=9) FROM stock"
    check "$n" "SELECT count(*)=6 AND bool_and(CASE id WHEN 4 THEN headline='longer than twelve' WHEN 5 THEN headline='sealed'
        WHEN 6 THEN headline='pending' WHEN 7 THEN note='survives' ELSE true END) FROM items"
    check "$n" "SELECT count(*)=1 FROM pgmms.packets WHERE digest='$sealed' AND body->'events'->0->'new'->>'note'='sealed'"
    check "$n" "SELECT pgmms.receipts_match() AND NOT EXISTS(SELECT FROM pgmms.packets WHERE state<>'applied' OR digest<>pgmms.digest(body))"
    state=$(sql "$n" "SELECT pgmms.sync_digest(),pgmms.digest(jsonb_agg(to_jsonb(i) ORDER BY id)),
        (SELECT pgmms.digest(jsonb_agg(to_jsonb(s) ORDER BY site,sku)) FROM stock s),
        (SELECT pgmms.digest(jsonb_agg(to_jsonb(v) ORDER BY entity_id,row_key)) FROM pgmms.versions v),
        (SELECT pgmms.digest(jsonb_agg(to_jsonb(r) ORDER BY origin,batch)) FROM pgmms.receipts r) FROM items i")
    echo "node=$n state=$state"
    [[ -z $ref || $ref == "$state" ]]
    ref=$state
done
echo 'PASS: old packets retained, conflict decision converged with identical rows, versions and receipts'
if ! $lab; then
    sql d "UPDATE pgmms.migrations SET filename='changed.sql' WHERE revision=1"
    reject "$bin" status --db @d
    reject sync_pair a d
    sql d "UPDATE pgmms.migrations SET filename='001.sql' WHERE revision=1"
    "$bin" status --db @d >/dev/null
    sql d 'DELETE FROM pgmms.migrations WHERE revision=3'
    reject "$bin" status --db @d
    grep -Eq '"migrations_ok": *false' rejected.log
    reject sync_pair a d
    echo 'PASS: bootstrap carried the ledger and a changed entry or missing tail stopped sync'
fi

# Simulate an unavailable C endpoint for the controller only. The application
# keeps writing the old layout on C while A and B are on the new revision.
[[ ! -e 004.sql && ! -e offline.services && ! -e absent ]]
sed '/^\[c\]$/,/^\[/{s|^host=.*|host='"$PWD"'/absent|;}' "$PGSERVICEFILE" >offline.services
echo 'ALTER TABLE public.stock RENAME COLUMN qty TO units;
ALTER TABLE public.stock ADD COLUMN note text;' >004.sql
migrate 004.sql
sql a "UPDATE stock SET note='current' WHERE site=8 AND sku=7"
rc=0
PGSERVICEFILE="$PWD/offline.services" "$bin" run --once --peers @a,@b,@c >offline.json || rc=$?
[[ $rc == 1 && $(grep -o '"state":"retry"' offline.json | wc -l) == 2 ]]
check b "SELECT units=9 AND note='current' FROM stock WHERE site=8 AND sku=7"
check c "SELECT ddl_revision=3 FROM pgmms.mesh"
sql c "UPDATE stock SET qty=12 WHERE site=8 AND sku=7"
"$bin" run --once --peers @a,@b,@c >online.json
"$bin" run --once --peers @a,@b,@c >idle.json
[[ $(grep -o '"transactions":0' idle.json | wc -l) == 6 ]]
ref=''
for n in a b c; do
    "$bin" status --db "@$n" >status.json
    check "$n" "SELECT ddl_revision=4 AND pgmms.ledger_ok() AND pgmms.receipts_match() FROM pgmms.mesh"
    check "$n" "SELECT units=12 AND note='current' FROM stock WHERE site=8 AND sku=7"
    state=$(sql "$n" "SELECT pgmms.sync_digest(),pgmms.digest(jsonb_agg(to_jsonb(p) ORDER BY origin,batch)),
        (SELECT pgmms.digest(jsonb_agg(to_jsonb(v) ORDER BY entity_id,row_key)) FROM pgmms.versions v),
        (SELECT pgmms.digest(jsonb_agg(to_jsonb(r) ORDER BY origin,batch)) FROM pgmms.receipts r)
        FROM pgmms.packets p")
    echo "after-run=$n state=$state"
    [[ -z $ref || $state == "$ref" ]]
    ref=$state
done
echo 'PASS: run kept A and B current, upgraded C after reconnect and left six idle directions'
