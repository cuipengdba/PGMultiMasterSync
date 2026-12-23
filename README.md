# PGMultiMasterSync

**语言 / Language**　[简体中文](README.md) | [English](README.en.md)

[![Version](https://img.shields.io/badge/version-v0.9.0-blue)](CHANGELOG.md)
[![PostgreSQL](https://img.shields.io/badge/PostgreSQL-18.7+-336791)](docs/DEPLOY.md)
[![Go](https://img.shields.io/badge/Go-1.25+-00ADD8)](go.mod)
[![CI](https://github.com/cuipengdba/PGMultiMasterSync/actions/workflows/ci.yml/badge.svg)](https://github.com/cuipengdba/PGMultiMasterSync/actions/workflows/ci.yml)

**面向 Linux 上 PostgreSQL 18 的多主多向同步工具。** 目标是让各站点独立写入，在断网期间保留每个站点的修改，恢复连接后自动补齐。遇到无法判断的并发修改，先保留双方原值，交给业务裁决。

[下载](https://github.com/cuipengdba/PGMultiMasterSync/releases) · [快速开始](docs/SYNC.md) · [文档索引](docs/README.md) · [版本路线图](ROADMAP.md)

## [v0.9.0](https://github.com/cuipengdba/PGMultiMasterSync/releases/tag/v0.9.0) · 部署与故障恢复预览

在控制机上使用原有连接配置，运行 `pgmms-monitor --peers @a,@b,@c` 即可查看各方向积压、冲突和归档空间。归档检查需要设置 `PGMMS_ARCHIVE`。[巡检与告警](docs/MONITOR.md) · [三机断网实测](docs/acceptance/managed-network.md) · [容量估算](docs/CAPACITY.md)

**已有 v0.8.0 或 v0.9.0 托管组先看[升级和回退](docs/UPGRADE.md)。** 从 v0.7.0 升级需要先[逐库更新](docs/RECOVERY.md#从-v070-升级)。 健康时运行 `pgmms baseline --peers @a,@b,@c` 建立共同基线。在同一私有归档目录下，给同步服务设置 `PGMMS_BASELINE` 后，若原包、归档和来源事件均缺失，程序会尝试从行版本恢复可由原回执完整验证的事务。[配置与恢复边界](docs/RECOVERY.md) · [三台虚拟机实测](docs/acceptance/repair.md)

建组节点用 `pgmms migrate --db @a 001-items.sql` 提交加列、改名和无损扩宽。离线成员回来后按版本追赶。缩窄、删列和非空约束只能[预演和撤回](docs/MIGRATIONS.md#预演不兼容变更)，不会直接删除或截断原值。

三个 PostgreSQL 18 业务库可以独立写入。配置好服务和一次性邀请后，一台 Linux 控制机负责启动三个 pgactive 传输实例。一个业务库停机时，另外两个仍可直传。原库重启后，控制器自动补齐缺少的事务。**仅用于隔离实验。连续 72 小时验收尚未通过。**

[建立三个可写节点](docs/SYNC.md#三个独立-postgresql-服务) · [托管传输](deploy/pgactive/README.md) · [冲突示例](docs/SYNC.md#同一行同时修改) · [停库追赶实测](docs/acceptance/managed-t01.md) · [历史版本](CHANGELOG.md)

```mermaid
flowchart LR
  subgraph controller["Linux 控制机 · 三个独立传输实例"]
    TA[TA] <--> TB[TB]
    TB <--> TC[TC]
    TC <--> TA
  end
  A[业务库 A] <--> TA
  B[业务库 B] <--> TB
  C[业务库 C] <--> TC
```

| 遇到的情况 | 当前行为 |
|---|---|
| 新节点加入 | 用一次性邀请把受管表和一致性快照复制到空库 |
| 网络中断 | `run` 定期重试，已收到的事务不重复应用 |
| 同一行被并发修改 | 支持部分不同字段的合并。存在冲突时隔离整笔事务 |
| 传输槽因 WAL 清理而失效 | 在身份和事务历史可核对时，托管模式可直传、重建传输组并验证切回 |
| 传输成员被移出 | [有匹配维护记录时自动重建](docs/MEMBERSHIP.md)，原因未知时保留本地修改并隔离 |
| 原事务和归档同时缺失 | 有共同基线、回执和必要的行版本时自动重建并重试。缺少删除证据则保留原数据 |
| 结构不兼容 | 相关事务整体等待。支持按列 ID 迁移及[无损预演](docs/MIGRATIONS.md) |

## 多个节点同时改一行

> **v0.4.0 使用提醒**　若提示事务历史缺段，请暂停入组和裁决并保留各端数据。旧版可能在入组时给历史事务重分配批号。详见[缺段复现](docs/acceptance/history-gap.md)。

不同列可自动合并。同一列被改回旧值、主键被删除后复用、离线分支在裁决后才送达时，系统会检查[修改历史](docs/SYNC.md#哪些修改可以合并)，隔离可能覆盖本地修改的事务。先用 `pgmms conflicts --db @a` 查看原因。

若两条分支有共同旧版本且各含一个事件，可在发起节点[导出并选择保留哪一整行](docs/SYNC.md#人工裁决)。第三方竞争或多事件冲突继续隔离。升级前请先阅读[停写和重复登记步骤](docs/ARCHIVE.md#从-v040-升级)。

## 事务历史缺失时怎么恢复

把 `PGMMS_ARCHIVE` 指向一个私有目录，即可启用[本地归档与缺包恢复](docs/ARCHIVE.md)。控制器在发送前保存事务。原包与本地回执相符时，下一次同步会自动补回缺失的封包。证据不全时暂停修复，保留现有业务数据。旧组需先升级并补存历史。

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

要试用三节点模式，请在业务库之外安装 pgactive 2.1.10。包中包含托管脚本和可选源码补丁，扩展本身需单独安装。按[三节点指南](docs/SYNC.md#三个独立-postgresql-服务)完成邀请后，用以下命令启动唯一的控制进程。

```bash
bash deploy/pgactive/managed.sh run /var/lib/pgmms/relay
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
