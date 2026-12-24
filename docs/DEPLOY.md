# 安装与运维

v0.9.0 预览包增加 [只读巡检与告警](MONITOR.md)。部署前请核对[兼容范围和容量估算](CAPACITY.md)。

已有 v0.8.0 托管组请先阅读[升级和回退](UPGRADE.md)，程序和控制脚本一同切换。以下逐库升级步骤仅适用于更早版本。

[升级到 v0.8.0](RECOVERY.md)需要更新所有业务库并核对原回执。旧组先停写、同步和备份，再在每个库上以原角色、原节点名及已登记表执行 `init`。v0.5.0 托管组还需先完成[一次性绑定](MEMBERSHIP.md#从-v050-升级)。禁止新旧版本同时收发。

从[仓库发布页](https://github.com/cuipengdba/PGMultiMasterSync/releases)下载同一版本的 Linux amd64 包和 SHA256SUMS，放在单独目录。以测试角色解压。

```bash
sha256sum -c SHA256SUMS
tar xzf PGMultiMasterSync-*-linux-amd64.tar.gz
export PATH="$PWD:$PATH"
pgmms version
psql --version
```

发布包中的 BUILDINFO 记录提交、编译器和目标平台。SHA256SUMS 用来检查传输完整性。预览包尚未签名。源码编译见[贡献指南](../CONTRIBUTING.md)。

使用本地 Unix socket 或 libpq 环境变量。参考 [连接配置](../configs/pg.env.example)。使用权限为 0600 的 PGPASSFILE，应用角色只授予受管表所需的 DML 权限。

## 登记前检查权限

开发版用部署角色执行 `pgmms doctor --db @a --table public.items`。若命令返回 JSON 且退出码为 1，可根据下表排查权限。省略 `--table` 只检查数据库，下面三个表级字段为 `null`。

| 字段 | 返回 `false` 时的处理 |
|---|---|
| `schema_privileges` | 首次安装检查当前数据库上的 [CREATE](https://www.postgresql.org/docs/18/sql-createschema.html)。已安装时检查 `pgmms` 模式的 `USAGE` 和 `CREATE`。若 `schema_available` 也为假，先核对原部署角色和模式归属 |
| `table_schema_usage` | 核对表名和业务模式的 `USAGE` |
| `table_lock_privilege` | 登记要申请 [SHARE ROW EXCLUSIVE 锁](https://www.postgresql.org/docs/18/sql-lock.html)。表上的 `UPDATE`、`DELETE`、`MAINTAIN` 或 `TRUNCATE` 任一项满足锁权限。已有 `UPDATE` 就无需增加其他锁权限 |
| `trigger_ready` | 新表登记检查表上的 [TRIGGER](https://www.postgresql.org/docs/18/sql-createtrigger.html)。重复登记可复用两个已有的捕获触发器 |

检查只读，不申请登记锁。最终登记结果看 `init`，已登记表的触发器和列结构看 `status`。同步还需要部署角色能读取和写入业务表。上述检查不代替迁移或托管模式的权限核验。业务写入角色仅授予业务模式的 `USAGE` 和必要的表级 DML 权限。

## 识别内置逻辑订阅

开发版的 `pgmms doctor --db @a --table public.items` 会检查本库的[订阅表映射](https://www.postgresql.org/docs/18/catalog-pg-subscription-rel.html)。如果 `inbound_subscription=true`，该表已是内置逻辑订阅的接收端。即使订阅暂时停用，映射仍可能存在。仅向外发布这张表或接收其他表不会触发此项。省略 `--table` 时该字段为 `null`。

导出和接收各自在独立的 `READ COMMITTED` 事务中运行。程序在处理前和提交前分别查看本库的扩展和订阅映射。若在最后一次检查时已能看到 pgactive 或重叠映射，本次本地事务会回滚。业务连接的隔离级别保持原样。最后一次检查至提交之间仍可能有配置变化，调整复制配置前请停写并暂停同步。

已登记后发现重叠时，`status` 返回 1，并在 `tables` 中标出受影响的表。程序暂停涉及该库的同步，保留待传事务。请先停写并备份，核对数据和行版本，确认保留哪条写入路径。若保留本项目，请按原订阅的切换计划解除重叠映射，核对结果后再恢复同步。不要仅为消除告警删除订阅。检查无法自动合并其他路径已经写入的内容。参见[隔离演练](acceptance/native.md)。

## 入组前检查空库和授权

开发版在 A 登记业务表后，可用部署角色执行 `pgmms join --check --db @b --from @a`。两端查询成功时只输出布尔字段。连接失败或无法读取元数据时返回 1 并提示检查哪一端。参数错误返回 2。

| 返回 `false` 的字段 | 排查方法 |
|---|---|
| `source_ok` | 确认 A 是尚未绑定控制器的活跃创始节点，已登记表，可写，并且部署角色有数据库 `TEMP` 权限 |
| `empty` | B 需要空库。请另建空库，保留已有对象和元数据 |
| `version_ok`、`utf8`、`writable`、`no_direct_pgactive` | 确认 B 使用 PostgreSQL 18.7 或更高的 18.x 小版本和 UTF8，未处于恢复状态，默认事务可写，业务库内没有安装 pgactive |
| `database_create`、`temporary` | B 的部署角色需要数据库级 `CREATE` 和 `TEMP`，分别用于建模式和导入快照 |
| `schema_usage`、`schema_create` | 若 B 已有 A 登记的同名业务模式，检查部署角色在这些模式上的 `USAGE` 和 `CREATE`。无需给无关模式授权 |

单独运行 `--check` 不锁定目标库。普通 `join` 在 B 的同一事务内取得安装锁、检查空库并安装快照。该锁协调采用这一机制的入组和初始化命令，无法阻止任意 DDL 或旧客户端先行兑换邀请。安装期间请保持目标库独占，避免混用不同版本。A 在兑换邀请前复核登记表所属的模式列表。源端快照与目标库安装分两次提交，遇到锁冲突或安装结果未确认时，请按[入组说明](SYNC.md)核查两端。

安装结果不明时，等原命令结束，再执行 [`pgmms join --verify --db @b --from @a --node B`](SYNC.md#核对入组结果)。请沿用原服务和节点名，直接查看 `state`。核实前不要重发邀请或手动修改成员表。

## 故障排查

- `doctor` 失败时检查版本、主键、对象类型、写权限与 pgactive 直接复制冲突。
- `init` 超时时先查 `status`，用原角色和相同参数重试。切勿直接删除元数据模式。
- 触发器被禁用后先停止相关写入，保留业务表和日志，核查异常期间的变更。重新启用只能保护后续写入。
- 监控日志占用，确保业务库和备份有足够磁盘空间。禁止手工清理仍需补传的记录。备份覆盖整个数据库，恢复到隔离实例核对业务行和事件。
- 从 v0.4.0 升级或回退前记录二进制版本与数据库结构。按[升级步骤](ARCHIVE.md#从-v040-升级)暂停写入、完成同步、备份并在所有节点重复登记。旧程序不能处理新版裁决包。禁止单独替换旧程序回退。[单库物理还原](BACKUP.md)已在直连组演练，请只使用隔离测试库。
