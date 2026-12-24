#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
stage=$(mktemp -d)
trap 'rm -rf -- "$stage"' EXIT
(cd dist && sha256sum -c SHA256SUMS)
tar -xzf "dist/$(awk '{print $2}' dist/SHA256SUMS)" -C "$stage"
grep -qx "commit=$(git rev-parse HEAD)" "$stage/BUILDINFO"
for script in managed maintenance membership; do
    bash -n "$stage/deploy/pgactive/$script.sh"
    cmp "deploy/pgactive/$script.sh" "$stage/deploy/pgactive/$script.sh"
done
bash -n "$stage/deploy/pgactive/patches/apply.sh"
cmp deploy/pgactive/patches/pgactive-2.1.10-socket.patch "$stage/deploy/pgactive/patches/pgactive-2.1.10-socket.patch"
cmp deploy/pgactive/relay.sql "$stage/deploy/pgactive/relay.sql"
cmp <("$stage/pgmms" version) <(sed -n 's/^version=/pgmms /p' "$stage/BUILDINFO")
image=$(awk '/^PG_IMAGE /{print $3}' Makefile)
chmod 755 "$stage"
docker run --rm --network none --user postgres --tmpfs /tmp:rw,exec,size=750m,mode=1777 \
  --mount "type=bind,source=$PWD/tests/managed-stop.sh,target=/opt/managed-stop.sh,readonly" \
  --mount "type=bind,source=$PWD/tests/monitor.sh,target=/opt/monitor.sh,readonly" \
  --mount "type=bind,source=$PWD/tests/monitor-retired.sh,target=/opt/monitor-retired.sh,readonly" \
  --mount "type=bind,source=$PWD/tests/roles.sh,target=/opt/roles.sh,readonly" \
  --mount "type=bind,source=$stage,target=/bundle,readonly" --entrypoint bash "$image" -ec '
    export PGHOST=/tmp PGUSER=postgres PATH=/bundle:$PATH
    initdb --no-locale -E UTF8 --auth-host=reject --auth-local=trust -D /tmp/test >/dev/null
    pg_ctl -D /tmp/test -o "-k /tmp -c listen_addresses=" -l /tmp/log -w start >/dev/null
    bash /bundle/examples/local.sh
    pgmms-monitor --help >/dev/null
    bash /opt/monitor.sh
    bash /opt/monitor-retired.sh
    pg_ctl -D /tmp/test -m fast -w stop >/dev/null
    bash /opt/managed-stop.sh
    bash /opt/roles.sh
  '
