# 节点离线时改名、加列与扩宽

[首页](../README.md) · [English](en/MIGRATIONS.md) · [三端验证](acceptance/migrations.md) · [冲突处理](SYNC.md#人工裁决)

**仅适用于 v0.7.0 隔离实验。** v0.6.0 没有此命令。当前由建组节点统一提交结构变更，其他成员与它同步时自动追赶。表数据仍可多点写入。示例中 A 是建组节点，B 在线，C 暂时断开同步。

## 第一次从 v0.6.0 升级

先保存各库备份、事务归档和原配置。暂停旧的同步进程，核对三个库均无缺包或未登记的结构变化。将发起同步的机器及各运维入口切换到同一份新程序。对每个业务库用原节点名和一张已登记表执行一次 `init`，在第一次迁移前完成所有库的升级。若有旧库无法连接，等它回来完成这一步。之后同一版本下的常规变更允许成员离线。

```bash
pgmms init --db @a --node A --table public.items
pgmms init --db @b --node B --table public.items
pgmms init --db @c --node C --table public.items
```

核对各端 `status` 的 `layout_ok`、`migrations_ok` 和 `history_ok` 为 true，初始 `ddl_revision` 为 0。旧组升级保留已有表列 ID、业务行和已封包的事务。升级后恢复原来的同步进程。迁移后不要混用旧程序，旧客户端无法解释新版事件。

## 提交一份 SQL 文件

假设 `public.items` 有非主键列 `note varchar(12)`。确保应用可以识别新列名，先在测试副本验证依赖视图和锁等待。当前没有旧列名兼容视图。

```bash
cat >001-items.sql <<'SQL'
ALTER TABLE public.items RENAME COLUMN note TO title;
ALTER TABLE public.items ALTER COLUMN title TYPE varchar(80);
ALTER TABLE public.items ADD COLUMN extra text;
SQL

pgmms migrate --db @a 001-items.sql
pgmms status --db @a
```

返回 `revision`、`applied`、操作数和历史摘要 `tip`。这张回执仅代表 A 的本地事务已提交。执行结果不确定时，使用相同文件名和相同内容重试。已成功的迁移返回原版本和 `applied=false`。相同文件名不可提交另一份计划。

- 直传组继续用 `pgmms run --peers @a,@b,@c`。一次性核对可用 `pgmms run --once --peers @a,@b,@c`。按建组节点在前的顺序填写。托管组沿用原目录和控制器，不另起直传进程。
- 同步到 C 时，先核对成员、现有结构和历史，封存 C 的旧写入。C 在一个事务中顺序执行缺少的版本，然后交换数据。B 不会代表 A 发布变更。若 A 离线，B 与 C 仅在已对齐的版本下互传。
- 逐端核对版本、冲突和缺包。检查 C 时运行 `pgmms status --db @c`。查到同列冲突时执行 `pgmms conflicts --db @a`，按业务规则决定保留哪份原始事务。跨版本改名沿用原列 ID。同名新增列分配新 ID，旧写入不会清空它的新值。

## 目前允许的 SQL

| 操作 | 支持范围 |
|---|---|
| ADD COLUMN | 允许空值且没有默认值。类型为 smallint、integer、bigint、text、boolean、uuid、date 或 varchar(n) |
| RENAME COLUMN | 非主键列改名 |
| ALTER COLUMN … TYPE | smallint 到 integer 或 bigint，integer 到 bigint，带长度的 varchar 扩到更长的 varchar 或 text |

每条语句都以 `ALTER TABLE schema.table` 开始。每份文件 1 至 32 条语句，最多 64 KiB，用分号分隔。只用未加引号的常规英文标识符，不支持注释、表达式、客户端指令。文件名以英文字母或数字开头，主体最多 63 字符，可带下划线或短横线，后缀为 `.sql`。首次迁移后固定受管表范围。

## 失败时怎样处理

单库迁移会对所有受管表申请排他锁，等待锁的超时为 5 秒。类型变更可能重写整张表，先安排低峰窗口。任一步失败，当前库本次的变更和封包一起回滚。其他已升级成员保留进度。核对依赖、空间和锁后重试原命令或等待下一轮同步。多库之间没有全局原子提交。

发现未知结构、迁移记录被修改或历史缺段时，保留各库原始数据和历史，暂停变更，核对备份。不要直接修改内部表、重新建列或清理旧事务。

## 未登记的列变更

同一登记版本下，若只有部分表的实际列定义发生变化，异常表拒绝本地写入。涉及它的远端事务整笔等待，依赖的后续更新也等待。其他独立事务继续同步。整张表被替换、主键或触发器失效、历史不一致等异常仍会阻止同步。不同登记版本间的迁移仍要求原结构可验证。

```bash
pgmms status --db @c
pgmms conflicts --db @c
```

`layout_ok=false` 标出异常表，`schema_holds` 统计当前因结构差异等待的事务。同步报告 `blocked_tables` 时继续返回非零退出码。列表中的 `hold_id` 用于在本机查回原始事务及登记和实测的列定义。不要用 `resolve --keep` 处理结构问题。仅在受保护目录中按需导出，文件包含业务数据。

```bash
umask 077
pgmms conflicts --db @c --export "$hold_id" >held.json
```

核实表的原始定义及数据后，由维护人员修复本地差异。下一轮即使没有新写入也会重试已经修复的表。原列被删除后重建不视为恢复。还有等待事务时不要将数据库当作已追平。已有早期 v0.7 开发组也要在各端用原参数重复一次 `init` 安装新逻辑。详见[三端验证](acceptance/isolation.md)。

## 预演不兼容变更

把需要缩窄的列、准备停用的列或拟设为非空的列单独写入一个文件。每个文件只有一条语句，主键不可修改。假设原表有 `name varchar(100)`、`optional text`、`remark text` 三列。

```bash
echo 'ALTER TABLE public.items ALTER COLUMN name TYPE varchar(40);' >101.sql
echo 'ALTER TABLE public.items ALTER COLUMN optional SET NOT NULL;' >102.sql
echo 'ALTER TABLE public.items DROP COLUMN remark;' >103.sql
pgmms migrate --db @a --stage 101.sql
pgmms migrate --db @a --stage 102.sql
pgmms migrate --db @a --stage 103.sql
```

**预演会改变同步行为。** 它不修改业务列，但会在各端创建影子记录，并暂存不符合提案的传入事务。原库仍可按照原结构写入。第一次预演需要在锁内扫描受影响的表。影子表含原始业务数据和主键，按敏感数据管理，只适用于小型实验库。

| 观察项 | 含义 |
|---|---|
| `mode=staged` | 已登记规则，业务表的类型和约束保持原样 |
| `status` 中的 `staged`、`unrepresentable` | 活跃提案和当前不符合提案的字段值数量。按字符而非字节判断长度 |
| `conversion_holds` | 该节点因规则不满足而整笔等待的事务数。涉及同一键的后继可能另计为等待前置事务 |
| `conflicts` 中的 `hold_id` | 用于受控导出原包与规则原因。默认输出不含业务行值 |

`pgmms.shadow_values` 按提案和主键保存首次观察值、当前值与候选值。超过长度时不执行强制截断，候选值为空。准备停用的字段不产生候选值，旧节点仍写入该字段时保留原始事务。撤回规则或删除业务行不会自动清理首次观察值。新成员从入组时的快照建立活跃提案的影子记录，旧成员自己的观察历史保留在原库。

如果 40 个字符不足，可按当前列名提交新的宽度提案。新文件取代同一列的旧宽度规则。也可以按原文件名撤回活跃提案，无需再次提供文件内容。

```bash
echo 'ALTER TABLE public.items ALTER COLUMN name TYPE varchar(80);' >104.sql
pgmms migrate --db @a --stage 104.sql
pgmms migrate --db @a --withdraw 102.sql
pgmms migrate --db @a --withdraw 103.sql
```

下一轮同步会重新判断积压事务。空值和旧备注按原值恢复，不自动填默认值。撤回操作也会记录新版本，不会复活被替代的旧提案。要撤回当前宽度提案可使用 `--withdraw 104.sql`。此预览不提供物理删列、缩窄或启用强制非空的最终切换。即使没有异常，仍需核对各端版本和积压。[三端验证记录](acceptance/shadow.md)给出了具体步骤和结果。
