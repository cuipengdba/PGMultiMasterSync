# 本地捕获使用说明

## 快速体验

构建需要 Go 1.25 或更高版本。运行需要 PATH 中可用的 `psql`，数据库为 PostgreSQL 18.7 或更高的 18.x 小版本。已在 Linux amd64、PostgreSQL 18.7、Go 1.27.4 上验证。没有第三方 Go 依赖，SQL 会随程序一起编译。

```bash
make build
./bin/pgmms version
```

下面的命令新建一个实验库。以具备建库权限的测试角色运行，或者改用已创建的空库和该库的受信任部署角色。生产业务账号不应拥有受管表或内部日志表。连接参数沿用 `PGHOST`、`PGPORT`、`PGUSER` 和 `PGPASSFILE`，默认走本机 Unix socket。工具不会交互式询问密码。

```bash
createdb pgmms_demo
psql -X -v ON_ERROR_STOP=1 -d pgmms_demo -c \
  'CREATE TABLE public.items (id bigint PRIMARY KEY, name text, stock integer)'

./bin/pgmms doctor --db pgmms_demo --table public.items
./bin/pgmms init --db pgmms_demo --node A --table public.items

psql -X -v ON_ERROR_STOP=1 -d pgmms_demo <<'SQL'
BEGIN;
INSERT INTO public.items VALUES (1, 'tea', 100);
UPDATE public.items SET stock = 90 WHERE id = 1;
COMMIT;

BEGIN;
DELETE FROM public.items WHERE id = 1;
ROLLBACK;
SQL

./bin/pgmms status --db pgmms_demo
psql -X -d pgmms_demo -c \
  'SELECT event_id, txid, op, old_row, new_row FROM pgmms.outbox ORDER BY event_id'
```

预期 `status` 返回 `ok: true`、`mode: local_capture` 和 `events: 2`。两条事件共享同一个 `txid`。回滚的 DELETE 没有日志，业务行仍在。示例最后一条 SQL 用于检查测试数据，实际环境应限制行镜像的读取权限。

## 命令

| 命令 | 行为 |
|---|---|
| `pgmms doctor --db shop [--table public.items]` | 只读检查版本、可写状态、内部模式冲突和可选的表类型、列、主键。开发版增加[登记权限检查](DEPLOY.md#登记前检查权限)，最终结果由 init 判断 |
| `pgmms init --db shop --node A --table public.items` | 原子创建本地节点与一张表的捕获规则。相同参数重复执行返回 `initialized: false`。追加表时沿用同一节点名和部署角色 |
| `pgmms status --db shop` | 检查本地注册、列结构、主键、触发器、事务回执及缺包数量。远端状态需另行核对 |
| `pgmms run --peers @a,@b,@c --baseline SHA256` | 用 `PGMMS_ARCHIVE` 目录中的[健康基线](RECOVERY.md)作为普通补包失败后的恢复依据 |
| `pgmms baseline --peers @a,@b,@c` | v0.8.0 新增。健康时保存[共同基线](BASELINE.md)，用 `--check` 加摘要进行只读对账 |
| `pgmms archive --db shop` | 使用 `PGMMS_ARCHIVE` 核对已封包的历史，补存归档，并按本地回执尝试恢复缺包。见[归档说明](ARCHIVE.md) |
| `pgmms version` | 显示当前开发版本 |

成功退出码为 0，检查失败、状态异常或数据库操作失败为 1，参数错误为 2。数据库命令的成功结果为 JSON。若连接中断或超时，先用原部署角色执行 `status`，再决定是否重复初始化。

v0.7.0 使用 [`pgmms migrate --db @a 001-items.sql`](MIGRATIONS.md) 提交加列、改名和无损扩宽。各库的 `ddl_revision` 表示业务结构版本，`migrations_ok` 核对迁移记录。固定的 `schema_version` 表示内部安装格式。

v0.7.0 会在整体和每张受管表上报告 `layout_ok`。若为 `false`，暂停对受影响表的写入并保留各端数据，核查列变更记录和原始定义。不要直接删除或重建列。重复执行 `init` 不会接纳变更后的列。见[五类列变更回归](acceptance/layout.md)。

## 当前限制

- 只接受显式指定的单张普通持久化表，有有效主键，支持复合主键。表名采用简单小写 `schema.table`。拒绝分区、继承、生成列、保留模式和已经安装 pgactive 的业务库。
- 接收布尔、整型、numeric、text、varchar、char、UUID、bytea、date、time、timestamp 和 timestamptz。暂不接收 JSON、数组、浮点数、自定义类型等其他列类型。行镜像为 JSONB，不提供字节级还原承诺。
- `init` 需要创建模式、表、函数和触发器的权限，会短暂加表锁，锁等待上限 5 秒。只记录初始化后的 DML，不扫描已有行。受管表上的主键值变更和 TRUNCATE 会被拒绝。
- 使用受信任、权限有限的部署角色。应用角色只授予业务表 DML，不授予对象所有权、禁用触发器或更改复制角色的能力。内部触发器使用固定搜索路径的 SECURITY DEFINER 函数。当前阶段不允许在受管表上自行执行 DDL，状态检查未覆盖所有结构变化。
- 行镜像与业务事务一同提交，撤销时一同回滚。事件编号是本地标识，可能跳号，不能按最大编号推断提交顺序或复制进度。日志和可选的本地归档均包含敏感业务数据，尚未实现自动清理。注意测试库容量和访问控制。

## 验证

```bash
make test          # Go 单元测试和静态检查
make integration   # Linux Docker 内启动临时 PG18.7，隔离网络，退出后移除容器
```

集成测试使用独立数据目录和 Unix socket，不连接已有数据库。覆盖幂等安装、失败回滚、普通账号权限、复合主键、跨表事务、外置大字段、空值、禁用触发器等用例。可通过 `PG_IMAGE` 覆盖默认的 Linux amd64 测试镜像。
