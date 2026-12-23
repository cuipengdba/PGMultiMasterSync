#!/usr/bin/env bash
# Run only in the disposable container created by make alert-test.
set -euo pipefail
umask 077
[[ -f /.dockerenv && $(id -un) == postgres && $(ls /sys/class/net) == lo ]]
unset PGHOSTADDR PGSERVICE PGSERVICEFILE PGOPTIONS
cd "$(mktemp -d /tmp/pgmms-alert.XXXXXXXX)"
export PGDATA="$PWD/data" PGHOST="$PWD" PGPORT=15432 PGUSER=postgres PGCONNECT_TIMEOUT=5
export PGMMS_ARCHIVE="$PWD/vault" PGMMS_METRICS_DIR="$PWD/metrics" PGMMS_PEERS=alert_a,alert_b
export PATH="$PWD:/tools:$PATH"
children=()
cleanup() {
    local rc=$?
    trap - EXIT
    set +e
    for pid in "${children[@]}"; do kill "$pid" 2>/dev/null; done
    if [[ -s "$PGDATA/postmaster.pid" ]]; then
        pg_ctl -m fast -w stop >/dev/null || rc=1
    fi
    if (( rc != 0 )); then
        for log in *.log; do tail -n 6 "$log" >&2; done
    fi
    exit "$rc"
}
trap cleanup EXIT
trap 'echo "alert test failed line=$LINENO" >&2' ERR
tar -xzf /input/package.tgz pgmms pgmms-monitor deploy/monitor/collect.sh deploy/monitor/alerts.yml
sha256sum pgmms pgmms-monitor deploy/monitor/{collect.sh,alerts.yml}
for tool in postgres node_exporter prometheus promtool alertmanager; do
    "$tool" --version 2>&1 | sed -n '1p'
done
promtool check rules deploy/monitor/alerts.yml
mkdir -m700 vault metrics
initdb --auth-local=peer --auth-host=reject -D "$PGDATA" --no-locale -E UTF8 >/dev/null
pg_ctl -l server.log -o "-k $PGHOST -p $PGPORT -c listen_addresses=''" -w start >/dev/null
createdb alert_a
createdb alert_b
psql -Xqw -v ON_ERROR_STOP=1 -d alert_a -c 'CREATE TABLE items(id int PRIMARY KEY)'
pgmms init --db alert_a --node alert-a --table public.items >/dev/null
pgmms invite --db alert_a | pgmms join --db alert_b --node alert-b --from alert_a >/dev/null
pgmms run --once --peers "$PGMMS_PEERS" >/dev/null

cat >am.yml <<'YAML'
route:
  receiver: local
  group_by: [alertname, job, instance]
  group_wait: 0s
  group_interval: 1s
  repeat_interval: 1h
receivers:
  - name: local
    webhook_configs:
      - url: http://127.0.0.1:9181/events
        send_resolved: true
YAML
cat >prom.yml <<'YAML'
global: {scrape_interval: 1s, scrape_timeout: 900ms, evaluation_interval: 1s}
rule_files: [deploy/monitor/alerts.yml]
scrape_configs:
  - job_name: pgmms
    static_configs: [{targets: ['127.0.0.1:9100']}]
alerting:
  alertmanagers:
    - static_configs: [{targets: ['127.0.0.1:9093']}]
YAML
start() {
    "$@" >"$1.log" 2>&1 &
    children+=("$!")
}
await_check() {
    local pid i
    for ((i=0; i<${limit:-60}; i++)); do
        for pid in "${children[@]}"; do kill -0 "$pid" || return 1; done
        if [[ -e webhook/unexpected ]]; then
            echo "unexpected webhook while waiting for $*" >&2
            return 1
        fi
        if "$@"; then return 0; fi
        sleep 1
    done
    echo "timeout waiting for $*" >&2
    return 1
}
sample() {
    promtool query instant http://127.0.0.1:9090 \
        "pgmms_ok{job=\"pgmms\"} == $1 and on(job,instance) (node_textfile_scrape_error == 0)" \
        2>query.log | grep '^pgmms_ok{'
}
missing_sample() {
    promtool query instant http://127.0.0.1:9090 \
        '(up{job="pgmms"} == 1) unless on(job,instance) pgmms_sample_timestamp_seconds' \
        2>query.log | grep '^up{'
}
collect() { PGOPTIONS='-c default_transaction_read_only=on' bash deploy/monitor/collect.sh; }
collect
start alert-receiver
start alertmanager --config.file=am.yml --storage.path=am --cluster.listen-address= --web.listen-address=127.0.0.1:9093
start node_exporter --collector.disable-defaults --collector.textfile \
    --collector.textfile.directory="$PGMMS_METRICS_DIR" --web.listen-address=127.0.0.1:9100
start prometheus --config.file=prom.yml --storage.tsdb.path=tsdb --web.listen-address=127.0.0.1:9090
await_check sample 1
[[ ! -e webhook/archive.firing && ! -e webhook/sample.firing ]]
echo 'PASS: Prometheus read the healthy package sample through node_exporter'

mv -T vault detached
rc=0
collect || rc=$?
[[ $rc == 1 && ! -e vault ]]
await_check sample 0
await_check test -s webhook/archive.firing
[[ ! -e webhook/archive.resolved && ! -e webhook/sample.firing ]]
echo 'PASS: missing archive triggered PGMMSArchiveUnavailable at the local webhook'

mv -T detached vault
collect
await_check sample 1
await_check test -s webhook/archive.resolved
cmp webhook/archive.firing webhook/archive.resolved
[[ ! -e webhook/sample.firing ]]
echo 'PASS: restored archive resolved the same alert fingerprint'

# Exercise the protected state separately from a missing mount. These empty
# files use the inode budget while the archive still has all its blocks.
[[ $(stat -fc '%T %S %b %c %d' /inodes) == 'tmpfs 4096 4096 100 99' ]]
export PGMMS_ARCHIVE=/inodes/vault
mkdir -m700 "$PGMMS_ARCHIVE" /inodes/pad
for i in {1..92}; do : >"/inodes/pad/$i"; done
rc=0
collect || rc=$?
[[ $rc == 1 ]]
grep -Fxq 'pgmms_archive_available_inodes 5' metrics/pgmms.prom
grep -Fxq 'pgmms_archive_inode_used_percent 95' metrics/pgmms.prom
grep -Fxq 'pgmms_archive_used_percent 0' metrics/pgmms.prom
await_check sample 0
await_check test -s webhook/protected.firing
[[ ! -e webhook/protected.resolved && ! -e webhook/sample.firing ]]
if cmp -s webhook/archive.firing webhook/protected.firing; then exit 1; fi
echo 'PASS T11: inode pressure alone triggered a distinct protected alert at the local webhook'
rm -- /inodes/pad/[0-9]*
collect
await_check sample 1
await_check test -s webhook/protected.resolved
cmp webhook/protected.firing webhook/protected.resolved
echo 'PASS T11: freeing the test inodes resolved the same protected alert'

# A reachable exporter can still be missing every application metric.
start_time=$SECONDS
mv -T metrics/pgmms.prom saved.prom
await_check missing_sample
limit=175 await_check test -s webhook/sample.firing
elapsed=$((SECONDS - start_time))
[[ $elapsed -ge 119 && ! -e webhook/sample.resolved ]]
missing_sample
echo "PASS: exporter stayed up, missing metrics triggered PGMMSSampleUnavailable after ${elapsed}s"
collect
await_check sample 1
await_check test -s webhook/sample.resolved
cmp webhook/sample.firing webhook/sample.resolved
echo 'PASS: fresh sample resolved the same missing-metrics alert'
