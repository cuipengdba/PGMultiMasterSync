# 业务节点的物理备份与恢复

[English](en/BACKUP.md) · [三台虚拟机演练](acceptance/backup.md) · [事务缺包恢复](RECOVERY.md)

适用于 v0.9.0 预览版、PostgreSQL 18.7 和直连同步。v0.8.0 及更早的发布包没有本文的跨节点历史核对。传输实例重建请看[托管恢复](../deploy/pgactive/README.md)。

**普通离线重启优先保留原库。** 若原库完好，只需让现有同步服务继续运行。只有业务库需要从备份还原时才走以下流程。旧备份可能遗漏这个节点独有的提交，其他节点无法凭空补出这些数据。

## 备份

每个可写节点单独做物理备份。使用 PostgreSQL 18 的工具，连接参数和认证使用已有的受限配置。以下示例假定源库没有外部表空间，备份目录在实例目录之外，当前账号有复制权限，服务端有两个可用的 WAL 发送进程。为每次备份选择新目录。

```sh
umask 077
pg_basebackup -D "$BACKUP_DIR" -X stream --manifest-checksums=SHA256
pg_verifybackup "$BACKUP_DIR"
```

将备份及清单、连续 WAL、同步归档、控制器状态和服务配置分别安全保存。记录每个节点的系统标识、节点标识、组标识和结构摘要，保留恢复点及其后成功提交的业务凭据。

```sql
SELECT system_identifier, node_id, group_id, pgmms.transfer_digest()
FROM pg_control_system(), pgmms.node, pgmms.mesh;
```

[`pg_basebackup`](https://www.postgresql.org/docs/18/app-pgbasebackup.html) 的流式选项覆盖备份所需的 WAL。要恢复备份结束后的本地提交，还需要[连续 WAL 归档与时间点恢复](https://www.postgresql.org/docs/18/continuous-archiving.html)等独立证据。应定期实际还原，单独运行 [`pg_verifybackup`](https://www.postgresql.org/docs/18/app-pgverifybackup.html) 无法证明业务可用。

## 恢复 C，保留 A 和 B 的在线写入

1. 隔离旧 C，停止面向 C 的写入和同步，确保旧实例无法自行重启。保留旧数据目录和所有分支。可让 A 与 B 继续互相同步。
2. 在隔离位置准备备份副本，启动前执行 `pg_verifybackup`。核对配置中的绝对路径、表空间、归档命令和连接限制，防止新旧实例共用存储或对外服务。只在副本上启动并按选定恢复点回放。核对上面的四项身份信息。
3. 先证明 C 的独有提交全部可追溯，包括已提交但还没封包的事务。缺少证据时保持隔离，另找更完整的备份和 WAL。即使所有已封包的历史完全一致，也无法排除未封包事务丢失。
4. 确认旧 C 已隔离、恢复点可靠，且只有恢复副本能连接到原 C 的服务地址。在拒绝应用写入的情况下，用开发版执行 `pgmms run --once --peers @a,@b,@c`。**这一步会写库**，先在隔离副本上演练。检查每对连接的 `state` 和 `reason`。
5. 三对均为 `ok` 后再次运行。在短暂停写窗口内确认六个方向均无新增事务，核对各来源批次、回执、业务行、删除记录、行版本和未决冲突。核对通过后才恢复 C 的应用写入和常驻服务。

| 诊断 | 含义与处理 |
| --- | --- |
| `history-regressed` | 重新读取来源后仍无法确认进度或历史发生回退。检查是否连错实例，隔离旧副本并核对恢复点。 |
| `history-diverged` | 同一来源、相同批号范围内的事务摘要不同。停止相关节点写入，保留两边原件，按业务凭据判定完整分支。不要清回执、重置批号或在旧副本上补写来追平进度。 |
| `history-gap` | 本地历史或核对证据不完整。先检查[缺包恢复条件](RECOVERY.md)。 |

同步器按连接对核对双方共有的每个来源。未出现过的批次、未封包事务、业务表被绕过同步机制直接改写，以及两个同时在线的同身份实例都需要额外防护。任一连接对成功都不能代替整组验收。托管组还涉及控制器身份、端点与代次，不能直接用这套直连命令恢复。
