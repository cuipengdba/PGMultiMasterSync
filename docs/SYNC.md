# 两个节点之间同步

[首页](../README.md) · [English](en/SYNC.md) · [本地捕获](USAGE.md) · [归档](ARCHIVE.md) · [成员管理](MEMBERSHIP.md)

下方直传命令用于未绑定控制器的组。[升级到 v0.8.0](RECOVERY.md) 必须先对每个旧库重新执行 `init`。托管后由控制器统一收发，不再单独运行 `sync` 和 `run`。

## 先在一个空实验环境验证

以下示例会新建两个数据库。使用能建库的受信任部署账号，在同一台 Linux 测试机上运行。已有同名数据库时请更换名字。需要 PostgreSQL 18.7 或更高的 18.x 小版本、psql 和 pgmms。

```bash
set -euo pipefail
createdb demo_a
createdb demo_b
psql -X -v ON_ERROR_STOP=1 -d demo_a -c \
  'CREATE TABLE public.items(id bigint PRIMARY KEY,name text,stock integer)'
pgmms init --node A --db demo_a --table public.items
# 开发版可先执行 pgmms join --check --db demo_b --from demo_a
pgmms invite --db demo_a | pgmms join --node B --db demo_b --from demo_a

psql -X -v ON_ERROR_STOP=1 -d demo_a -c "INSERT INTO items VALUES(1,'tea',12)"
psql -X -v ON_ERROR_STOP=1 -d demo_b -c "INSERT INTO items VALUES(2,'coffee',20)"
pgmms sync --db demo_a --peer demo_b
pgmms sync --db demo_a --peer demo_b
psql -X -d demo_b -c 'SELECT * FROM items ORDER BY id'
```

两边都应有两行。第二轮的两个 `transactions` 均为 0。已有库的接入请先做隔离副本。指定多张表时，在创建邀请前使用相同节点名重复 `init`，每次指定一张表。

## 三个独立 PostgreSQL 服务

复制 [pg_service.conf 示例](../configs/pg_service.conf.example)，改为真实的主机名、CA 路径、测试库与测试角色。通过文件路径传递连接信息。PGPASSFILE 权限设为 0600。远程连接验证服务器证书与主机名，三个节点之间无需相互开放客户端口，运行 pgmms 的机器必须能连接三端。

```bash
export PGSERVICEFILE=/etc/pgmms/pg_service.conf
export PGPASSFILE=/etc/pgmms/pgpass
pgmms doctor --db @a --table public.items
pgmms init --db @a --node A --table public.items
# 开发版可在邀请前分别检查两个目标库
# pgmms join --check --db @b --from @a
# pgmms join --check --db @c --from @a
pgmms invite --db @a | pgmms join --node B --db @b --from @a
pgmms invite --db @a | pgmms join --node C --db @c --from @a
pgmms run --peers @a,@b,@c --once
```

常驻进程只选一种。使用[托管传输](../deploy/pgactive/README.md)时，请先安装扩展并准备好专用目录，然后运行以下命令。

```bash
bash deploy/pgactive/managed.sh run /var/lib/pgmms/relay
```

仅需直传时，运行以下命令。

```bash
pgmms run --peers @a,@b,@c
```

开发版支持 `pgmms join --check --db @b --from @a`。它只读查询两端，无需节点名或邀请。退出码为 0 代表本次预检通过，返回 1 时请查看[权限与空库检查](DEPLOY.md#入组前检查空库和授权)。普通 `join` 会自动重新检查。如果明确提示 `join preflight failed before invitation redemption`，该次操作没有兑换邀请。修复权限后，仍在有效期内且未使用的原邀请可以重试。

开发版的普通 `join` 会在目标数据库申请与 `init` 相同的事务级咨询锁。从空库检查到安装提交都用同一条连接。即便两个服务名指向同一个目标库，也只有先取得锁的一方继续。看到 `join target busy` 时，本次尝试没有兑换邀请。先等另一项操作结束，核对目标库和成员身份，再决定是否还要入组。`--check` 不占锁，也不为后续操作预留目标库。

从 A 邀请，运行服务时把 A 放在第一位，以便新成员信息先传到已有节点。邀请有效期 10 分钟，使用一次后失效。仅在可信终端用管道传递，不要存放在工单、命令参数或代码库里。邀请不能代替数据库授权。目标必须为空，建表、基线数据与注册在目标同一事务内提交。若看到 `join installation unconfirmed after snapshot`，源端已分配成员，目标端结果待确认。请先[核对入组结果](#核对入组结果)。断电、磁盘已满或检查后权限变化都可能中断安装，程序会保留源端身份。核实前不要重新签发邀请。

`run` 逐对执行两个方向的同步，每轮结束默认等待 10 秒。可用 `--interval 5s` 调整。节点离线时该对显示 `retry`，其它节点继续工作。恢复连接后会拉取落后的事务。`pending` 表示有事务被隔离或在等待前置版本。`--once` 在任一对失败或有未处理事务时退出 1。`status` 只描述所查节点，无法证明各库数据完全相同。

## 核对入组结果

入组命令超时或断线时，目标库可能已经提交。等原命令退出，核对服务名和地址，再用原部署角色执行开发版的只读检查。沿用原来的节点名，无需邀请。

```bash
pgmms join --verify --db @b --from @a --node B
```

| `state` | 观察结果和处理 |
|---|---|
| `matched` | A 已为 B 兑换一份邀请。两端组标识、创始节点、节点名、成员标识和活跃状态一致。无需再入组，继续用 `status` 和数据摘要检查同步 |
| `source_only` | A 已分配成员，当前目标库没有 `pgmms` 模式。核对服务是否改指别处、原安装是否结束，保留 A 的记录 |
| `unassigned` | A 未登记该节点名，目标库没有 `pgmms` 模式。先用 `join --check` 确认目标可用，再检查邀请是否仍然有效 |
| `mismatch` | 节点、组、创始节点或兑换记录不符。检查是否选错服务、节点名或备份，暂停重试 |
| `inactive` | 相关成员不活跃或本地名称和登记不一致。查明隔离或退役原因 |
| `unsupported` | 发现托管绑定、退役标记、恢复中的实例、直接安装的 pgactive 或[已登记表的内置订阅](DEPLOY.md#识别内置逻辑订阅)。托管组请按[成员管理](MEMBERSHIP.md)核对 |
| `unknown` | 未取得可信元数据。检查连接、原部署角色、安装和版本，保留现场 |

仅 `matched` 返回 `ok=true` 并退出 0。其他状态退出 1，参数错误退出 2。两端分别读取独立快照。此检查只比对逻辑成员记录，无法区分保留全部标识的非托管克隆库，也无法证明数据已经追平。它不会兑换邀请、改写成员或解除隔离。

## 同一行同时修改

测试时暂停常驻进程，让 A 与 B 先拥有相同的行。两边分别修改这一行的不同字段，然后执行同步。

```bash
psql -X -d demo_a -c "UPDATE items SET name='green tea' WHERE id=1"
psql -X -d demo_b -c 'UPDATE items SET stock=9 WHERE id=1'
pgmms sync --db demo_a --peer demo_b
```

两端应同时看到 green tea 与库存 9。若两端分别把库存改成 7、8，系统保留不同值，冲突事务整体隔离，`sync` 和 `status` 返回 1。不要直接修改内部表或手工重放。部署角色可查询冲突来源和原因。

```sql
SELECT origin, batch, tx, state, reason
FROM pgmms.packets WHERE state <> 'applied' ORDER BY origin, batch;
```

## 哪些修改可以合并

v0.4.0 对每个主键记录行版本，还会按稳定列 ID 记录各来源最近一次改动该列的事件号。假设 A 把数量从 1 改到 2，再改回 1，离线的 B 把 1 改成 3。两端重新连接时，A 会隔离 B 的整笔事务并报告 `overlapping edit`。即使 A 最终值与 B 看到的旧值相同，也能识别 A 的修改。若 B 仅改了备注，两列仍可合并。两端并发写入相同值时会保留双方版本，包括写入 SQL NULL。

删除后复用主键、选定整行裁决结果，都会建立新的行版本边界。离线更新若没有看到这个边界，即使只改了不同列，也会报告 `row boundary changed`。这种情况保留原包供核查，没有可直接裁决的编号。请先保留各端副本，核对原始事务、依赖和业务意图。不要清空内部表或强推旧值。

## 人工裁决

以下命令从 v0.4.0 起提供，需要部署角色。使用 v0.5.0 时，已有组还须[安装回执表并补存归档](ARCHIVE.md#从-v040-升级)。新建组自动安装。升级 v0.3.0 或早期开发版时，请先在隔离副本验证。暂停写入，用旧版本完成同步，确认三端数据与版本一致、没有未决事务，再停旧进程并备份。每个库都用同一新版、原节点名和一张已登记表重跑 `init`，例如 `pgmms init --db @a --node A --table public.items`。升级会锁定已登记表，按当前行版本设置初始边界，保留原身份和审计记录。新版拒绝与尚未升级的库交换数据。全组升级完成后再启动同步和写入，禁止混用旧进程。

1. 在创建邀请的节点执行 `pgmms conflicts --db @a`。输出包含来源、批次、事件数和原因，默认隐藏主键与行值。只有可处理的两条分支才有共同的 `id`。缺少前置版本时，先恢复同步。
2. 核对两条分支的节点名和变更类型。需要查看原值时，把 `id` 复制到下面的变量。导出含旧值、新值和主键，使用私有目录保管，勿发到工单。导出和裁决均记入发起节点的 `pgmms.review_log`。

   ```bash
   case_id='替换成输出中的64位编号'
   umask 077
   review_dir=$(mktemp -d)
   pgmms conflicts --db @a --export "$case_id" > "$review_dir/branches.json"
   ```

3. 业务确认保留 B 的**整行结果**后，在发起节点 A 执行 `pgmms resolve --db @a --conflict "$case_id" --keep B`。选择删除会保留删除版本。重复提交相同选择不再生成新批次。选择不同结果或分支已变化时会拒绝操作。
4. 等待原同步进程投递。手动直传环境可执行 `pgmms run --peers @a,@b,@c --once`。在每端复查 `conflicts`、`status` 和业务结果。裁决先于某条分支抵达时会等待原包，本地写入已变化时会隔离。发起端返回成功仅表示本地提交。

限定两笔事务各含一个事件、来自不同节点、对应同一键，且前置版本与旧行完全一致。不同字段能合并时无需裁决。跨行事务、已知三方竞争或缺少证据时不提供裁决编号。系统仅能判断本地已收到的分支，离线端可能还有未知写入。参见[三节点回归](acceptance/conflicts.md)。

## 导出多方或多行冲突

开发版在接收节点为无法二选一的行冲突显示 `packet_id`。例如 A、B、C 同时插入相同主键，A 收到 B 和 C 的两笔冲突事务后，可分别查看它们。要查看同一笔事务在另一端的记录，须在那一端重新查询编号。

```bash
pgmms conflicts --db @b
packet_id='替换为接收节点 B 列出的 packet_id'
umask 077
review_dir=$(mktemp -d)
pgmms conflicts --db @b --export "$packet_id" > "$review_dir/packet.json"
```

默认列表隐藏主键和行值。成功导出后，`original` 包含该笔事务的所有事件，包括涉及其他行的旧值和新值。接收端会在 `pgmms.review_log` 记一次导出。请保护文件，勿上传到工单或直接回放。导出不会应用任何一行或解除隔离。只有发起节点上的双分支 `id` 支持 `resolve --keep`。结构转换隔离沿用 `hold_id`。

导出、裁决和重复提交同一裁决时，开发版会核对相关原包的摘要与回执，包括事件编号及其顺序。核对失败时保留现场，检查备份和归档。请勿手工改写回执。

## 重试与核对

开发版收到[重复事务包](acceptance/replay.md)时，会重新计算已存原包的摘要，并核对事务标识、接收端当前状态、原因和回执中的事件顺序。核对通过即可安全重试。若原包或回执不一致，本次接收会回滚。请保留现场并检查备份及归档，切勿手工补写回执。这项检查仅针对本次收到的重复包。

接收节点重新开机后，先确认 PostgreSQL 已在原数据目录完成恢复并开始接受连接。保持现有轮询进程运行，观察各方向补传和后续空闲轮次。检查节点身份、未决事务及业务数据摘要。详见[提交前整机断电与恢复](acceptance/power.md)。

v0.9.0 预览版中，非交互 psql 报告连接失败时，`doctor`、`init` 和 `status` 退出码为 1，显示 `database connection failed`。如果刚轮换过密码，检查服务使用的口令文件是否更新，使用受保护的终端查看数据库连接日志。不要把密码写入命令行。

v0.9.0 预览版的常驻 `pgmms run` 按节点对分别等待重连。[psql 的非交互连接失败](https://www.postgresql.org/docs/18/app-psql.html#APP-PSQL-EXIT-STATUS)会报告 `state=retry` 和 `reason=connection`，认证失败也可能得到这个结果。请检查网络、服务配置和凭据。建议在各服务中设置合理的 `connect_timeout`，避免单次连接长时间占用整轮。

连续失败时，随机等待范围从 1 至 2 秒逐次翻倍，最多为 30 至 60 秒。等待期内该对跳过本轮连接，`retry_after_ms` 给出剩余等待毫秒数。到期后在轮询再次到达该对时重试。实际间隔还取决于其它节点耗时与 `--interval`。成功或出现其它类型的错误时重置等待。其它节点对照常轮询。单轮 `--once` 及调用它的托管脚本不跨轮保存等待状态。参见[三台虚拟机断网实测](acceptance/network.md)。

从 v0.3.0 起，`run --once` 输出每对节点的 `elapsed_ms`。中断时进程尽量输出已检查的连接对并返回失败。先确认旧进程已经退出，保留输出，再用原服务列表重试。比较每个来源的批次和按主键排序的业务内容。仅凭行数或本地未决数不能确定各端一致，见[三节点超时与补传](acceptance/three-guests.md#长测中断与补传)。

空闲时每端读取一次身份、成员、表结构、待封包事件和批次范围。双方已追平且没有新成员需要介绍时，跳过空包写入和应用锁。历史批次中间有缺口、发送端序号回退或成员不活跃时，同步失败。若持续失败，保留各端历史，检查来源和缺失范围。不要手工移动批次号。扫描仍随保留历史增长，批次连续性也无法证明每条业务行内容正确。

## 预览范围

- 直传和 pgactive 传输共用持久事务包与业务收件箱。同步进程同时拥有各库部署角色的访问能力。仅用于受信任的独立实验环境。证书自动分配和凭据撤销尚未交付。
- 使用 UTF8、普通持久表、内置支持类型和显式主键。复制范围比本地捕获更窄。暂不支持默认值、标识列、额外唯一约束、外键、检查约束、RLS、自定义触发器及分区。新库不会复制角色、授权或非唯一索引。请勿在受管表上自行执行 DDL。
- 初始快照、事务和 JSON 编码需要内存。仅适合小规模实验，不能依据单次测试推断容量。同步应用时会短暂阻止同表的其它写入，超时后重试。暂不清理日志。
- 不同字段的合并基于行前像和字段值。相同字段的不同并发结果、删除竞争和前置版本缺失会保留记录。冲突裁决传播、复杂因果链、多方同字段竞争还需后续验收。库存、扣款等业务请使用单键写入归属或业务流水。
- 首次从 v0.1.0 演练升级时，先备份并停止写入，对原库使用相同节点名和表名再次执行 `init`。旧日志保留，入组快照覆盖当前已有行。升级后不要再用旧 CLI 修改内部结构。
