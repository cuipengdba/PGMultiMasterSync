# 从 v0.8.0 或 v0.9.0 升级托管组及回退

[English](en/UPGRADE.md) · [验收记录](acceptance/upgrade.md) · [托管控制器](../deploy/pgactive/README.md)

三台虚拟机验证过从 v0.8.0 到 v0.9 开发版的切换。当前 `1.0.0-dev` 已在隔离容器中分别从 v0.8.0 和 v0.9.0 升级、回退并再次升级。各轮沿用 PostgreSQL 18.7、pgactive 2.1.10 和原有组结构。候选版仍需单独完成跨机验收。

如已使用归档，开发版可在切换前后分别对每个节点执行 [`pgmms archive --verify --db @a`](ARCHIVE.md#只读核验归档)。核对 `missing_files`、`invalid_files` 和 `history_ok`。只有 `unsealed` 提示待封包时，保留对应本地提交，待同步恢复后再次核验。

## 切换前

仍需回退到旧版时，请推迟人工退役。旧版控制器无法读取开发版新建的 [`retire-v2` 记录](MEMBERSHIP.md#退役后的历史核对)。不要删除记录或手工改格式。开发版继续识别旧版退役任务，无法补出退役时未留存的摘要。

1. 保留完整的旧版程序、发布包、控制器脚本、服务配置、归档和业务库备份。确认能恢复到独立环境。记录各业务节点和组的标识、传输实例编号、当前代次及未决事务数。不要公开控制凭据、数据库口令或业务行。
2. 停止常驻调度，确认旧进程退出，避免服务管理器同时拉起另一个进程。只由原控制账号操作原状态目录。实验使用一轮一轮执行的 `managed.sh once`，切换时传输实例保持运行。
3. 在同一个受保护的环境里保留 `PGSERVICEFILE`、`PGPASSFILE`、`PGMMS_PEERS` 和 `PGMMS_ARCHIVE`。确认归档卷已正确挂载、内容可读、剩余空间充足。以下示例假设 `OLD` 和 `NEW` 是两个完整程序目录的绝对路径，`STATE` 是原来的控制器目录。示例表为 `public.items`，各端服务和节点名称分别为 `@a`、`@b`、`@c` 和 `A`、`B`、`C`。

## 升级

```bash
set -euo pipefail
export PGMMS_PEERS=@a,@b,@c
export PGMMS="$NEW/pgmms"
"$PGMMS" version
for n in a b c; do
    "$PGMMS" init --db "@$n" --node "${n^^}" --table public.items
done
bash "$NEW/deploy/pgactive/managed.sh" once "$STATE"
```

对每张登记表使用原名称重新登记。在隔离环境为三个节点分别提交一笔可核对的事务，再执行两轮。确认第一轮通过 pgactive 传送六个方向的事务，下一轮六个方向均为零。对比行值、行版本、原始包和回执，确认身份及控制器代次不变。只看退出码无法识别直传降级。

## 失败时回退

先保留失败报告和三端独有写入，确认新进程已经退出。归档不可用时找回原卷并验证其内容。实验只给失败轮次指定一个不存在的目录，真实归档一直保留。

```bash
export PGMMS="$OLD/pgmms"
"$PGMMS" version
bash "$OLD/deploy/pgactive/managed.sh" once "$STATE"
bash "$OLD/deploy/pgactive/managed.sh" once "$STATE"
```

回退时同时切换到升级前的程序及同版脚本。例如从 v0.9.0 升级的组应换回 v0.9.0。保留当前数据库、归档、回执、控制凭据与传输目录，检查失败期间每端的事务都已补齐。逐笔核对故障期间未封包事务的标识、事件顺序及删除版本，再做一次三端写入并复验。确认健康后，仅启动选定版本的一个常驻控制器。任何节点身份、代次、结构或历史出现意外变化，停止切换并核对备份与原始事件。此过程不保证可撤销已经提交的 DDL 或降级新的数据格式。
