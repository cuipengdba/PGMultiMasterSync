# 只读巡检和告警

[English](en/MONITOR.md) · [部署](DEPLOY.md) · [容量与恢复边界](CAPACITY.md)

`pgmms-monitor` 随 v0.9.0 预览包提供。将它与 `pgmms` 放在同一目录并加入 PATH，使用相同的服务配置和业务库登记角色。支持直连和托管组。巡检不需要控制器凭据，也不会触发封包、同步、DDL、裁决或缺包修复。

```bash
export PGSERVICEFILE=/etc/pgmms/pg_service.conf
export PGPASSFILE=/etc/pgmms/pgpass
export PGMMS_PEERS=@a,@b,@c
pgmms-monitor
pgmms-monitor --format prometheus
```

开发版巡检在业务库发现 pgactive，或发现已登记表也是内置逻辑订阅的接收端时，会在对应节点报告 `native-replication`。身份匹配时，涉及该节点的两个方向也显示此状态，并省略 `missing_deliveries` 和对应的 Prometheus 指标。其他节点之间仍独立计算积压。业务库安装 pgactive 时，巡检跳过该库的传输摘要，保留[可读的节点统计](acceptance/native.md#业务库新增-pgactive-后的巡检)。用 `pgmms status --db @a` 查看受影响表的 `inbound_subscription`，按[部署说明](DEPLOY.md#识别内置逻辑订阅)核对。巡检报告不暴露订阅名称或连接串。

默认服务顺序为 `@a,@b,@c`，可用 `--peers` 覆盖。列出全部活动成员。只接受简单库名或服务名。若已启用归档，在归档所在的控制机上以同一账号设置 `PGMMS_ARCHIVE`，漏配时输出 `disabled`，不检查归档。默认数据库采样超时 15 秒，最多并发 4 个连接，可用 `--timeout 30s` 调整时间。

| 退出码 | 处理 |
| --- | --- |
| 0 | 本次采样未发现告警 |
| 1 | 有异常或采样不完整。保留报告，包括仍可读取的节点 |
| 2 | 参数错误。先看 `pgmms-monitor --help` |

## 核对本地原包

开发版的 `pgmms status --db @b` 和 `pgmms-monitor` 会分别在一个只读快照中重新计算本库每个已封包事务的摘要，核对组、来源、批次、事务标识及回执中的状态、原因和事件顺序。无需修改配置。可先在恢复后的节点执行 `status`，再对全部节点巡检。

| 字段 | 含义 |
| --- | --- |
| `missing_packets` | 有回执但没有原包的数量 |
| `invalid_packets` | 本地原包存在，但摘要、标识、事件或回执校验失败的数量。缺少对应回执也计入此项 |
| `history_ok` | 本地历史连续且上述两项均为零，还需通过回执触发器与本地批次检查 |

任一计数非零时，命令退出 1。正常识别的同组同结构节点之间，涉及异常端的方向显示 `history-gap`，不报告积压批数。Prometheus 指标为 `pgmms_invalid_packets{peer="2"}`。旧库缺少事件编号列时无法完成核对，`invalid_packets` 为 `null`，该端不输出此指标。先核对升级记录。

巡检会读取原包内容，耗时随保留的历史总量和大字段增长。请按实际数据量测量，必要时调整采样周期与 `--timeout`。核验失败时保留现场，按[回执与原包演练](acceptance/replay.md#只读巡检核对原包)区分缺包与原包损坏。不要直接修改回执、重放文件或重置批号。

## 退役后巡检

开发版的 `pgmms status` 新增 `membership_ok`，核对本地节点和发起节点是否有效、成员状态是否符合本库的退役记录。托管组三条成员记录均须保留。这个字段只反映本库。

确认 C 已完成[人工退役](MEMBERSHIP.md#人工退役)后，保留控制器原有三项配置，单独指定巡检对象。

```bash
pgmms-monitor --peers @a,@b
```

巡检只访问 A、B。两端必须认同活动名单、退役对象和任务。记录不一致时报告 `identity-mismatch`。两端保存的 C 批次数不同会报告 `history-gap`，批次数相同而摘要不一致会报告 `history-diverged`。这些情况下两个方向均会告警，命令退出码为 1，报告省略积压数。任务号和退役成员标识不会出现在 JSON 或 Prometheus 报告中。

若 A、B 丢失同一段历史，两库比较仍可能正常。用开发版完成人工退役的组可再执行 [`verify-retirement`](MEMBERSHIP.md#退役后的历史核对)，将两库分别与退役时留存的摘要核对。控制器每轮同步前也会自动检查。

若 C 只是离线或移出原因不明，仍须列出全部活动成员。巡检读取业务库，传输成员移出原因需另查控制器日志。

## 如何定位

编号从 1 开始，按配置顺序排列。报告不含业务行、库名、服务名、成员 UUID、连接串或路径。配置顺序有变时请同步更新值班记录。

| 报告 | 解释与下一步 |
| --- | --- |
| `readable=false` | `connection`、`timeout` 或 `query-failed`。检查连接、权限、客户端和安装版本。缺失的指标不能按零处理 |
| `unsealed_transactions` | 本端已提交而尚未封包的独立事务数。检查控制进程是否仍在运行。`oldest_unsealed_seconds` 从捕获时刻计算，包含提交前的等待 |
| `missing_deliveries` | 当前来源已封包、目标尚未收取的批次数，每方向独立计算。已收但待处理的包应另看 `waiting` 和 `conflicts` |
| `unknown` | 一端无法采样，或共同历史复查超时、证据不完整或身份变化。保留已读数据，省略该方向的积压数字，检查服务映射和超时后重试 |
| `history-gap`、`history-diverged` | 核对[回执和原包](RECOVERY.md)或[同批号不同内容](BACKUP.md)。先保留两端现场，禁止删除回执或重置批号 |
| `receiver-ahead`、`identity-mismatch` | 重新采样并核对服务映射、组、发起节点、控制器身份与代次。若来源持续落后，排查错误的恢复副本 |
| `schema-mismatch`、`schema_holds`、`conversion_holds` | 查看[迁移记录和原值](MIGRATIONS.md)，检查离线成员是否已追赶 |
| `conflicts`、`waiting` | 使用 `pgmms conflicts --db @a`。检查冲突、事务前置依赖和暂存原因 |
| `archive_state` | 归档盘使用率达到 70%、85%、95% 分别为 `warning`、`high`、`protected`。目录缺失或权限错误为 `unavailable`。保存原件，优先恢复挂载或扩容 |

开发版在归档盘上取块和 inode 两项使用率的较高值判断 `archive_state`。查看 `pgmms_archive_available_inodes` 和 `pgmms_archive_inode_used_percent` 区分文件数量限制与字节不足。文件系统未报告 inode 总数时不输出这两项。原有的 `pgmms_archive_used_percent` 仍表示块使用率。

每端在自己的只读可重复读事务内采样。不同节点之间没有共同快照。写入时短暂积压或目标领先可能在下一轮消失。

开发版按投递方向比较同一来源的事务摘要。若两端批次数不同且都有历史，巡检在历史较长的一端追加一次只读查询，核对双方共有的批次，并复查该端首次采样时的摘要。此后新增的批次不影响本次核对。同一节点的多项核对共用一次查询和原有超时预算。批次数相等或一端尚无历史时，无需追加查询。

例如 C 从旧备份恢复后重用了第 2 批，又写到第 3 批。A 已收到原来的第 2 批。这时 C 到 A 的方向报告 `history-diverged`，不显示积压 1 批。先保留两端和原始备份，再按[物理恢复演练](acceptance/backup.md)排查。跨端比较使用已存摘要，实际业务行仍需单独验证。空闲时无法据此判断同步进程是否存活，另监控实际控制器服务。不要把一次非零退出当成自动重建依据。

## 每分钟采集

可选，适合 Linux systemd 和已有的 node_exporter。以下示例从解压目录执行，假定专用账号为 `pgmms`，登录配置已就绪。安装前核对目标文件。采集目录由专用账号写入，仅给予采集器读取指标所需权限，切勿把口令文件授权给采集器。

```bash
sudo install -m 0755 pgmms-monitor /usr/local/bin/
sudo install -D -m 0755 deploy/monitor/collect.sh /usr/local/lib/pgmms/collect.sh
sudo install -d -m 0750 -o pgmms -g pgmms /var/lib/pgmms/metrics
sudo install -m 0644 deploy/systemd/pgmms-monitor.{service,timer} /etc/systemd/system/
sudo systemctl daemon-reload
sudo systemctl enable --now pgmms-monitor.timer
```

采集脚本先写临时文件、核对格式，再原子替换 `pgmms.prom`。告警时仍保存本轮数据并返回 1，systemd 会记录失败。无有效报告时保留旧文件。将 [node_exporter 的 textfile 目录](https://github.com/prometheus/node_exporter#textfile-collector) 指向该目录。按实际抓取任务名调整[告警示例](../deploy/monitor/alerts.yml)中的 `pgmms`，检查[告警规则](https://prometheus.io/docs/prometheus/latest/configuration/alerting_rules/)后再加载。示例中的等待时间是起点，需结合写入频率调整。必须监控采样时间过旧和指标消失，避免把旧结果误作当前状态。

## 本地验证告警与恢复

在 Linux amd64 源码目录执行。准备好 Go、Docker、与当前源码版本一致且已校验的安装包，以及目录中同名的四个 Linux amd64 可执行文件 `prometheus`、`promtool`、`node_exporter` 和 `alertmanager`。只使用可信的测试工具，确保容器中的 `postgres` 用户可以读取包并执行这些工具。

```bash
make alert-test PGMMS_PACKAGE=/path/to/package.tar.gz ALERT_TOOLS=/path/to/tools
```

测试在禁用外部网络的临时容器内创建两个 PostgreSQL 18 数据库，使用包内的程序、采集脚本和告警规则。先核对 Prometheus 成功抓取正常样本，再临时移走空归档目录。采集脚本应返回 1，并发布异常样本。收到 `PGMMSArchiveUnavailable` 通知后才还原目录。再次采集必须恢复正常，本地 webhook 要收到同一指纹的恢复通知。

开发版还会单独填充测试盘的 inode。块使用率为 0%、inode 使用率为 95% 时，本地 webhook 应收到状态为 `protected` 的归档告警。释放占位文件后应收到同一指纹的恢复通知。

最后保留 node_exporter 进程，移走指标文件。这时抓取目标的 `up` 仍为 1。测试按包内规则等待两分钟，检查 `PGMMSSampleUnavailable` 是否送达，重新采集后核对恢复通知。这些场景都只用回环地址，不联系值班人员。生产环境还需单独核对定时器、访问权限和通知路由。

2026-12-22 UTC 使用 [70c2220](https://github.com/cuipengdba/PGMultiMasterSync/commit/70c22203368d1af219f5976bd84acda979c09369) 开发包测试。PostgreSQL 18.7、node_exporter 1.12.1、Prometheus 3.13.5 和 Alertmanager 0.35.1 的两轮回归均通过。移走指标文件后，两轮均在约 123 秒后收到告警。测试按告警名、任务和实例分组，每条通知只核对一个告警。关闭恢复通知做对照时，即使正常指标已经恢复，测试仍按预期超时并返回 1。
