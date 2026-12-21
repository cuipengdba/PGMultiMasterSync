# PGMultiMasterSync

[简体中文](README.md) | **English**

[![Version](https://img.shields.io/badge/version-v0.2.0-blue)](CHANGELOG.en.md)
[![PostgreSQL](https://img.shields.io/badge/PostgreSQL-18.7+-336791)](docs/en/README.md)
[![Go](https://img.shields.io/badge/Go-1.25+-00ADD8)](go.mod)
[![CI](https://github.com/cuipengdba/PGMultiMasterSync/actions/workflows/ci.yml/badge.svg)](https://github.com/cuipengdba/PGMultiMasterSync/actions/workflows/ci.yml)

**Multi-master synchronization for PostgreSQL 18 on Linux.** The project aims to preserve writes across network partitions, recover missing transactions and retain both sides of ambiguous conflicts.

[Downloads](https://github.com/cuipengdba/PGMultiMasterSync/releases) · [Documentation](docs/en/README.md) · [Roadmap](ROADMAP.en.md)

## [v0.2.0](https://github.com/cuipengdba/PGMultiMasterSync/releases/tag/v0.2.0) · Bidirectional replication preview

Bootstrap an empty peer from a consistent snapshot. Write on either side, exchange transactions and retry interrupted transfers. Both databases retain conflicting changes for investigation. Direct transport only. Use isolated test databases.

[Set up two writers](docs/en/SYNC.md) · [Local capture](docs/en/README.md) · [Release history](CHANGELOG.en.md)

## In development · v0.3

The development branch includes [managed pgactive relays](docs/en/README.md#transport-tests). A single Linux controller hosts three separate relay clusters. The recovery test covers real WAL removal, direct catch-up, replacement of all three relays and six verified directions after cutover. The downloadable v0.2.0 preview uses direct transport only.

## Quick start

Install PostgreSQL 18.7 or a later 18.x version, psql, Go 1.25+ and Make. Use a test role with permission to create a database.

```bash
make build
export PATH="$PWD/bin:$PATH"
bash examples/local.sh
```

The local example creates a new `pgmms_demo` database and refuses to reuse it. See the [command guide](docs/en/README.md) for registration, verification and limits.

## Community

[Releases](https://github.com/cuipengdba/PGMultiMasterSync/releases) · [Changelog](CHANGELOG.en.md) · [Security](SECURITY.en.md) · [Contributing](CONTRIBUTING.en.md) · [Code of conduct](CODE_OF_CONDUCT.en.md)
