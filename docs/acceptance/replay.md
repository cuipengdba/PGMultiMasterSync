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

## 复现

容器回归包含在 `make integration`。跨机验收必须另用三套空的专用实验库。仅在隔离环境执行。为三个不同实例配置服务 `a`、`b`、`c`，每个连接至同名新库并允许查询自身系统标识。将 `PGSERVICEFILE` 和 `PGPASSFILE` 置于工作目录之外。只允许实验账号读取连接文件。以下命令在专用非 root 账号下运行，先将 `SOURCE`、`PGMMS` 和 `CASE_DATABASE` 设为已核对的源码目录、程序绝对路径和实际实验库名。

```bash
export PGMMS CASE_DATABASE PGSERVICEFILE PGPASSFILE
work=$(mktemp -d)
(cd "$work" && bash "$SOURCE/tests/replay.sh" --lab)
```

库名采用 `pgmms_replay_` 加 1 至 16 位小写字母或数字。脚本不启动或关闭已有实例。测试目录含合成行值和可重放的 SQL 输入，应保持私有。只公开脱敏后的结果和摘要。实验结束后按实验环境的清理流程撤销临时凭据并回收测试库。
