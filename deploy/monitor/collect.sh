#!/usr/bin/env bash
# Publish complete snapshots only. Alert reports (exit 1) are useful samples.
set -euo pipefail
umask 027
dir=${PGMMS_METRICS_DIR:-/var/lib/pgmms/metrics}
[[ $dir == /* && -d $dir && -O $dir && ! -L $dir ]] || exit 2
cd "$dir"
exec 9<.
flock -n 9 || exit 2
[[ ! -L pgmms.prom && ( ! -e pgmms.prom || ( -f pgmms.prom && -O pgmms.prom ) ) ]] || exit 2
tmp=$(mktemp .pgmms.XXXXXXXX)
trap 'unlink "$tmp"' EXIT
rc=0
pgmms-monitor --format prometheus >"$tmp" || rc=$?
case $rc in
    0) grep -qx 'pgmms_ok 1' "$tmp" ;;
    1) grep -qx 'pgmms_ok 0' "$tmp" ;;
    *) exit "$rc" ;;
esac
grep -Eq '^pgmms_sample_timestamp_seconds [0-9]+$' "$tmp"
grep -q '^pgmms_archive_state{' "$tmp"
chmod 0640 "$tmp"
mv -Tf -- "$tmp" pgmms.prom
trap - EXIT
exit "$rc"
