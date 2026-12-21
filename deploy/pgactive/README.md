# 独立 pgactive 传输实验

**开发分支功能，尚未发布。** Linux 上先按[双向同步指南](../../docs/SYNC.md)建立三个业务节点。每个节点另备一个独立 PostgreSQL 18.7 实例安装 pgactive 2.1.10，业务库不得安装 pgactive。三个传输实例各有自己的数据目录和 WAL，部署端需要能访问它们。

在空白传输库 TA 安装扩展后、创建复制组之前，用部署角色执行 [relay.sql](relay.sql)。按 pgactive 上游流程建组，再从 TA 加入 TB 和 TC。用三个 libpq 服务名 `ta`、`tb`、`tc` 指向这三个受信任的传输库。不要向业务应用授予访问权限。此阶段需要提前建好传输组，自动管理其生命周期仍在开发。

```bash
pgmms run --peers @a,@b,@c --via @ta,@tb,@tc --once
```

业务库和传输库按顺序对应。每次向源端传输表写入不可变事务包，pgactive 将它复制到其他传输库，目标端按批次读回并复核来源、摘要与结构。两种方式都通过同一个业务收件箱提交。无新增数据的一轮不会探测所有复制槽，不能单凭空闲轮次判定通道健康。

| 输出 | 含义 |
|---|---|
| `pgactive` | 从接收方传输库读到预期事务包，已核对摘要 |
| `direct-slot-lost` | 发布侧检测到本库 pgactive 槽失效，保守地对该来源使用业务日志直传 |
| `direct-lag` | 等待期间未收齐传输包，使用业务日志直传 |
| `direct` | 未配置传输库 |
| `retry` | 某对数据库访问失败或校验不通过，本轮该对未完成 |

## 在隔离容器复现

准备与 PG18.7 Debian 12 amd64 镜像匹配的扩展。参考验证源码为 [aws/pgactive v2.1.10](https://github.com/aws/pgactive/tree/c3829ddb81c8c8e927b6e5a0baba3b1a016fcb52)。只使用从已核验源码构建的包。以下命令在配齐 PG18.7 开发头文件和静态库的构建环境内，从 pgactive 源码目录执行。

```bash
set -euo pipefail
export PG_CONFIG=/usr/lib/postgresql/18/bin/pg_config
export PATH=/usr/lib/postgresql/18/bin:$PATH
export LIBRARY_PATH=/usr/lib/postgresql/18/lib
stage=$(mktemp -d)
echo c3829ddb > .distgitrev
sh configure PG_CONFIG="$PG_CONFIG"
libs="-Wl,--start-group -lpgfeutils -lpgcommon -lpgport -lpq -Wl,--end-group -lzstd -llz4 -lssl -lcrypto -lz -lm"
make -j4 with_llvm=no PG_CONFIG_LIBS="$libs"
make with_llvm=no PG_CONFIG_LIBS="$libs" DESTDIR="$stage" install
tar czf pgactive-test.tgz -C "$stage" usr
```

在 PGMultiMasterSync 源码根目录运行 `make relay-test PGACTIVE_BUNDLE=/path/to/pgactive-test.tgz`。测试容器使用 `--network none` 和临时目录。只在容器内的专用库缩小 WAL 保留量、停止 TC、切换 WAL 并触发检查点。脚本要求读到真实的 `lost` 与 `wal_removed`。

## 本轮结果与边界

[六实例回归](../../tests/relay.sh)在 Linux amd64、PG18.7、pgactive 2.1.10 组合上通过。三个业务实例和三个传输实例均位于同一隔离容器，共六个活跃的 pgactive 出站复制槽。验证了六个方向都使用传输库且无回放环路。

2026-12-21 使用 [00fdbbc](https://github.com/cuipengdba/PGMultiMasterSync/commit/00fdbbc) 的 Linux amd64 程序执行 T01 容器回归。先停止 C 及其传输库 TC。A、B 各在一笔事务内新增 5,000 行，修改一行，删除另一行。常驻进程报告重试时，A、B 已各收到对端数据。TC、C 使用原目录启动后，常驻进程完成补传，C 的节点和组标识未变。两笔事务各投递给两个目标，四次均经 pgactive。脚本发现直传就判失败。

| 节点 | 总行数 | 删除键残留 | 已更新 | 已应用事务包 | 未决事务 | 本地产生的事件 |
|---|---:|---:|---:|---:|---:|---:|
| A | 10,001 | 0 | 2 | 5 | 0 | 5,003 |
| B | 10,001 | 0 | 2 | 5 | 0 | 5,003 |
| C | 10,001 | 0 | 2 | 5 | 0 | 1 |

三端行摘要均为 `2ac89a5b939ae9136a15ca27ad923024`。随后单独停止 TC 并限制 TA 的 WAL 保留量，确认 TA 到 TC 的槽报告 `lost / wal_removed`。A 侧新增和更新、C 侧独立新增、更新和删除最终都在三个业务节点生效，三端各有 10,004 行，未决事务为零。完整脚本退出码为 0。

此实验未重建已经失效的传输槽，也没有验证独立主机、归档丢失或成员身份代次。因此 T02 仍未整体验收。传输层记录完整业务行镜像，须采用与业务数据同级的访问控制与存储保护。
