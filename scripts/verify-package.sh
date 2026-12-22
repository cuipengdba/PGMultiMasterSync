#!/usr/bin/env bash
# Use a trusted checkout. Run in a clean directory containing both downloads.
set -euo pipefail
if [[ $# != 2 || ! $1 =~ ^v1\.[0-9]+\.[0-9]+$ || ! $2 =~ ^[0-9a-f]{40}$ ]]; then
    echo 'Usage: bash verify-package.sh v1.x.y FULL_COMMIT_SHA' >&2
    exit 2
fi
repo=cuipengdba/PGMultiMasterSync
archive="PGMultiMasterSync-${1#v}-linux-amd64.tar.gz"
for file in "$archive" SHA256SUMS; do
    [[ -s $file && -f $file && ! -L $file ]] || { echo "Missing or invalid $file" >&2; exit 1; }
    gh attestation verify "$file" --repo "$repo" --deny-self-hosted-runners \
        --signer-workflow "$repo/.github/workflows/provenance.yml" \
        --source-ref "refs/tags/$1" --source-digest "$2"
done
sha256sum "$archive" | cmp - SHA256SUMS
printf 'Verified %s at %s\n' "$archive" "$2"
