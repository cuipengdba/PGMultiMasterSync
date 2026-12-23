#!/usr/bin/env bash
# Disposable PostgreSQL 18 cluster, no external network. Never log the passfile.
set -Eeuo pipefail
umask 077
[[ $# == 0 && -f /.dockerenv && $(id -un) == postgres && $(ls /sys/class/net) == lo ]] || exit 64
unset PGHOSTADDR PGSERVICE PGOPTIONS
cd "$(mktemp -d /tmp/roles.XXXXXXXX)"
export PGDATA="$PWD/data" PGHOST="$PWD" PGPORT=15432 PGUSER=postgres PGCONNECT_TIMEOUT=5
export PGSERVICEFILE="$PWD/services" PGPASSFILE="$PWD/pgpass"
cleanup() {
    local rc=$?
    trap - EXIT
    if [[ -s "$PGDATA/postmaster.pid" ]]; then pg_ctl -m fast -w stop >/dev/null || rc=1; fi
    exit "$rc"
}
trap cleanup EXIT
trap 'echo "role test failed line=$LINENO" >&2' ERR
initdb --no-locale -E UTF8 --auth-local=peer --auth-host=scram-sha-256 >/dev/null
pg_ctl -l server.log -o "-k $PGHOST -p $PGPORT -c listen_addresses=127.0.0.1" -w start >/dev/null
admin() { psql -XqwAt -v ON_ERROR_STOP=1 -d "$1" -c "$2"; }
client() { psql -XqwAt -v ON_ERROR_STOP=1 -v VERBOSITY=sqlstate -d "service=$1" -c "$2"; }
rotate() {
    psql -XqwAt -v ON_ERROR_STOP=1 -v VERBOSITY=sqlstate -d postgres -v account="$1" <<'SQL'
SELECT gen_random_uuid() AS secret \gset
ALTER ROLE :"account" PASSWORD :'secret';
SELECT format('127.0.0.1:%s:*:%s:%s', current_setting('port'), :'account', :'secret');
SQL
}
denied() {
    local rc=0
    "$@" >rejected.out 2>rejected.err || rc=$?
    if [[ $rc != 1 ]]; then
        echo "expected rejection for $1 at line ${BASH_LINENO[0]}, got exit $rc" >&2
        return 1
    fi
}
forbidden() {
    denied client "$@"
    grep -q '42501' rejected.err
}
for role in deploy_a deploy_b app_writer; do
    admin postgres "CREATE ROLE $role LOGIN"
    rotate "$role" >>pgpass
done
[[ $(stat -c %a pgpass) == 600 ]]
for n in a b; do
    createdb "roles_$n"
    admin "roles_$n" "REVOKE CONNECT, CREATE ON DATABASE roles_$n FROM PUBLIC;
        GRANT CONNECT ON DATABASE roles_$n TO deploy_$n, app_writer"
    for account in "deploy_$n" app_writer; do
        service=$account
        if [[ $account == app_writer ]]; then service=app_writer_$n; fi
        printf '[%s]\nhost=127.0.0.1\nport=%s\ndbname=roles_%s\nuser=%s\n' \
            "$service" "$PGPORT" "$n" "$account" >>services
        [[ $(client "$service" 'SELECT current_user') == "$account" ]]
    done
done
a=@deploy_a
b=@deploy_b
admin roles_a 'CREATE SCHEMA inventory;
    CREATE TABLE inventory.items (id int PRIMARY KEY, note text);
    GRANT USAGE ON SCHEMA inventory TO deploy_a;
    GRANT SELECT,INSERT,UPDATE,DELETE,TRIGGER ON inventory.items TO deploy_a'
doctor() { pgmms doctor --db "$a" --table inventory.items; }
register() { pgmms init --db "$a" --node A --table inventory.items; }
blocked() {
    denied register
    [[ $(admin roles_a "SELECT to_regnamespace('pgmms') IS NULL") == t ]]
    echo "init refused a new registration without $1, no metadata created"
    denied doctor
    grep -q '"ok": false' rejected.out
    grep -q "\"$1\": false" rejected.out
    echo "PASS: doctor and init agree on missing $1"
}
blocked schema_privileges
denied pgmms doctor --db "$a"
grep -q '"schema_privileges": false' rejected.out
admin roles_a 'GRANT CREATE ON DATABASE roles_a TO deploy_a;
    REVOKE USAGE ON SCHEMA inventory FROM deploy_a'
pgmms doctor --db "$a" >report
grep -q '"trigger_ready": null' report
blocked table_schema_usage
admin roles_a 'GRANT USAGE ON SCHEMA inventory TO deploy_a;
    REVOKE UPDATE,DELETE ON inventory.items FROM deploy_a'
blocked table_lock_privilege
admin roles_a 'GRANT UPDATE,DELETE ON inventory.items TO deploy_a;
    REVOKE TRIGGER ON inventory.items FROM deploy_a'
blocked trigger_ready
admin roles_a 'GRANT TRIGGER ON inventory.items TO deploy_a'
doctor >report
[[ $(admin roles_a "SELECT to_regnamespace('pgmms') IS NULL") == t ]]
register >/dev/null
admin roles_a 'REVOKE CREATE ON DATABASE roles_a FROM deploy_a;
    REVOKE TRIGGER ON inventory.items FROM deploy_a'
admin roles_a 'REVOKE CREATE ON SCHEMA pgmms FROM deploy_a'
denied doctor
grep -q '"schema_privileges": false' rejected.out
denied register
admin roles_a 'GRANT CREATE ON SCHEMA pgmms TO deploy_a'
doctor >report
register >retry
grep -q '"initialized": false' retry
echo 'PASS: repeated registration reused the internal schema and existing triggers'

# Preflight failures must not consume a token on A or install anything on B.
pgmms invite --db "$a" >ticket
untouched(){
    [[ $(admin roles_b "SELECT to_regnamespace('pgmms') IS NULL") == t ]]
    local counts
    counts=$(admin roles_a 'SELECT count(*),count(redeemed_by),(SELECT count(*) FROM pgmms.members) FROM pgmms.invites')
    if [[ $counts != '1|0|1' ]]; then
        echo "unexpected invitations, redemptions and members after failed join: $counts" >&2
        exit 1
    fi
}
safe_report(){
    if grep -Fqf ticket "$@" || grep -Fqf <(cut -d: -f5 pgpass) "$@" ||
       grep -Eq 'inventory|deploy_[ab]|roles_[ab]|app_writer|127\.0\.0\.1' "$@"; then
        echo 'join check exposed private data' >&2
        exit 1
    fi
}
probe(){ pgmms join --db "$b" --from "$a" --check </dev/null; }
reject_join(){
    denied pgmms join --db "$b" --from "$a" --node B <ticket
    untouched
    safe_report rejected.out rejected.err
    denied probe
    grep -q "\"$1\":false" rejected.out
    grep -q '"ok":false' rejected.out
    safe_report rejected.out rejected.err
    untouched
    echo "PASS: $1 blocked join before invitation redemption"
}
reject_join database_create
admin roles_b 'GRANT CREATE ON DATABASE roles_b TO deploy_b;
    REVOKE TEMP ON DATABASE roles_b FROM PUBLIC'
reject_join temporary
admin roles_b 'GRANT TEMP ON DATABASE roles_b TO deploy_b;
    ALTER ROLE deploy_b IN DATABASE roles_b SET default_transaction_read_only=on'
reject_join writable
admin roles_b 'ALTER ROLE deploy_b IN DATABASE roles_b RESET default_transaction_read_only;
    CREATE SCHEMA inventory;
    GRANT USAGE ON SCHEMA inventory TO deploy_b'
reject_join schema_create
admin roles_b 'GRANT CREATE ON SCHEMA inventory TO deploy_b;
    REVOKE USAGE ON SCHEMA inventory FROM deploy_b'
reject_join schema_usage
admin roles_b 'GRANT USAGE ON SCHEMA inventory TO deploy_b;
    CREATE SCHEMA unrelated;
    CREATE TABLE unrelated.busy(id int)'
reject_join empty
admin roles_b 'DROP TABLE unrelated.busy'
admin roles_a 'REVOKE TEMP ON DATABASE roles_a FROM PUBLIC'
reject_join source_ok
admin roles_a 'GRANT TEMP ON DATABASE roles_a TO deploy_a'
probe >report
grep -q '"ok":true' report
safe_report report
untouched
pgmms join --db "$b" --node B --from "$a" <ticket >/dev/null
[[ $(admin roles_a 'SELECT count(*)=1 AND bool_and(redeemed_by IS NOT NULL) FROM pgmms.invites') == t ]]
[[ $(admin roles_a 'SELECT count(*) FROM pgmms.members') == 2 ]]
echo 'PASS: original invitation joined once after permissions recovered, unrelated schema ignored'
for n in a b; do
    admin "roles_$n" 'GRANT USAGE ON SCHEMA inventory TO app_writer;
        GRANT SELECT,INSERT,UPDATE,DELETE ON inventory.items TO app_writer'
    pgmms doctor --db "@deploy_$n" --table inventory.items >/dev/null
    forbidden "app_writer_$n" 'SELECT count(*) FROM pgmms.outbox'
    forbidden "app_writer_$n" 'DELETE FROM pgmms.receipts WHERE false'
    forbidden "app_writer_$n" 'ALTER TABLE inventory.items DISABLE TRIGGER pgmms_capture'
    denied pgmms doctor --db "@app_writer_$n" --table inventory.items
    grep -q '"schema_available": false' rejected.out
done
client app_writer_a "INSERT INTO inventory.items VALUES (1,'private-item-A')"
client app_writer_b "INSERT INTO inventory.items VALUES (2,'private-item-B')"
sync_once() { pgmms run --once --peers "$a,$b"; }
sync_once >first
for n in a b; do
    [[ $(client "app_writer_$n" 'SELECT count(*) FROM inventory.items') == 2 ]]
done
echo 'PASS: non-superuser deployers synced both ways, DML roles had no metadata or trigger control'

verify_join(){
    PGOPTIONS='-c default_transaction_read_only=on' pgmms join --verify --db "$1" --from "$a" --node B </dev/null
}
unknown_join(){
    denied verify_join "$1"
    [[ ! -s rejected.err && $(cat rejected.out) == '{"ok":false,"state":"unknown"}' ]]
}
[[ $(verify_join "$b") == '{"ok":true,"state":"matched"}' ]]
unknown_join @app_writer_b
admin postgres 'ALTER ROLE deploy_b NOLOGIN'
unknown_join "$b"
denied pgmms status --db "$b"
[[ ! -s rejected.out && $(cat rejected.err) == 'database connection failed' ]]
client app_writer_a "UPDATE inventory.items SET note='private-updated' WHERE id=1"
client app_writer_b 'DELETE FROM inventory.items WHERE id=2'
denied sync_once
mv rejected.out offline.out
mv rejected.err offline.err
[[ $(client app_writer_a 'SELECT count(*) FROM inventory.items') == 2 ]]
[[ $(client app_writer_b 'SELECT note FROM inventory.items WHERE id=1') == private-item-A ]]
cp pgpass previous
grep -v ':deploy_b:' previous >next
rotate deploy_b >>next
admin postgres 'ALTER ROLE deploy_b LOGIN'
denied pgmms status --db "$b"
[[ ! -s rejected.out && $(cat rejected.err) == 'database connection failed' ]]
unknown_join "$b"
mv -T next pgpass
[[ $(verify_join "$b") == '{"ok":true,"state":"matched"}' ]]
echo 'PASS: join verification hid denied metadata and login failures, matched again after rotation'
sync_once >recovered
sync_once >idle
pgmms-monitor --peers "$a,$b" >monitor
for n in a b; do
    [[ $(client "app_writer_$n" 'SELECT id,note FROM inventory.items') == '1|private-updated' ]]
    pgmms status --db "@deploy_$n" >/dev/null
    [[ $(admin "roles_$n" 'SELECT count(*)=4 AND pgmms.receipts_match() FROM pgmms.receipts') == t ]]
    [[ $(admin "roles_$n" 'SELECT count(*)=2 AND count(*) FILTER (WHERE deleted)=1 FROM pgmms.versions') == t ]]
done
history="SELECT pgmms.digest(jsonb_agg(to_jsonb(r) ORDER BY origin,batch)),
    (SELECT pgmms.digest(jsonb_agg(to_jsonb(v) ORDER BY entity_id,row_key)) FROM pgmms.versions v)
    FROM pgmms.receipts r"
left=$(admin roles_a "$history")
right=$(admin roles_b "$history")
[[ -n $left && $left == "$right" ]]
echo 'PASS: four receipts, two versions and one tombstone agree across both databases'
reports=(first offline.out offline.err recovered idle monitor)
if grep -Fqf <(cut -d: -f5 previous pgpass) "${reports[@]}" ||
   grep -Eq 'private-item|private-updated' "${reports[@]}"; then
    echo 'private data in default output' >&2
    exit 1
fi
echo 'PASS: disabled login and old credential refused, pending update and delete converged after rotation'
