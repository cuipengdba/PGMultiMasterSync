#!/usr/bin/env bash
# Run only in a new private rehearsal directory with its own cluster c.
set -euo pipefail
umask 077
trap 'echo "backup storage check failed at line $LINENO" >&2' ERR
[[ $# == 1 && $PGHOST == "$PWD" && -O . && $(stat -c %a .) == 700 &&
   $CASE_DATABASE =~ ^pgmms_backup_[a-z0-9]+$ && -O c && ! -L c ]]
check(){
    local state
    state=$(psql -XqAtw -v ON_ERROR_STOP=1 -d "$CASE_DATABASE" -c "SELECT system_identifier FROM pg_control_system()
        WHERE current_setting('data_directory')=current_setting('unix_socket_directories')||'/$1'
        AND current_setting('data_checksums')='on' AND current_setting('fsync')='on'
        AND current_setting('port')='$PGPORT' AND to_regnamespace('pgmms') IS NOT NULL")
    [[ $state =~ ^[0-9]+$ ]]
    if [[ $1 == c && ! -e storage-id ]];then printf '%s\n' "$state" >storage-id;fi
    [[ $state == "$(cat storage-id)" ]]
}
stop(){
    check "$1"
    pg_ctl -D "$1" -m fast -t 150 -w stop >/dev/null
    pg_checksums --check -D "$1" >"$1.checksums"
    echo "PASS: $1 stopped, offline page checksums valid"
}
restore(){
    [[ ! -e $2 && ! -e c/postmaster.pid && ! -e stale/postmaster.pid && ! -e restored/postmaster.pid ]]
    cp -a "$1" "$2"
    pg_verifybackup "$2"
    pg_ctl -D "$2" -l "$PWD/$2.log" -t 150 -w start >/dev/null
    check "$2"
    echo "PASS: $1 copy started alone with original system identifier"
}
case "$1" in
    older|newer)
        [[ ! -e $1 ]]
        check c
        pg_basebackup -w -D "$1" -X stream -c fast --manifest-checksums=SHA256
        pg_verifybackup "$1"
        sha256sum "$1/backup_manifest" >>manifests.sha256
        if [[ $1 == older ]];then
            [[ ! -e bad ]]
            cp -a older bad
            printf X >>bad/PG_VERSION
            if pg_verifybackup bad >negative.log 2>&1;then exit 1;fi
            grep -q 'PG_VERSION' negative.log
            echo 'PASS: damaged backup refused before startup'
        else
            stop c
        fi;;
    stale) restore older stale;;
    restored) stop stale; restore newer restored;;
    finish)
        stop restored
        sha256sum -c manifests.sha256
        pg_verifybackup older
        pg_verifybackup newer
        echo 'PASS: physical backup rehearsal complete, both originals reverified';;
    *) exit 64;;
esac
