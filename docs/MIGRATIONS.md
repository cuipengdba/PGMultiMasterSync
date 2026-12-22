# 节点离线时改名、加列与扩宽

[首页](../README.md) · [English](en/MIGRATIONS.md) · [三端验证](acceptance/migrations.md) · [冲突处理](SYNC.md#人工裁决)

**仅适用于 v0.7.0-dev 实验环境。** 已发布的 v0.6.0 没有此命令。当前由建组节点统一提交结构变更，其他成员与它同步时自动追赶。表数据仍可多点写入。示例中 A 是建组节点，B 在线，C 暂时断开同步。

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

发现未知结构、迁移记录被修改或历史缺段时，保留各库原始数据和历史，暂停变更，核对备份。不要直接修改内部表、重新建列或清理旧事务。受管列发生未登记变化后，该表的捕获触发器会拒绝写入，受影响的同步连接暂停。

删列、缩窄、强制非空、主键修改、远端任意 SQL 均不在支持范围。T07 的影子列和未知分支隔离仍未完成。当前同步连接会受未知分支影响，不能保证无关表继续传输。
