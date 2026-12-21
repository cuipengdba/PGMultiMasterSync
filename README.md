# PGMultiMasterSync

**语言 / Language**　[简体中文](README.md) | [English](README.en.md)

[![Version](https://img.shields.io/badge/version-v0.2.0-blue)](CHANGELOG.md)
[![PostgreSQL](https://img.shields.io/badge/PostgreSQL-18.7+-336791)](docs/DEPLOY.md)
[![Go](https://img.shields.io/badge/Go-1.25+-00ADD8)](go.mod)
[![CI](https://github.com/cuipengdba/PGMultiMasterSync/actions/workflows/ci.yml/badge.svg)](https://github.com/cuipengdba/PGMultiMasterSync/actions/workflows/ci.yml)

**面向 Linux 上 PostgreSQL 18 的多主多向同步工具。** 目标是让各站点独立写入，在断网期间保留每个站点的修改，恢复连接后自动补齐。遇到无法判断的并发修改，先保留双方原值，交给业务裁决。

[下载](https://github.com/cuipengdba/PGMultiMasterSync/releases) · [快速开始](docs/SYNC.md) · [文档索引](docs/README.md) · [版本路线图](ROADMAP.md)

## [v0.2.0](https://github.com/cuipengdba/PGMultiMasterSync/releases/tag/v0.2.0) · 双向同步预览

两个 PostgreSQL 18 数据库可以分别写入，再按事务交换修改。中途断开，下轮会从已收到的事务继续。两端更新同一字段且值不同时，保留原始事务，避免静默覆盖。**当前只用于隔离测试，暂不支持生产部署。**

[建立第二个可写节点](docs/SYNC.md) · [冲突示例](docs/SYNC.md#同一行同时修改) · [当前协议](docs/protocol.md) · [验收结果](docs/acceptance/v0.2.0.md) · [历史版本](CHANGELOG.md)

```mermaid
flowchart LR
  subgraph A["站点 A"]
    A1[业务表] --> A2[本地事务日志]
    A3[收件箱] --> A1
  end
  A2 -->|校验与去重| B3
  B2 -->|校验与去重| A3
  subgraph B["站点 B"]
    B1[业务表] --> B2[本地事务日志]
    B3[收件箱] --> B1
  end
```

| 遇到的情况 | 当前行为 |
|---|---|
| 新节点加入 | 用一次性邀请把受管表和一致性快照复制到空库 |
| 网络中断 | `run` 定期重试，已收到的事务不重复应用 |
| 同一行被并发修改 | 支持部分不同字段的合并。存在冲突时隔离整笔事务 |
| WAL 清理、自动离群、结构不兼容 | 当前直传使用业务库日志。独立传输通道修复、成员恢复与结构转换见[路线图](ROADMAP.md) |

## 正在开发 · v0.3

[独立 pgactive 传输实验](deploy/pgactive/README.md)增加了三实例托管模式。确认 WAL 被清理后，控制端通过业务日志追赶、隔离旧传输组并验证新组的六个方向。三个传输实例目前共用一台 Linux 控制机。下方下载示例以 v0.2.0 为准。

## 快速开始

Linux amd64 需要 PostgreSQL 18.7 或更高的 18.x 版本、`psql` 及测试库建库权限。编译需要 Go 1.25+ 和 Make。使用下载包时解压后直接运行包里的 `pgmms`。

```bash
make build
export PATH="$PWD/bin:$PATH"
bash examples/local.sh
```

这个本地捕获示例会新建 `pgmms_demo` 库并保留结果，遇到同名库立即停止。要尝试双向同步，请准备包含 `public.items` 的测试库 `shop` 和空库 `shop_b`，然后执行以下命令。

```bash
pgmms doctor --db shop --table public.items
pgmms init --db shop --node A --table public.items
pgmms invite --db shop | pgmms join --db shop_b --node B --from shop
pgmms sync --db shop --peer shop_b
pgmms status --db shop
```

## 按任务查文档

| 任务 | 入口 |
|---|---|
| 建立双向同步、处理掉线 | [同步指南](docs/SYNC.md) · [常驻服务](deploy/README.md) |
| 初始化、检查日志、排查异常 | [快速开始](docs/QUICKSTART.md) · [命令与限制](docs/USAGE.md) |
| 校验安装包、配置连接、控制访问 | [安装与运维](docs/DEPLOY.md) · [安全说明](SECURITY.md) |
| 查阅冲突处理、WAL 缺口、非人为离群与 DDL 设计 | [架构设计](docs/design.md) · [验收矩阵](docs/ACCEPTANCE.md) |

## 社区与项目

[历史版本](https://github.com/cuipengdba/PGMultiMasterSync/releases) · [更新日志](CHANGELOG.md) · [里程碑](https://github.com/cuipengdba/PGMultiMasterSync/milestones) · [问题反馈](https://github.com/cuipengdba/PGMultiMasterSync/issues) · [贡献指南](CONTRIBUTING.md) · [行为准则](CODE_OF_CONDUCT.md)
