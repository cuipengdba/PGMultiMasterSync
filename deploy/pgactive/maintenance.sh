# A killed pgactive node has no reliable cause field. Only resume a task
# for which this controller committed the detach and its receipt together.
# Use the same private probe namespace as the six-way readiness test.
registry_sql="SELECT string_agg(node_name||'/'||node_sysid||'/'||node_timeline||'/'||node_dboid,',' ORDER BY node_name)
    FROM pgactive.pgactive_nodes"
registry(){
    local n row initial=''
    for n in "${nodes[@]}"; do
        row=$(query "$n" "$registry_sql")
        [[ $row =~ ^ta/[0-9]+/[0-9]+/[0-9]+,tb/[0-9]+/[0-9]+/[0-9]+,tc/[0-9]+/[0-9]+/[0-9]+$ &&
            ( -z $initial || $row == "$initial" ) ]] || fail 'unverified transport identities'
        initial=$row
    done
    printf '%s\n' "$initial"
}
lost_sql="SELECT DISTINCT n.node_name FROM pg_replication_slots s
    CROSS JOIN LATERAL pgactive.pgactive_parse_slot_name(s.slot_name) r
    JOIN pgactive.pgactive_nodes n ON (n.node_sysid,n.node_timeline,n.node_dboid)=
        (r.remote_sysid,r.remote_timeline,r.remote_dboid)
    WHERE s.database=current_database() AND s.plugin='pgactive' AND s.wal_status='lost'
        AND s.invalidation_reason='wal_removed' AND n.node_status='r' ORDER BY n.node_name LIMIT 1"
plan_repair(){
    local n victim task members
    members=$(registry)
    for n in "${nodes[@]}"; do
        victim=$(query "$n" "$lost_sql")
        [[ -n $victim ]] || continue
        [[ $victim =~ ^t[abc]$ && $n != "$victim" ]] || fail 'unverified WAL loss destination'
        task=$(new_id)
        record "$group/maintenance" "wal_removed $task $owner $cluster $gen $n $victim $members $(date -u +%FT%TZ)"
        echo "relay task=$task generation=$gen cause=wal_removed destination=$victim" >&2
        return 0
    done
    fail 'could not identify the lost replication slot'
}
repair(){
    local cause task control gid epoch source victim members stamp extra proof row n body exists_sql
    private_file "$group/maintenance" || fail 'unverified maintenance intent'
    read -r cause task control gid epoch source victim members stamp extra <"$group/maintenance"
    uuid "$task" && [[ $cause == wal_removed && $owner == "$control" && $cluster == "$gid" && $gen == "$epoch" &&
        $source =~ ^t[abc]$ && $victim =~ ^t[abc]$ && $source != "$victim" &&
        -n $stamp && -z $extra && $members == "$(registry)" ]] || fail 'maintenance identity mismatch'
    # The receipt contains only a digest of the exact durable intent.
    proof=$(sha256sum "$group/maintenance" | cut -d' ' -f1)
    body="jsonb_build_object('maintenance','$proof')"
    exists_sql="SELECT EXISTS (SELECT FROM pgmms_relay.packets WHERE group_id='$task' AND origin='$owner'
        AND batch=1 AND body=$body AND digest=encode(sha256(convert_to(body::text,'UTF8')),'hex'))"
    row=$(query "$source" "$exists_sql")
    if [[ $row == f ]]; then
        # An external detach, including one after the intent but before the
        # transaction, is never adopted as a successful maintenance action.
        [[ $(health) == lost ]] || fail 'missing proof for removed member'
        query "$source" "BEGIN;
            SET LOCAL lock_timeout='5s';
            LOCK TABLE pgactive.pgactive_connections,pgactive.pgactive_nodes IN EXCLUSIVE MODE;
            DO \$fence\$
            BEGIN
                IF ($registry_sql) IS DISTINCT FROM '$members'
                   OR EXISTS(SELECT FROM pgactive.pgactive_nodes WHERE node_status<>'r')
                   OR ($lost_sql) IS DISTINCT FROM '$victim' THEN
                    RAISE EXCEPTION 'unverified maintenance cause';
                END IF;
                INSERT INTO pgmms_relay.packets
                    SELECT '$task','$owner',1,encode(sha256(convert_to(b::text,'UTF8')),'hex'),b FROM (SELECT $body AS b) p;
                PERFORM pgactive.pgactive_detach_nodes(ARRAY['$victim']);
                IF NOT EXISTS(SELECT FROM pgactive.pgactive_nodes WHERE node_name='$victim' AND node_status='k') THEN
                    RAISE EXCEPTION 'detach failed';
                END IF;
            END \$fence\$;
            COMMIT;" >/dev/null
    fi
    [[ $(query "$source" "$exists_sql") == t ]] || fail 'invalid maintenance receipt'
    for n in "${nodes[@]}"; do
        row=$(query "$n" "SELECT ($registry_sql)='$members'
            AND (SELECT bool_and(CASE WHEN node_name='$victim' THEN
                node_status='k' OR ('$source'<>'$n' AND node_status='r') ELSE node_status='r' END)
                FROM pgactive.pgactive_nodes)")
        [[ $row == t ]] || fail 'unexplained relay removal'
    done
    echo "relay task=$task generation=$gen confirmed detach=$victim" >&2
    # Recover writes made while the process was down before retiring sockets.
    direct
    checkpoint
    save "$group/confirmed" "$proof"
    save "$base/state" "pgmms-v1 building $((gen+1))"
    read_state
}
verify_previous(){
    local old="$base/g$((gen-1))" cause task control gid epoch rest
    owned "$old" && private_file "$old/maintenance" && private_file "$old/confirmed" &&
        [[ $(sha256sum "$old/maintenance" | cut -d' ' -f1) == "$(cat "$old/confirmed")" ]] ||
        fail 'unverified previous generation'
    read -r cause task control gid epoch rest <"$old/maintenance"
    uuid "$task" && [[ $cause == wal_removed && $owner == "$control" && $gid == "$cluster" &&
        $epoch == "$((gen-1))" ]] || fail 'wrong recovery task'
}
