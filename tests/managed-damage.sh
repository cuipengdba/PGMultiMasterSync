#!/usr/bin/env bash
# Sourced only by tests/managed.sh in its new, private test root. Target a
# relay interrupted after publication and before its first postmaster start.
damage_candidate(){
    local d=$base/g2/tb file byte rc=0
    [[ $base == "$root/state" && $PWD == "$root" && -O $d && $(realpath "$d") == "$d" ]]
    [[ $(cat "$base/state") == 'pgmms-v1 building 2' && -f $d.install && ! -L $d.install ]]
    [[ ! -e $d.pgid && ! -e $d/postmaster.pid && ! -e $d/postmaster.opts ]]
    [[ $(pg_controldata "$d" | awk '/^Database system identifier:/{print $NF}') == "$pending_id" ]]
    pg_checksums --check -D "$d" >/dev/null
    sha256sum "$base"/{control,identity,g1/maintenance,g1/confirmed,g2/ta.pgid} >task.sha
    file=$(find "$d/base" -regextype posix-extended -type f -size +8191c \
        -regex '.*/[0-9]+/[0-9]+' -print -quit)
    [[ -O $file && -f $file && ! -L $file && $(realpath "$file") == "$file" && $(stat -c %h "$file") == 1 ]]
    # Toggle one bit in the page checksum of this disposable, offline relation.
    byte=$(od -An -t u1 -j 8 -N 1 "$file")
    printf '%b' "$(printf '\\%03o' "$((byte ^ 1))")" | dd of="$file" bs=1 seek=8 count=1 conv=notrunc status=none
    pg_checksums --check -D "$d" >bad-checksum.log 2>&1 || rc=$?
    [[ $rc == 1 ]]
    grep -Eq '^Bad checksums: +1$' bad-checksum.log
    bad_file=${file#"$d/"}
    bad_hash=$(sha256sum "$file" | cut -d' ' -f1)
    echo 'PASS: one invalid page checksum confirmed before the first start of the pending relay'

    # An ordinary scanner error must not authorize replacement. Guard even
    # the negative control against actually starting the damaged directory.
    mkdir -m700 scan-fault
    cat >scan-fault/pg_checksums <<'SH'
#!/usr/bin/env bash
echo 'simulated read error' >&2
exit 1
SH
    cat >scan-fault/pg_ctl <<'SH'
#!/usr/bin/env bash
export PATH=${PATH#*:}
if [[ $* == *'/g2/tb '* ]]; then
    echo 'FAIL: controller attempted to use the unchecked relay' >&2
    exit 82
fi
exec pg_ctl "$@"
SH
    chmod 700 scan-fault/{pg_checksums,pg_ctl}
    rc=0
    PATH="$root/scan-fault:$PATH" once >scan-fault.log 2>&1 || rc=$?
    if grep -q '^FAIL: controller' scan-fault.log; then
        echo 'FAIL: controller attempted to use the unchecked relay' >&2
        return 1
    fi
    [[ $rc == 1 && ! -e $d.pgid && ! -e $d.damaged ]]
    grep -q 'candidate checksum scan inconclusive' scan-fault.log
    # If startup evidence appeared during the scan, even a real checksum
    # failure no longer authorizes moving the directory.
    cat >scan-fault/pg_checksums <<'SH'
#!/usr/bin/env bash
set -eCu
export PATH=${PATH#*:}
d=${!#}
[[ $d == */g2/tb && -O $d && ! -L $d && -f $d.install && ! -e $d.pgid ]]
: >"$d/postmaster.opts"
exec pg_checksums "$@"
SH
    rc=0
    PATH="$root/scan-fault:$PATH" once >scan-race.log 2>&1 || rc=$?
    [[ $rc == 1 && ! -e $d.pgid && ! -e $d.damaged && -f $d/postmaster.opts ]]
    grep -q 'candidate changed during checksum scan' scan-race.log
    mv -T "$d/postmaster.opts" scan-fault/simulated-opts
    mkdir -m700 "$d.damaged"
    reject once
    mv -T "$d.damaged" reserved
    [[ $(cat "$d.install") == "$pending_id" && ! -e $d.pgid && ! -e $d/postmaster.opts ]]
    [[ $(cat "$base/state") == 'pgmms-v1 building 2' ]]
    sha256sum -c --status task.sha
    echo 'PASS: inconclusive scan, startup evidence and occupied quarantine preserved the pending identity and task'
}
check_replacement(){
    local d=$base/g2/tb
    [[ ! -e $d.install && $(cat "$d.pgid") != "$pending_id" ]]
    [[ $(relay 2 17402 'SELECT system_identifier FROM pg_control_system()') == "$(cat "$d.pgid")" ]]
    [[ $(pg_controldata "$d.damaged" | awk '/^Database system identifier:/{print $NF}') == "$pending_id" ]]
    [[ ! -e $d.damaged/postmaster.opts && ! -e $d.damaged/postmaster.pid ]]
    [[ $(sha256sum "$d.damaged/$bad_file" | cut -d' ' -f1) == "$bad_hash" ]]
    sha256sum -c --status task.sha
    echo 'PASS: T04 preserved the damaged cluster offline and replaced only the unstarted relay in generation 2'
}
check_replacement_history(){
    local n stamp previous=''
    for n in a b c; do
        stamp=$(sql "$n" "SELECT pgmms.digest(jsonb_agg(to_jsonb(v) ORDER BY entity_id,row_key)),
            (SELECT pgmms.digest(jsonb_agg(to_jsonb(p) ORDER BY origin,batch)) FROM pgmms.packets p),
            (SELECT pgmms.digest(jsonb_agg(to_jsonb(r) ORDER BY origin,batch)) FROM pgmms.receipts r)
            FROM pgmms.versions v HAVING count(*)=12 AND count(*) FILTER (WHERE deleted)=1
            AND (SELECT count(*) FROM pgmms.receipts)=12 AND pgmms.receipts_match()
            AND (SELECT count(*) FROM pgmms.packets)=12 AND pgmms.ledger_ok()")
        [[ -n $stamp && ( -z $previous || $stamp == "$previous" ) ]]
        previous=$stamp
    done
    echo "PASS: T04 verified 12 versions including one tombstone, 12 packets, 12 receipts and matching digests $previous"
}
