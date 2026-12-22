#!/usr/bin/env bash
# Sourced only by the disposable managed test. Exercise the actual retry loop.
# Keep ordinary PostgreSQL commands unmodified outside the controller process.
service_alive(){
    local pid comm state ppid rest
    [[ -n $service_pid && -r /proc/$service_pid/stat ]] || return 1
    read -r pid comm state ppid rest <"/proc/$service_pid/stat" || return 1
    [[ $pid == "$service_pid" && $comm == '(bash)' && $ppid == "$$" && $state != Z ]]
}
stop_service(){
    local child=$service_pid result=0
    if service_alive;then kill -TERM "$child" || result=1;else result=1;fi
    wait "$child" || result=1
    service_pid=''
    return "$result"
}
start_recovery(){
    mkdir -m700 service-fault
    cat >service-fault/initdb <<'SH'
#!/usr/bin/env bash
set -eu
export PATH=${PATH#*:}
d=${!#}
if [[ $d == */g2/tc.init.???????? && -O $d && ! -L $d ]];then
    g=${d%/*}
    [[ $(cat "$g/../state") == 'pgmms-v1 building 2' ]]
    if [[ ! -e $g/fault ]];then
        mkdir -m700 "$g/fault"
        sha256sum "$g/ta.pgid" "$g/tb.pgid" "$g/../g1/confirmed" >"$g/fault/before"
        printf '18\n' >"$d/PG_VERSION"
        exit 79
    fi
fi
exec initdb "$@"
SH
    chmod 700 service-fault/initdb
    recovery_start=$SECONDS
    PATH="$root/service-fault:$PATH" bash "$manager" run "$base" >service.jsonl 2>service.log &
    service_pid=$!
    until grep -q '^relay generation=2 active probes=6$' service.log;do
        service_alive && (( SECONDS-recovery_start < 1200 )) || return 1
        sleep 1
    done
    service_alive
    [[ $(grep -c '^relay round failed exit=79, retrying$' service.log) == 1 ]]
    [[ $(grep -c '^relay generation=2 active probes=6$' service.log) == 1 ]]
    sha256sum -c --status "$base/g2/fault/before"
    [[ $(cat "$base"/g2/tc.init.*/PG_VERSION) == 18 ]]
    [[ ! -e $base/g2/tc.install ]]
    report=$(cat service.jsonl)
    first_line=$(wc -l <service.jsonl)
    echo "PASS: daemon recovered generation 2 after an interrupted initdb in $((SECONDS-recovery_start))s, retries=$(grep -c '^relay round failed' service.log)"
}
await_service_writes(){
    local started=$SECONDS
    # The three independent writers may straddle the daemon's next poll.
    # Count actual pgactive directions and require a later empty round.
    until awk -v cut="$first_line" '
        NR>cut {
            if ($0 ~ /"path":"direct/) bad=1
            n+=gsub(/"path":"pgactive"/,"&")
            if (n==6 && gsub(/"transactions":0/,"&")==6) idle=1
        }
        END { exit !(n==6 && idle && !bad) }
    ' service.jsonl;do
        service_alive && (( SECONDS-started < 480 )) || return 1
        sleep 1
    done
    service_alive
    sha256sum -c --status "$base/g2/fault/before"
    echo "PASS: same daemon delivered six pgactive directions and reached idle in $((SECONDS-started))s"
}
