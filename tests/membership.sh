# Sourced from managed.sh only after the guarded three-node setup.
# A real membership change is made only to this disposable test group.
[[ $base == "$root/state" && -O $root && -f $base/control ]]
read -r controller _ <"$base/control"
"$PGMMS" archive --db @c | grep -q '"verified":3'
reject "$PGMMS" sync --db @a --peer @c
PGMMS_CONTROL="$controller/2" reject "$PGMMS" sync --db @a --peer @b
reject "$PGMMS" invite --db @a
reject bash "$manager" once "$root/second"
[[ ! -e $root/second/control ]]
mkdir -m 700 "$root/copy"
cp "$base"/{state,identity,control} "$root/copy/"
reject bash "$manager" once "$root/copy"
[[ ! -e $root/copy/g1 ]]
if ! $lab; then
    sql b "UPDATE pgmms.members SET state='isolated' WHERE label='C'"
    reject once
    [[ $(sql b "SELECT state FROM pgmms.members WHERE label='C'") == isolated ]]
    sql b "UPDATE pgmms.members SET state='active' WHERE label='C'"
    # Copy the logical UUID and controller record to another database on C.
    # The endpoint also incorporates the DB OID, so the clone cannot publish.
    sql c 'CREATE DATABASE duplicate TEMPLATE postgres'
    sed '/^\[c\]$/,$ s/^dbname=postgres$/dbname=duplicate/' "$PGSERVICEFILE" >duplicate.conf
    [[ $(PGSERVICEFILE="$root/duplicate.conf" sql c 'SELECT current_database()') == duplicate ]]
    PGSERVICEFILE="$root/duplicate.conf" sql c "INSERT INTO items VALUES(50,'clone')"
    PGSERVICEFILE="$root/duplicate.conf" reject once
    PGSERVICEFILE="$root/duplicate.conf" PGMMS_CONTROL="$controller/1" reject "$PGMMS" sync --db @a --peer @c
    [[ $(sql a 'SELECT count(*) FROM items WHERE id=50') == 0 ]]
    echo 'PASS: isolated membership and a copied UUID on a different database refused before publication'
fi
echo 'PASS: unmanaged sync, stale epoch, fourth member and competing controller refused'

case $PGMMS_SCENARIO in
    unknown)
        # pgactive records k without an operator reason. Neither a prior
        # outage nor a healthy business UUID authorizes automatic adoption.
        relay 1 17401 "SELECT pgactive.pgactive_detach_nodes(ARRAY['tc'])"
        [[ $(relay 1 17401 "SELECT node_status FROM pgactive.pgactive_nodes WHERE node_name='tc'") == k ]]
        sql c "INSERT INTO items VALUES(51,'unknown')"
        reject once
        reject once
        [[ ! -e $base/g1/maintenance && ! -e $base/g2 && $(cat "$base/state") == 'pgmms-v1 active 1' ]]
        [[ $(sql c 'SELECT count(*) FROM items WHERE id=51') == 1 ]]
        [[ $(sql a 'SELECT count(*) FROM items WHERE id=51') == 0 ]]
        [[ $(sql b 'SELECT count(*) FROM items WHERE id=51') == 0 ]]
        [[ $(sql c "SELECT next_batch FROM pgmms.mesh") == 2 ]]
        echo 'PASS T05: unexplained k remained isolated on retries, unsent C write retained without publishing'
        ;;
    retire)
        reject bash "$manager" retire "$base" @a
        reject bash "$manager" retire "$base" @outside
        sql c "INSERT INTO items VALUES(51,'last')"
        reject bash "$manager" retire "$base" @c
        [[ ! -e $base/retirement ]]
        once >/dev/null
        mkdir fault
        cat >fault/psql <<'SH'
#!/usr/bin/env bash
export PATH=${PATH#*:}
if [[ $* == *'service=a'* && $* == *'WITH fenced AS'* ]]; then exit 80; fi
exec psql "$@"
SH
        chmod 700 fault/psql
        rc=0
        PATH="$root/fault:$PATH" bash "$manager" retire "$base" @c || rc=$?
        [[ $rc == 80 && -s $base/retirement && $(cat "$base/state") == 'pgmms-v1 active 1' ]]
        job=$(cut -d' ' -f2 "$base/retirement")
        [[ $(sql c 'SELECT retirement FROM pgmms.controller') == "$job" ]]
        [[ $(sql a 'SELECT retirement IS NULL FROM pgmms.controller') == t ]]
        once >/dev/null
        [[ $(cat "$base/state") == 'pgmms-v1 retired 1' && ! -e $base/g2 ]]
        for n in a b c; do
            [[ $(sql "$n" "SELECT retirement,generation,state FROM pgmms.controller c,pgmms.members m
                WHERE c.retired_id=m.member_id AND m.label='C'") == "$job|2|retired" ]]
        done
        if ! $lab; then stop c; start c; fi
        start "$base/g1/tc"
        reject relay 1 17403 'SELECT 1'
        stop "$base/g1/tc"
        sql c "INSERT INTO items VALUES(52,'local-only')"
        sql a "INSERT INTO items VALUES(53,'survivors')"
        sql b "INSERT INTO items VALUES(54,'peer')"
        report=$(once)
        [[ $(grep -o '"path":"direct"' <<<"$report"|wc -l) == 2 ]]
        for n in a b; do
            [[ $(sql "$n" "SELECT string_agg(id::text,',' ORDER BY id) FROM items") == 1,2,3,4,51,53,54 ]]
        done
        [[ $(sql c "SELECT string_agg(id::text,',' ORDER BY id) FROM items") == 1,2,3,4,51,52 ]]
        PGMMS_CONTROL="$controller/2" reject "$PGMMS" sync --db @c --peer @b
        PGMMS_CONTROL="$controller/1" reject "$PGMMS" sync --db @a --peer @b
        if "$PGMMS" status --db @c >retired.json; then exit 1; fi
        grep -q '"local_state": "retired"' retired.json
        [[ $(sql c "SELECT next_batch FROM pgmms.mesh") == 3 ]]
        # Restore C's pre-retirement packet from a matching
        # receipt on A. This never contacts C or authorizes a new C packet.
        sql a "DELETE FROM pgmms.packets WHERE origin=(SELECT retired_id FROM pgmms.controller) AND batch=1"
        report=$(once)
        grep -q '"restored":1' <<<"$report"
        [[ $(sql a "SELECT pgmms.receipts_match()") == t ]]
        [[ $(business) == "$identity" ]]
        echo "PASS T05: retirement $job resumed once, retired C fenced, A and B synchronized directly"
        ;;
    *) exit 64 ;;
esac
