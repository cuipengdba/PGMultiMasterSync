# PGMultiMasterSync

[简体中文](README.md) | **English**

[![Version](https://img.shields.io/badge/version-v0.1.0-blue)](CHANGELOG.en.md)
[![PostgreSQL](https://img.shields.io/badge/PostgreSQL-18.7+-336791)](docs/en/README.md)
[![Go](https://img.shields.io/badge/Go-1.25+-00ADD8)](go.mod)
[![CI](https://github.com/cuipengdba/PGMultiMasterSync/actions/workflows/ci.yml/badge.svg)](https://github.com/cuipengdba/PGMultiMasterSync/actions/workflows/ci.yml)

**Multi-master synchronization for PostgreSQL 18 on Linux.** The project aims to preserve writes across network partitions, recover missing transactions and retain both sides of ambiguous conflicts.

[Downloads](https://github.com/cuipengdba/PGMultiMasterSync/releases) · [Documentation](docs/en/README.md) · [Roadmap](ROADMAP.en.md)

## v0.1.0 · Local capture

Test a committed write and a rolled-back delete. Changes to a registered table and its event log commit together. This preview has no inter-node replication or automatic repair. Use a disposable database.

## Quick start

Install PostgreSQL 18.7 or a later 18.x version, psql, Go 1.25+ and Make. Use a test role with permission to create a database.

```bash
make build
export PATH="$PWD/bin:$PATH"
bash examples/local.sh
```

The example creates a new `pgmms_demo` database and refuses to reuse it. See the [command guide](docs/en/README.md) for registration, verification and limits.

## Community

[Releases](https://github.com/cuipengdba/PGMultiMasterSync/releases) · [Changelog](CHANGELOG.en.md) · [Security](SECURITY.en.md) · [Contributing](CONTRIBUTING.en.md) · [Code of conduct](CODE_OF_CONDUCT.en.md)
