# Package provenance and verification

[中文](../VERIFY.md) · [Release checklist](RELEASE.md)

Previews through v0.9.0 provide checksums only. The following procedure applies to official v1.x tags. The release verifier rejects development builds from main.

## Downloaders

Use an authenticated GitHub CLI, Bash and GNU coreutils on Linux amd64. Place the archive and SHA256SUMS in an empty directory. Independently confirm the tag and full 40-character commit ID. Run the script from a trusted source checkout before extracting anything. Set `SOURCE` to that checkout, and `TAG` and `COMMIT` to the verified release values.

```bash
bash "$SOURCE/scripts/verify-package.sh" "$TAG" "$COMMIT"
```

The script runs [GitHub CLI verification](https://cli.github.com/manual/gh_attestation_verify) on each file with the repository, signing workflow, source tag and commit pinned. It excludes self-hosted runners and compares the checksum file against a single expected archive entry. On failure, stop installation, preserve the files and check tool versions, origin and connectivity.

## Maintainers

1. Review the [release checklist](RELEASE.md) and CI for the candidate commit. Run `make package` in a clean Linux amd64 checkout with the same Go version and compare the digest with CI.
2. Manually run **Package provenance** in GitHub Actions. Select the intended v1.x.y release tag and supply the independently verified lowercase 64-character SHA-256. Use main only for rehearsals with versions ending in `-dev`.
3. The workflow rebuilds, checks the commit, version and digest, and signs both files using [GitHub artifact attestations](https://docs.github.com/en/actions/how-tos/secure-your-work/use-artifact-attestations/use-artifact-attestations). It verifies each original and tests that altered copies fail. The job cannot publish a release.
4. For a release tag, verify the draft downloads, then repeat with public links. Record the commit, workflow run, digest and exit status. A rehearsal on main does not establish verification for a release tag.
