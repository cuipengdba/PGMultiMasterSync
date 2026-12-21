#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
[[ $(uname -sm) == "Linux x86_64" ]] || { echo 'Require Linux amd64' >&2; exit 1; }
[[ -z $(git status --porcelain --untracked-files=normal) ]] || { echo 'Use a clean checkout' >&2; exit 1; }
commit=$(git rev-parse HEAD)
stage=$(mktemp -d)
trap 'rm -rf -- "$stage"' EXIT
CGO_ENABLED=0 GOOS=linux GOARCH=amd64 go build -trimpath -buildvcs=false -o "$stage/pgmms" ./cmd/pgmms
version=$("$stage/pgmms" version | awk '{print $2}')
[[ $version =~ ^[0-9]+\.[0-9]+\.[0-9]+(-[a-z0-9.-]+)?$ ]]
printf 'version=%s\ncommit=%s\ncompiler=%s\ntarget=linux/amd64\n' "$version" "$commit" "$(go env GOVERSION)" > "$stage/BUILDINFO"
git archive "$commit" -- '*.md' configs examples deploy | tar xf - -C "$stage"
mkdir -p dist
name="PGMultiMasterSync-$version-linux-amd64.tar.gz"
tar --sort=name --numeric-owner --owner=0 --group=0 --mtime="@$(git show -s --format=%ct HEAD)" -C "$stage" -czf "dist/$name" .
(cd dist && sha256sum "$name" > SHA256SUMS)
cat "$stage/BUILDINFO" dist/SHA256SUMS
