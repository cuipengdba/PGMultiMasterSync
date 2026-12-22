#!/usr/bin/env bash
# Deliberately duplicate one-shot calls against three disposable local clusters.
# Never start multiple supervisors on a real mesh.
set -Eeuo pipefail
umask 077
trap 'echo "line=$LINENO" >&2' ERR
[[ -f /.dockerenv && $(id -un) == postgres && $(ls /sys/class/net) == lo ]] || exit 64
dir=$(mktemp -d /tmp/duplicate.XXXXXXXX)
cd "$dir"
export PGUSER=postgres PGHOST="$dir" PGPORT=16440 PGSERVICEFILE="$dir/services" PGCONNECT_TIMEOUT=3 PGMMS_ARCHIVE="$dir/vault"
mkdir -m700 "$PGMMS_ARCHIVE"
bin=/opt/pgmms
start(){ pg_ctl -D "$1" -l "$dir/$1.log" -w start >/dev/null; }
stop(){ pg_ctl -D "$1" -m fast -w stop >/dev/null; }
sql(){ psql -XqAtw -v ON_ERROR_STOP=1 -d "service=$1" -c "$2"; }
cleanup(){
    rc=$?
    trap - EXIT
    set +e
    for n in a b c;do
        if [[ -s "$n/postmaster.pid" ]]; then stop "$n" || rc=1;fi
        if ((rc)); then grep -E 'FATAL|ERROR|deadlock' "$n.log" |head -3;fi
    done
    exit "$rc"
}
trap cleanup EXIT
port=16440
for n in a b c; do
    initdb -D "$n" --no-locale -E UTF8 --auth-local=trust --auth-host=reject >/dev/null
    printf "listen_addresses=''\nunix_socket_directories='%s'\nport=%s\nmax_connections=48\n" "$dir" "$port" >>"$n/postgresql.conf"
    printf '[%s]\nhost=%s\nport=%s\ndbname=shop\n' "$n" "$dir" "$port" >>"$PGSERVICEFILE"
    start "$n"
    createdb -p "$port" shop
    port=$((port+1))
done
sql a 'CREATE TABLE items(id int PRIMARY KEY, qty int, note text)'
"$bin" init --db @a --node A --table public.items >/dev/null
"$bin" invite --db @a | "$bin" join --db @b --node B --from @a >/dev/null
"$bin" invite --db @a | "$bin" join --db @c --node C --from @a >/dev/null
sql a "INSERT INTO items VALUES (1,0,'none'),(2,0,'remove')"
"$bin" run --peers @a,@b,@c --once >/dev/null
sql c "BEGIN; UPDATE items SET qty=8 WHERE id=1;DELETE FROM items WHERE id=2; INSERT INTO items SELECT i,i,md5(i::text) FROM generate_series(301,400)i; COMMIT"
stop c
sql a "BEGIN; UPDATE items SET note='changed' WHERE id=1;INSERT INTO items SELECT i,i,md5(i::text) FROM generate_series(101,200)i; COMMIT"
sql b "INSERT INTO items SELECT i,i,md5(i::text) FROM generate_series(201,300)i"
wave(){
    local label=$1 expected=$2 i child rc fails=0 begin
    local -a pids=()
    for i in {1..16}; do
        (
            touch "$label-$i.ready"
            until [[ -f $label.go ]];do sleep 0.05;done
            code=0
            "$bin" run --peers @a,@b,@c --once >"$label-$i.json" 2>"$label-$i.err" || code=$?
            [[ $code == "$expected" && ! -s "$label-$i.err" ]] || exit 9
            if [[ $expected == 1 ]];then
                [[ $(grep -o '"reason":"connection"' "$label-$i.json" |wc -l) == 2 && $(grep -o '"state":"ok"' "$label-$i.json" |wc -l) == 1 ]]
            else
                [[ $(grep -o '"state":"ok"' "$label-$i.json" |wc -l) == 3 ]]
            fi
        ) &
        pids+=("$!")
    done
    until [[ $(find . -name "$label-*.ready"|wc -l) == 16 ]];do sleep 0.05;done
    begin=$SECONDS
    touch "$label.go"
    for child in "${pids[@]}"; do
        rc=0
        wait "$child" || rc=$?
        if ((rc!=0));then fails=$((fails+1));fi
    done
    echo "wave=$label clients=16 expected=$expected unexpected=$fails seconds=$((SECONDS-begin))"
    [[ $fails == 0 ]]
}
wave stopped 1
for n in a b;do [[ $(sql "$n" 'SELECT count(*) FROM items') == 202 ]];done
start c
wave reconnect 0
wave duplicate 0
for n in a b c;do
    proof=$(sql "$n" "SELECT count(*),pgmms.digest(jsonb_agg(to_jsonb(i) ORDER BY id)),
        (SELECT pgmms.digest(jsonb_agg(to_jsonb(p) ORDER BY origin,batch)) FROM pgmms.packets p),
        (SELECT pgmms.digest(jsonb_agg(to_jsonb(v) ORDER BY entity_id,row_key)) FROM pgmms.versions v)
        FROM items i HAVING count(*)=301 AND count(*) FILTER(WHERE id=1 AND qty=8 AND note='changed')=1
        AND count(*) FILTER(WHERE id BETWEEN 101 AND 400 AND qty=id AND note=md5(id::text))=300
        AND (SELECT count(*)=4 AND bool_and(state='applied') FROM pgmms.packets)
        AND (SELECT count(*)=1 FROM pgmms.versions WHERE deleted)
        AND pgmms.ledger_ok() AND pgmms.receipts_match()")
    echo "$n $proof"
    [[ -n $proof && "${ref:-$proof}" == "$proof" ]]
    ref=$proof
done
[[ $(grep -oh '"transactions":0' duplicate-*.json|wc -l) == 96 ]]
echo 'PASS: two sets of 16 concurrent one-shot sync processes after reconnect, 96 idle directions in the last wave, no duplicates'
