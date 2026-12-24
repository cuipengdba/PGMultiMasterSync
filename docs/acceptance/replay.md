# T08 提交后丢失回执与迟到的旧包

[验收清单](../RELEASE.md) · [脚本](../../tests/replay.sh) · [依赖乱序](conflicts.md)

2026-12-22 在禁用外网的 Linux amd64 容器内，用 v0.9.0 草稿下载包和 PostgreSQL 18.7 分两轮执行。每轮均创建三套独立的数据目录和系统标识。普通入口和模拟实验入口均通过。实验入口还拒绝两个服务误连同一实例，以及复用已有数据的库。本次没有跨主机注入故障。

1. A 在同一事务修改、删除和新增三行。测试在 B 的 psql 成功提交后丢弃结果，发送端报告失败。重放原始输入再正常重试，B 只保留一个已应用的包和一份回执。
2. B 在同一事务插入一行，再修改 A 新增的行。C 先收到 B 的事务时保留原先两行，整笔进入等待。A 的前置包到达后自动应用，C 得到 11、31、40 三个值。
3. C 又将前两个数值改为 12 和 32。三端同步后，连续两次向 B 重放 A 早先的完整输入。三端最终均为 3 行、1 个删除版本、7 个事件、3 个包和 3 份回执。业务行、行版本、原包和回执分别核对摘要，重放前后完全一致。业务行摘要为 `2759f133177ee7bfe0657707af821f71f70c984d54495493161a6c30dc392132`。

## 开发版重复包核对

2026-12-23 在隔离容器内用 PostgreSQL 18.7 重现了接收端误报成功的问题。保存 A 发给 B 的原始输入，删除 B 已存包体中的事件列表，保留原摘要后重放。修改前的接收端接受了这个重复包。

开发版在同一测试中拒绝了七种情况。每轮只改变一个条件，包括包体损坏、包的事务标识被改写、缺少回执、回执摘要不同、状态不同、原因不同和事件顺序颠倒。每次都要求接收端明确报错，测试注入和接收在同一事务内回滚，随后核对四组摘要。

正常重试也做了两组验证。C 等待前置事务时重放 B 的输入，业务行保持不变。前置事务到达并完成应用后再次重放同一输入，C 的两笔事务均保持已应用。B 收到四路并发重复投递，再连续重放两次，三端最终数据和历史都与重试前一致。

### Duplicate delivery in the development build

The previous receiver accepted a duplicate even after the stored body lost its event list while its digest column stayed intact. The updated receiver rejected seven independent packet or receipt faults on PostgreSQL 18.7. All injections rolled back. Valid duplicates succeeded both before and after the missing predecessor arrived. Four concurrent retries and two further replays preserved the row, version, packet and receipt digests. These checks ran on three instances inside an isolated container. Cross-host testing remains pending.

## 只读巡检核对原包

2026-12-24 使用隔离的 PostgreSQL 18.7 容器验证。在同组两端都显示已追平后，分别颠倒接收端回执的事件编号、从原包移除事件列表，保留原有摘要列。提交 `63c7bd8` 的 `status` 和 `pgmms-monitor` 仍返回 0，两向均显示 `current`。相同故障下修订版两个命令均退出 1，两个方向均为 `history-gap`，不再给出积压批数。

`tests/monitor.sh` 使用两个一次性数据库，注入错误后用只读事务采样。每项独立恢复原始记录，巡检程序没有修复权限要求。

| 场景 | 结果 |
| --- | --- |
| 事件编号逆序、回执少一项、多一项或含空值 | 接收端 `invalid_packets=1`，`missing_packets=0`，来源端 `invalid_packets=0` |
| 原包丢失事件列表 | 检测到原包与摘要不符 |
| 组标识错误、事件列表类型错误、事件编号含测试字符串 | 即使同时重算了原包和回执摘要也能识别，采样未输出测试行值 |
| 暂时隐藏回执中的事件编号列 | 无法核验的成员不提供原包异常数指标，两个方向告警 |
| 恢复后再模拟原包整笔丢失 | 先恢复健康。随后只有回执的一笔计为 `missing_packets=1`，`invalid_packets=0` |

额外试验在 1,024 个单事件事务后追加一个 8,192 事件的事务，共 1,025 包。对同一库执行三次本地 psql 状态检查，含连接时间的中位数由原来的 585 毫秒增至 684 毫秒。大事务回执缺少或多出末尾一个事件均能识别。容器使用 2 个 CPU 的配额和内存文件系统，计时受共享主机影响。生产采样周期应结合实际保留量测定。

### Read-only packet checks

In two disposable databases on PostgreSQL 18.7, the previous tools reported both directions current after a receipt was reordered or an event list was lost. The updated tools returned 1 and withheld both backlog estimates. The checks distinguish an inconsistent packet from a missing one, omit unverified counts on legacy installations and recover after the evidence is restored. A separate 1,025-packet test detected short and long receipts for an 8,192-event transaction. These are local checks. Test actual rows, archive files and cross-host recovery separately.

## 分页补传与回执丢失

2026-12-25 在禁用外网的 PostgreSQL 18.7 容器中使用三个独立实例。分别用 [v0.9.0 下载包](https://github.com/cuipengdba/PGMultiMasterSync/releases/tag/v0.9.0) 和 [37d5578](https://github.com/cuipengdba/PGMultiMasterSync/commit/37d5578a0a90bb4531bc408dc12f472ccc221182) 复现。故障注入均限于一次性测试库。

A 已有第 1 批，再提交 257 笔事务。B 收到第 2 至 257 批并提交后，脚本丢弃回复。B 上只有这 256 笔新增事务。A 又用一笔事务更新、删除和新增各一行。重试时保存包含第 258、259 批的下一页，暂停在接收前。

测试在同一接收事务内替换 B 保存的第 2 批内容，并重算本地原包和回执摘要。此时两端的批次数相符，B 的原包与回执彼此匹配，但 B 的早期历史已经与发送时不同。上述两个旧程序均应用了两笔后续事务并返回已收到第 259 批。测试核对结果后回滚了整个探针事务。这个实验模拟历史在核对后变化，单纯丢失回复不会导致分叉。

[开发版回归](../../tests/replay.sh)用同样的步骤验证以下结果。

| 场景 | 结果 |
| --- | --- |
| B 的第 2 批换成另一份内容，或者删除该批回执，或者倒置第 1 批回执的事件编号 | 三次均在应用后续页前失败。B 仍只有首个完整页 |
| 历史保持原样，重新执行同步 | 只向 B 发送余下两笔。更新和删除各生效一次 |
| A 向 C 发送首个完整页时，另一个进程先完成两页 | 两个进程都核对 258 个包。每个事务在 C 只生效一次 |
| 向 B 依次重放后续页、首个完整页、后续页 | 每次重放后四种摘要均保持不变。最终六向空闲，三端各 260 行、2 个删除标记、267 个事件、261 份回执 |

普通入口和容器内的 `--lab` 入口分别验证。三台独立虚拟机仍需复验。生产恢复步骤见[分页补传与并发重试](../RECOVERY.md#分页补传与并发重试)。

## 复现

容器回归包含在 `make integration`。跨机验收必须另用三套空的专用实验库。仅在隔离环境执行。为三个不同实例配置服务 `a`、`b`、`c`，每个连接至同名新库并允许查询自身系统标识。将 `PGSERVICEFILE` 和 `PGPASSFILE` 置于工作目录之外。只允许实验账号读取连接文件。以下命令在专用非 root 账号下运行，先将 `SOURCE`、`PGMMS` 和 `CASE_DATABASE` 设为已核对的源码目录、程序绝对路径和实际实验库名。

```bash
export PGMMS CASE_DATABASE PGSERVICEFILE PGPASSFILE
work=$(mktemp -d)
(cd "$work" && bash "$SOURCE/tests/replay.sh" --lab)
```

库名采用 `pgmms_replay_` 加 1 至 16 位小写字母或数字。脚本不启动或关闭已有实例。测试目录含合成行值和可重放的 SQL 输入，应保持私有。只公开脱敏后的结果和摘要。实验结束后按实验环境的清理流程撤销临时凭据并回收测试库。
