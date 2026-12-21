# PGMultiMasterSync

**语言 / Language**　[简体中文](README.md) | [English](README.en.md)

[![Version](https://img.shields.io/badge/version-v0.1.0-blue)](CHANGELOG.md)
[![PostgreSQL](https://img.shields.io/badge/PostgreSQL-18.7+-336791)](docs/DEPLOY.md)
[![Go](https://img.shields.io/badge/Go-1.25+-00ADD8)](go.mod)
[![CI](https://github.com/cuipengdba/PGMultiMasterSync/actions/workflows/ci.yml/badge.svg)](https://github.com/cuipengdba/PGMultiMasterSync/actions/workflows/ci.yml)

**面向 Linux 上 PostgreSQL 18 的多主多向同步工具。** 目标是让各站点独立写入，在断网期间保留每个站点的修改，恢复连接后自动补齐。遇到无法判断的并发修改，先保留双方原值，交给业务裁决。

[下载](https://github.com/cuipengdba/PGMultiMasterSync/releases) · [快速开始](docs/QUICKSTART.md) · [文档索引](docs/README.md) · [版本路线图](ROADMAP.md)

## v0.1.0 · 验证本地事务捕获

在独立测试库里执行一笔入库，再回滚一笔删除。用 `pgmms status` 确认只有已提交的写入留下事件。本版只捕获初始化后的本地变更，尚无跨节点同步、冲突处理或自动恢复。请勿接入生产。

```mermaid
flowchart LR
    A[应用写入] --> B[PostgreSQL 业务事务]
    B --> C[业务行]
    B --> D[变更记录]
    C --> E{事务结果}
    D --> E
    E -->|提交| F[两者持久化]
    E -->|回滚| G[两者一起撤销]
```

## 快速开始

Linux amd64 需要 PostgreSQL 18.7 或更高的 18.x 版本、`psql` 及测试库建库权限。编译需要 Go 1.25+ 和 Make。使用下载包时解压后直接运行包里的 `pgmms`。

```bash
make build
export PATH="$PWD/bin:$PATH"
bash examples/local.sh
```

示例会新建 `pgmms_demo` 库并保留结果，遇到同名库立即停止。也可以直接对已有的测试表执行以下命令。

```bash
pgmms doctor --db shop --table public.items
pgmms init --db shop --node A --table public.items
pgmms status --db shop
```

## 按任务查文档

| 任务 | 入口 |
|---|---|
| 初始化、检查日志、排查异常 | [快速开始](docs/QUICKSTART.md) · [命令与限制](docs/USAGE.md) |
| 校验安装包、配置连接、控制访问 | [安装与运维](docs/DEPLOY.md) · [安全说明](SECURITY.md) |
| 查阅冲突处理、WAL 缺口、非人为离群与 DDL 设计 | [架构设计](docs/design.md) · [验收矩阵](docs/ACCEPTANCE.md) |

## 社区与项目

[历史版本](https://github.com/cuipengdba/PGMultiMasterSync/releases) · [更新日志](CHANGELOG.md) · [里程碑](https://github.com/cuipengdba/PGMultiMasterSync/milestones) · [问题反馈](https://github.com/cuipengdba/PGMultiMasterSync/issues) · [贡献指南](CONTRIBUTING.md) · [行为准则](CODE_OF_CONDUCT.md)
