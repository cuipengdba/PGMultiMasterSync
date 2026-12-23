# 独立 pgactive 传输实验

**v0.9.0 隔离测试预览。** Linux 上先按[同步指南](../../docs/SYNC.md#三个独立-postgresql-服务)建立三个业务节点。业务库不得安装 pgactive。托管模式和自行部署模式二选一。每个业务组只运行一个控制进程。

## 托管模式

v0.9.0 预览版在启动已有传输实例时，会在三个业务成员均已核验、复制槽尚未全部活跃的情况下短暂等待。控制器每隔 250 毫秒复查，最多发起 40 次，10 秒后不再发起新检查。仍未就绪则保留原有直传和重试逻辑。确认 WAL 丢失、成员不全或身份异常时不会进入这段等待。参见[断网演练](../../docs/acceptance/managed-network.md)和[持续运行验收](../../docs/SOAK.md)。

已有 v0.8.0 组可参考[受管组升级和回退](../../docs/UPGRADE.md)。[三台虚拟机演练](../../docs/acceptance/upgrade.md)覆盖归档路径不可用时的失败、旧版补传和再次升级。

已有 v0.5.0 组需要先[重新登记并绑定原控制器](../../docs/MEMBERSHIP.md#从-v050-升级)。部署账号须能调用 `pg_control_system()`。保留发布包的完整目录，`managed.sh` 会加载同目录的 `membership.sh` 和 `maintenance.sh`。独立传输实例启动与关闭分别最多等待 240 秒，超时仍报告失败。

已有 v0.4.0 组请先[升级并安装回执表](../../docs/ARCHIVE.md#从-v040-升级)。需要归档时，将 `PGMMS_ARCHIVE` 设为控制账号独占的 0700 目录，放在传输目录之外。控制器会将这个设置传给直传和 pgactive 同步进程。已知缺包无法从归档恢复时，控制器不会切换到新一代。见[WAL 清理与缺包同时发生的试验](../../docs/acceptance/archive.md)。

一台 Linux 控制机为 A、B、C 各创建一个独立 PG18 数据目录。三个传输实例只通过本机 Unix 套接字连接，使用专用系统账号和 peer 认证。控制机需要 PostgreSQL 18.7、pgactive 2.1.10、Bash、flock、GNU coreutils 和与托管脚本版本一致的 `pgmms`。发布包包含托管脚本，扩展需要单独安装。将同一套 PostgreSQL 命令放在 PATH 前端。不要用 root 运行或配置指向业务数据目录的路径。

配置[三个 libpq 服务](../../configs/pg_service.conf.example)和权限为 0600 的密码文件。保留服务别名 `pgmms_ta`、`pgmms_tb`、`pgmms_tc` 给控制器。默认业务服务为 `@a,@b,@c`。自定义时设置 `PGMMS_PEERS`，创建邀请的节点排第一。不要设置 `PGSERVICE` 或 `PGHOSTADDR`。先停止旧的同步轮询进程，确保控制机的本地文件系统有足够空间保存新旧两组日志。

```bash
export PGSERVICEFILE=/etc/pgmms/pg_service.conf
export PGPASSFILE=/etc/pgmms/pgpass
bash deploy/pgactive/managed.sh run /var/lib/pgmms/relay
```

父目录应归专用账号所有。首次运行时，最后一级目录须不存在或是权限为 0700 的空目录。不要使用符号链接。控制器锁定目录，核对业务 UUID 和顺序，再通过直传完成成员介绍。实例私有目录、传输库和探针均由脚本创建，后续每轮结束后等待 10 秒。`once` 执行一轮并保留传输进程，`stop` 只关闭本目录托管的实例。常驻模式请向控制进程发送 TERM 并等待退出。

### 停止传输实例

从 v1.0.0-dev 的[关停修复](../../docs/acceptance/managed-stop.md)开始，给前台控制器发 TERM 或在控制器退出后执行下方命令，都会先核对现有传输目录和系统标识。发现身份不符会中止本次关停。核对通过后，并行请求各实例正常关闭。若正在重建，还会处理上一代实例。此命令不会退役成员或停止业务库。

```bash
bash deploy/pgactive/managed.sh stop /var/lib/pgmms/relay
```

控制器保持目录锁，等所有关停请求返回后再报告结果。每个 `pg_ctl` 的等待参数为 240 秒。存储阻塞也可能拖慢身份核对和文件访问，整个命令可能用时更长。失败时检查传输实例日志和磁盘状态，恢复后用原目录重试同一条命令。保留 PID 文件和原始目录。升级时成套替换控制器和成员脚本。

### 创建传输实例

v0.9.0 预览版先在本代的私有临时目录执行 `initdb`。完成配置和同步后，控制器记录实例编号，原子改名并再次比对编号，然后才启动该实例。进程在初始化期间退出时，重试会使用新的临时目录。控制器不会启动或自动删除未完成的目录。若改名后中断，控制器必须核对事先保存的编号和未启动状态才能继续。缺少证明或编号不一致时停止，保留现场。

默认使用 PostgreSQL 的 `fsync` 初始化选项。Linux 专用测试卷上如果逐文件同步耗时过长，可以在启动托管进程前设置 `PGMMS_INITDB_SYNC_METHOD=syncfs`。此选项只影响新建传输实例。它会刷新所在文件系统的其他待写数据，共享卷上可能更慢。Linux 5.8 以前的内核可能无法把写入错误报告给 PostgreSQL。请先阅读 [PostgreSQL 18 初始化选项](https://www.postgresql.org/docs/18/app-initdb.html)和[文件系统同步注意事项](https://www.postgresql.org/docs/18/runtime-config-error-handling.html)。不要关闭同步来加快初始化。

### 识别与恢复

- `state` 中的 `active N` 表示第 N 代已通过双向探针和业务核对。`building N` 表示正在构建。不要编辑状态、成员、槽或 LSN。
- 有业务端离线时，仅对已核验的其余两端直传并报告本轮失败。三个业务库重新可达后再检查传输组。机器重启后可用原目录重新运行。身份或业务组变化会阻止正常切换。
- 确认 `lost / wal_removed` 且成员就绪后，先直传并核对业务历史。控制器登记失效槽对应的目标，再用同一事务写入维护回执并移出旧传输成员。核对原因、成员和代次后隔离原实例，重建三端并验证六向传输。未知移除、历史缺口和未决冲突都会阻止切回。永久移出业务节点请阅读[退役步骤](../../docs/MEMBERSHIP.md#人工退役)。
- 开发版在首次启动传输实例前运行 PostgreSQL 18 的 [pg_checksums --check](https://www.postgresql.org/docs/18/app-pgchecksums.html)。请把它与 `initdb`、`pg_ctl` 放在同一套工具路径下。目录必须属于正在构建的代次，系统标识必须与安装记录一致，且没有启动痕迹。若校验明确报告坏页，控制器将尚未固定身份的目录原样移至相邻的 `.damaged` 目录，在同一代内重新初始化这一台。每代每台实例只允许这样替换一次。
- 身份存疑或扫描结果不明确时，控制器会停止本轮切换。若扫描发现坏页，但实例身份已固定或隔离路径已占用，也会停止切换。保留现场核查存储和日志，切勿删除身份记录或手动启动隔离目录。这项检查不处理已运行实例或业务库的数据损坏。见[受损候选实例演练](../../docs/acceptance/managed-damage.md)。
- 重试沿用同一待建代次。每次建组最多在内存中拼接一整份事务摘要清单，仅适合小规模验证。控制机、存储和账号均是共享故障点。旧代次保留，尚无自动清理、跨机凭据撤销或外部接管功能。

## 自行部署模式

每个节点另备一个独立 PostgreSQL 18.7 实例安装 pgactive 2.1.10。在空白传输库 TA 安装扩展后、创建复制组之前，用部署角色执行 [relay.sql](relay.sql)。按 pgactive 上游流程建组，再从 TA 加入 TB 和 TC。用三个 libpq 服务名 `ta`、`tb`、`tc` 指向受信任的传输库。不要向业务应用授予访问权限。直接使用 `--via` 时，程序没有权限管理这些实例的生命周期。

```bash
pgmms run --peers @a,@b,@c --via @ta,@tb,@tc --once
```

业务库和传输库按顺序对应。每次向源端传输表写入不可变事务包，pgactive 将它复制到其他传输库，目标端按批次读回并复核来源、摘要与结构。两种方式都通过同一个业务收件箱提交。无新增数据的一轮不会探测所有复制槽，不能单凭空闲轮次判定通道健康。

| 输出 | 含义 |
|---|---|
| `pgactive` | 从接收方传输库读到预期事务包，已核对摘要 |
| `direct-slot-lost` | 发布侧检测到本库 pgactive 槽失效，保守地对该来源使用业务日志直传 |
| `direct-lag` | 已确认发布，但等待结束后仍未收齐传输包，使用业务日志直传 |
| `direct-read-timeout` | 发布已确认，读取超出传输时限，改走同一业务收件箱直传。上层任务取消时停止投递 |
| `direct` | 未配置传输库 |
| `retry` | 某对数据库访问失败或校验不通过，本轮该对未完成 |

传输库读取通过 PG18 的 `psql` 绑定参数在只读事务内完成。未确认发布时，不把超时视作已投递。`reason` 为 `relay-publish-timeout` 时请保留原始事务并让下一轮按原批次重试。`relay-publish`、`relay-read` 表示发布或读取未通过校验。`relay-mismatch` 表示部分或全部返回批次与发送端不符，停止该方向投递并排查映射和历史。任意一页直传都会保留直传标记，不能据此将待建通道切为健康状态。

每次尝试的发布和读取共用 12 秒。读取未收齐时依次等待 100、200、400、800 毫秒，此后每次最长等待 1 秒。第 10 秒附近安排最后一次读取，最多预留 2 秒给该次查询。方向报告的 `relay_polls` 是所有页的读取尝试总数，未读取时省略。参见[延迟与停库实测](../../docs/acceptance/managed-t01.md)。

v0.4.0 对[发布回执超时](../../docs/acceptance/v0.3.0.md#发布包连续运行中断)增加一次原样重试。每轮每个方向只有一次额外机会，所有页共用。程序在同一发布库提交相同事务包，逐项核对已有包的标识、内容和摘要，仍受调用方与节点对的期限约束。成功后方向报告含 `publish_retries: 1`。如果再次超时，报告 `relay-publish-timeout`，不确认投递，也不转直传。发布被拒绝、数据不符或用户取消均不会触发这次重试。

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

### 复现常驻恢复和原生双向回放检查

使用相同的本地扩展包，依次执行以下两个独立演练。它们都只在禁用外网的临时容器内创建专用业务库。

```bash
export PGACTIVE_BUNDLE=/path/to/pgactive-test.tgz
make managed-test PGMMS_SCENARIO=daemon
make native-test
```

- [常驻恢复](../../docs/acceptance/daemon.md)在旧结构写入和传输槽丢失后启动一次 `managed.sh run`，让新组第三个实例第一次初始化失败。检查同一个控制器能否自动续跑、保留前两个实例、恢复六向并正常停止。
- [原生回放检查](../../docs/acceptance/native.md)先让两个业务库用 pgactive 相互复制，再确认 `doctor` 和 `init` 都拒绝叠加写入。业务库注册后再安装 pgactive 时，开发版 `status` 也会返回非零。测试在一次性实例中停写并核对原表，拆除原生组及扩展后，使用 A 和 B 上的新空库恢复双向同步。旧 B 库保留。重装扩展会阻止同步，移除后可继续补传。切勿直接在业务环境执行拆组测试。

## 可选的 pgactive 断线补丁

仅用于 2.1.10 对应提交的源码副本。补丁针对连接断开后仍向操作系统登记旧文件描述符的问题。它保留 pgactive 的异常退出与后台重连机制。它不会延长超时、关闭刷盘或阻止连接断开。未在已运行的实例上替换动态库。

从 PGMultiMasterSync 根目录执行下列命令，再进入 `$export_dir` 按上节步骤编译。先用原版扩展归档运行 `make timeout-reference PGACTIVE_BUNDLE=/path/to/original.tgz`，再用修订版归档运行 `make timeout-test PGACTIVE_BUNDLE=/path/to/patched.tgz`。两项均会在一次性容器内暂停应用进程和立即关闭发送端测试实例，不能用于业务数据库。

```bash
set -euo pipefail
export_dir=$(mktemp -d)
git -C /path/to/pgactive archive c3829ddb81c8c8e927b6e5a0baba3b1a016fcb52 | tar xf - -C "$export_dir"
bash deploy/pgactive/patches/apply.sh "$export_dir"
```

脚本核对修改前后文件的 SHA-256。未知版本会中止，重复应用已核验的补丁不会二次修改。参阅[断线对照记录](../../docs/acceptance/relay-timeout.md)及上游 [LICENSE](patches/LICENSE) 和 [NOTICE](patches/NOTICE)。

## 本轮结果与边界

[六实例回归](../../tests/relay.sh)在 Linux amd64、PG18.7、pgactive 2.1.10 组合上通过。三个业务实例和三个传输实例均位于同一隔离容器，共六个活跃的 pgactive 出站复制槽。验证了六个方向都使用传输库且无回放环路。

2026-12-21 使用 [00fdbbc](https://github.com/cuipengdba/PGMultiMasterSync/commit/00fdbbc) 的 Linux amd64 程序执行 T01 容器回归。先停止 C 及其传输库 TC。A、B 各在一笔事务内新增 5,000 行，修改一行，删除另一行。常驻进程报告重试时，A、B 已各收到对端数据。TC、C 使用原目录启动后，常驻进程完成补传，C 的节点和组标识未变。两笔事务各投递给两个目标，四次均经 pgactive。脚本发现直传就判失败。

| 节点 | 总行数 | 删除键残留 | 已更新 | 已应用事务包 | 未决事务 | 本地产生的事件 |
|---|---:|---:|---:|---:|---:|---:|
| A | 10,001 | 0 | 2 | 5 | 0 | 5,003 |
| B | 10,001 | 0 | 2 | 5 | 0 | 5,003 |
| C | 10,001 | 0 | 2 | 5 | 0 | 1 |

三端行摘要均为 `2ac89a5b939ae9136a15ca27ad923024`。随后单独停止 TC 并限制 TA 的 WAL 保留量，确认 TA 到 TC 的槽报告 `lost / wal_removed`。A 侧新增和更新、C 侧独立新增、更新和删除最终都在三个业务节点生效，三端各有 10,004 行，未决事务为零。完整脚本退出码为 0。

自行部署模式的实验到此结束。托管模式请运行 `make managed-test PGACTIVE_BUNDLE=/path/to/pgactive-test.tgz`。该测试还会在开始创建第二代时注入故障，检查重试是否沿用原任务，并核对恢复期间的写入。详见[托管恢复记录](../../docs/acceptance/managed.md)。传输层记录完整业务行镜像，须采用与业务数据同级的访问控制与存储保护。
