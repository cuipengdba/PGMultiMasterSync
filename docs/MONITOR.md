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

默认服务顺序为 `@a,@b,@c`，可用 `--peers` 覆盖。列出全部活动成员。只接受简单库名或服务名。若已启用归档，在归档所在的控制机上以同一账号设置 `PGMMS_ARCHIVE`，漏配时输出 `disabled`，不检查归档。默认数据库采样超时 15 秒，最多并发 4 个连接，可用 `--timeout 30s` 调整时间。

| 退出码 | 处理 |
| --- | --- |
| 0 | 本次采样未发现告警 |
| 1 | 有异常或采样不完整。保留报告，包括仍可读取的节点 |
| 2 | 参数错误。先看 `pgmms-monitor --help` |

## 如何定位

编号从 1 开始，按配置顺序排列。报告不含业务行、库名、服务名、成员 UUID、连接串或路径。配置顺序有变时请同步更新值班记录。

| 报告 | 解释与下一步 |
| --- | --- |
| `readable=false` | `connection`、`timeout` 或 `query-failed`。检查连接、权限、客户端和安装版本。缺失的指标不能按零处理 |
| `unsealed_transactions` | 本端已提交而尚未封包的独立事务数。检查控制进程是否仍在运行。`oldest_unsealed_seconds` 从捕获时刻计算，包含提交前的等待 |
| `missing_deliveries` | 当前来源已封包、目标尚未收取的批次数，每方向独立计算。已收但待处理的包应另看 `waiting` 和 `conflicts` |
| `history-gap`、`history-diverged` | 核对[回执和原包](RECOVERY.md)或[同批号不同内容](BACKUP.md)。先保留两端现场，禁止删除回执或重置批号 |
| `receiver-ahead`、`identity-mismatch` | 重新采样并核对服务映射、组、发起节点、控制器身份与代次。若来源持续落后，排查错误的恢复副本 |
| `schema-mismatch`、`schema_holds`、`conversion_holds` | 查看[迁移记录和原值](MIGRATIONS.md)，检查离线成员是否已追赶 |
| `conflicts`、`waiting` | 使用 `pgmms conflicts --db @a`。检查冲突、事务前置依赖和暂存原因 |
| `archive_state` | 归档盘使用率达到 70%、85%、95% 分别为 `warning`、`high`、`protected`。目录缺失或权限错误为 `unavailable`。保存原件，优先恢复挂载或扩容 |

每端在自己的只读可重复读事务内采样。不同节点之间没有共同快照。写入时短暂积压或目标领先可能在下一轮消失。进度相等时比较已存事务摘要，进度不同时只报告差值。包体一致性、历史前缀和实际业务行仍需完整验收。空闲时无法据此判断同步进程是否存活，另监控实际控制器服务。不要把一次非零退出当成自动重建依据。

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
