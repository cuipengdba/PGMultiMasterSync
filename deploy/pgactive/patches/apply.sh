#!/usr/bin/env bash
# Apply only to a disposable Linux export of the pinned upstream tree.
set -euo pipefail
[[ $# == 1 ]] || { echo 'usage: apply.sh /path/to/pgactive-export' >&2; exit 2; }
here=$(cd "$(dirname "$0")" && pwd -P)
cd "$1"
file=src/pgactive_apply.c
before=f07a73d25458eb603d071d0793d712086c8ec76ef2e323857cfe84d31475477d
after=ad0aed6ed73ee3bdda4065f1b72068a3a1ab5ad51fef9e5e9aad39a409413984
[[ -f $file && ! -L $file && ! -L src ]] || exit 1
hash=$(sha256sum "$file" | cut -d' ' -f1)
if [[ $hash == "$after" ]]; then echo 'socket patch already applied'; exit 0; fi
[[ $hash == "$before" ]] || { echo 'unexpected pgactive_apply.c, refusing to patch' >&2; exit 1; }
git apply --unidiff-zero --check "$here/pgactive-2.1.10-socket.patch"
git apply --unidiff-zero "$here/pgactive-2.1.10-socket.patch"
printf '%s  %s\n' "$after" "$file" | sha256sum -c -
