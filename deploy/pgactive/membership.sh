# Sourced only by managed.sh under the controller's exclusive directory lock.
# The service order and business UUIDs are immutable. Each DB independently
# enforces its endpoint and controller generation inside every transfer.
business_sql(){
    psql -XqAtw -v ON_ERROR_STOP=1 -d "service=${1#@}" -c "$2"
}
uuid(){ [[ $1 =~ ^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$ ]]; }
new_id(){ cat /proc/sys/kernel/random/uuid; }
private_file(){ [[ -f $1 && ! -L $1 && -O $1 && $(stat -c %a "$1") == 600 && $(wc -l <"$1") == 1 ]]; }
# Durable no-overwrite intent. A temporary file alone never authorizes work.
record(){
    local tmp
    tmp=$(mktemp "$1.XXXXXXXX")
    printf '%s\n' "$2" >"$tmp"
    sync "$tmp"
    ln -T "$tmp" "$1" || fail 'existing intent'
    unlink "$tmp"
    sync "$(dirname "$1")"
}
read_pins(){
    private_file "$base/identity" && private_file "$base/control" || fail 'missing controller identity'
    read -ra pinned <"$base/identity"
    read -ra pins <"$base/control"
    [[ ${#pinned[@]} == 5 && ${pinned[0]} == "$peers" && ${#pins[@]} == 5 && ${pins[4]} == "$base" ]] || fail 'service mapping or controller directory changed'
    local i
    uuid "${pins[0]}" && uuid "${pinned[4]}" || fail 'bad controller identity'
    for i in 1 2 3; do
        uuid "${pinned[i]}" && [[ ${pins[i]} =~ ^[0-9a-f]{64}$ ]] || fail 'bad member pin'
    done
    owner=${pins[0]}
    cluster=${pinned[4]}
}
enroll(){
    local s i=0 row id gid site ids='' sites='' group_id='' leader founder
    [[ $phase == building && $gen == 1 || $action == bind && $phase == active ]] || fail 'upgrade requires explicit bind'
    for s in "${services[@]}"; do
        row=$(business_sql "$s" "SELECT node_id,group_id,pgmms.endpoint(),coordinator
            FROM pgmms.node,pgmms.mesh,pgmms.controller
            WHERE owner_id IS NULL AND NOT pg_is_in_recovery()
              AND EXISTS(SELECT FROM pgmms.members WHERE member_id=node_id AND state='active')")
        IFS='|' read -r id gid site leader <<<"$row"
        if ((i==0)); then group_id=$gid; founder=$id; fi
        uuid "$id" && uuid "$gid" && [[ $site =~ ^[0-9a-f]{64}$ && $leader == "$founder" &&
            $gid == "$group_id" && $ids != *"$id"* && $sites != *"$site"* ]] || fail 'unavailable, repeated or already managed identity'
        ids+=" $id"
        sites+=" $site"
        i=$((i+1))
    done
    if [[ -e $base/identity ]]; then
        private_file "$base/identity" && [[ $(cat "$base/identity") == "$peers$ids $group_id" ]] || fail 'business identity changed'
    else
        [[ $phase == building ]] || fail 'missing old service mapping'
        record "$base/identity" "$peers$ids $group_id"
    fi
    record "$base/control" "$(new_id)$sites $base"
}
# Retrying an interrupted bind or epoch change is idempotent. Never claim
# an existing binding from another controller or move its counter backwards.
pin_members(){
    local i s result allow=false
    if [[ $gen == 1 || $action == bind ]]; then allow=true; fi
    for i in 1 2 3; do
        s=${services[i-1]}
        result=$(business_sql "$s" "UPDATE pgmms.controller c SET
            owner_id='$owner',member_id=node_id,cluster_id=group_id,endpoint=pgmms.endpoint(),generation=$gen
            FROM pgmms.node,pgmms.mesh WHERE node_id='${pinned[i]}' AND group_id='$cluster'
              AND coordinator='${pinned[1]}' AND pgmms.endpoint()='${pins[i]}'
              AND NOT pg_is_in_recovery() AND retired_id IS NULL
              AND EXISTS(SELECT FROM pgmms.members WHERE member_id=node_id AND state='active')
              AND ((owner_id IS NULL AND $allow) OR
                (owner_id='$owner' AND c.member_id=node_id AND cluster_id=group_id AND endpoint=pgmms.endpoint()
                 AND generation IN ($gen,$gen-1)))
            RETURNING c.generation")
        [[ $result == "$gen" ]] || fail 'refuse to advance unverified business identity'
    done
}
check_peers(){
    local i s row initial=false
    if [[ $phase == building && $gen == 1 ]]; then initial=true; fi
    live=''
    incomplete=false
    for i in 1 2 3; do
        s=${services[i-1]}
        if row=$(business_sql "$s" "SELECT node_id FROM pgmms.node,pgmms.mesh,pgmms.controller c
            WHERE node_id='${pinned[i]}' AND group_id='$cluster' AND coordinator='${pinned[1]}'
              AND owner_id='$owner' AND c.member_id=node_id AND cluster_id=group_id
              AND endpoint='${pins[i]}' AND endpoint=pgmms.endpoint() AND generation=$gen
              AND retired_id IS NULL AND NOT pg_is_in_recovery()
              AND EXISTS(SELECT FROM pgmms.members WHERE member_id=node_id)
              AND ($initial OR (SELECT count(*) FROM pgmms.members)=3)
              AND NOT EXISTS(SELECT FROM pgmms.members WHERE state<>'active'
                  OR member_id NOT IN ('${pinned[1]}','${pinned[2]}','${pinned[3]}'))" 2>/dev/null); then
            [[ $row == "${pinned[i]}" ]] || fail 'member not active or physical identity changed'
        else
            [[ $? == 2 ]] || fail 'business membership check failed'
            incomplete=true
            continue
        fi
        live="${live:+$live,}$s"
    done
    export PGMMS_CONTROL="$owner/$gen"
}

# A retirement is terminal and requires an explicit operator command.
# Journal first, fence all relays, then persist the same operation UUID
# on all three business nodes. Never promote a survivor during a partial job.
retire_member(){
    local target=$1 i index='' job row
    [[ $phase == active && ! -e $group/maintenance && ! -e $base/retirement ]] || fail 'retirement not allowed in this phase'
    for i in 2 3; do if [[ ${services[i-1]} == "$target" ]]; then index=$i; fi; done
    [[ -n $index ]] || fail 'specify a non-founder service in the current group'
    check_peers
    [[ $incomplete == false && $(health) == ready ]] || fail 'retirement requires a healthy online group'
    checkpoint
    for i in 1 2 3; do
        row=$(business_sql "${services[i-1]}" "SELECT NOT EXISTS(SELECT FROM pgmms.outbox e,pgmms.node
            WHERE entity_id IS NOT NULL AND NOT EXISTS(SELECT FROM pgmms.packets p WHERE p.origin=node_id AND p.tx=e.txid::text))")
        [[ $row == t ]] || fail 'stop writes and synchronize all nodes before retirement'
    done
    job=$(new_id)
    record "$base/retirement" "retire $job $owner $cluster $gen $index ${pinned[index]} $(date -u +%FT%TZ)"
}
finish_retirement(){
    local verb job control gid epoch index target stamp extra i s row pair=''
    private_file "$base/retirement" || fail 'missing retirement audit'
    read -r verb job control gid epoch index target stamp extra <"$base/retirement"
    uuid "$job" && [[ $verb == retire && $owner == "$control" && $gid == "$cluster" && $gen == "$epoch" &&
        $index =~ ^[23]$ && $target == "${pinned[index]}" && -n $stamp && -z $extra ]] || fail 'retirement audit mismatch'
    if [[ $phase == active ]]; then
        stop_group "$group" retire
        for i in "$index" 1 "$((5-index))"; do
            s=${services[i-1]}
            row=$(business_sql "$s" "WITH fenced AS (
                UPDATE pgmms.controller c SET generation=$gen+1,retired_id='$target',retirement='$job'
                FROM pgmms.node,pgmms.mesh WHERE node_id='${pinned[i]}' AND group_id='$cluster'
                  AND coordinator='${pinned[1]}' AND owner_id='$owner' AND c.member_id=node_id
                  AND cluster_id=group_id AND endpoint='${pins[i]}' AND endpoint=pgmms.endpoint()
                  AND ((generation=$gen AND retirement IS NULL) OR
                       (generation=$gen+1 AND retirement='$job' AND retired_id='$target'))
                  AND EXISTS(SELECT FROM pgmms.members WHERE member_id='$target' AND state IN ('active','retired'))
                RETURNING retirement)
                UPDATE pgmms.members SET state='retired' FROM fenced
                WHERE member_id='$target' RETURNING retirement")
            [[ $row == "$job" ]] || fail 'retirement incomplete'
        done
        save "$base/state" "pgmms-v1 retired $gen"
        echo "relay retired member=$target task=$job" >&2
    fi
    for i in 1 2 3; do
        if [[ $i == "$index" ]]; then continue; fi
        s=${services[i-1]}
        row=$(business_sql "$s" "SELECT node_id FROM pgmms.node,pgmms.mesh,pgmms.controller c
            WHERE node_id='${pinned[i]}' AND group_id='$cluster' AND owner_id='$owner' AND generation=$gen+1
              AND endpoint='${pins[i]}' AND endpoint=pgmms.endpoint() AND retired_id='$target' AND retirement='$job'
              AND EXISTS(SELECT FROM pgmms.members WHERE member_id='$target' AND state='retired')")
        [[ $row == "${pinned[i]}" ]] || fail 'retirement proof mismatch'
        pair="${pair:+$pair,}$s"
    done
    PGMMS_CONTROL="$owner/$((gen+1))" "$bin" run --once --peers "$pair"
}
