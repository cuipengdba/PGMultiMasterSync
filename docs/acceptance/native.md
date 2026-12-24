# T12 已有业务回放时拒绝第二条写入路径

[部署](../../deploy/pgactive/README.md) · [测试脚本](../../tests/native.sh) · [验收总览](../ACCEPTANCE.md)

2026-12-22 在禁用外网的 Linux 容器中运行两个独立 PostgreSQL 18.7 实例。每个实例仅使用本地 Unix 套接字。业务库使用原生 pgactive 2.1.10 的双向回放，实验没有在这些业务库上启用 PGMultiMasterSync。

## 同一张表正在被复制

1. 在 A 创建带主键的普通表 `public.items`，扩展安装前 `doctor` 通过。
2. 建立两个 pgactive 成员。A 插入 1 号行，B 插入 2 号行。等待两端都看到两行，且每端的 pgactive 出站槽处于活动状态。
3. 在两个实例分别执行 `doctor` 和 `init`。四次均返回 1。版本、可写性、主键、表类型、列类型和命名空间检查均通过，`no_direct_pgactive` 为 `false`。两端都没有创建 `pgmms` 模式或业务触发器。
4. A 更新第 1 行，B 更新第 2 行。两端都收到对方的更新，最后数量分别为 11 和 21，原复制槽仍活动。

## 注册后安装扩展

在 A 的另一个测试库中先运行 `init`，然后才安装 pgactive。原开发程序对 `status` 返回 0，监控会误报健康。修复后，`status` 在同一个只读快照中检查扩展是否存在。安装前返回 0，安装后返回 1，`no_direct_pgactive` 和 `ok` 都为 `false`。来源事件数保持为零。另一数据库未安装扩展时仍能通过预检。

这项检查以业务库为单位，发现 pgactive 扩展就会阻止接入，即使它尚未入组。控制器自己的独立传输库仍需安装 pgactive。该轮实验只验证了 pgactive。内置逻辑订阅的独立实验见下文，其他复制插件和外部写入进程不在覆盖范围内。发现重叠路径时保留现有复制，先按切换计划停写、核对各端再迁移。

## 解除原生回放后切换

2026-12-23 UTC 使用 [2f34372](https://github.com/cuipengdba/PGMultiMasterSync/commit/2f3437279ac1df2dc23d0f25dd869a33122514aa) 的 Linux amd64 开发包和扩展后的测试脚本，在禁用外网的同一容器内完成下列演练。两个业务实例均为 PostgreSQL 18.7，原生扩展为 pgactive 2.1.10。

1. 停止测试写入，确认两端内容一致。依次让 B 和最后一个成员 A 脱离原生组，等各自看到本地状态 `k` 后执行 `pgactive_remove()`。没有强制移除。扩展报告了最后一个节点脱离和 PID 0 的警告。测试另外核对了原生槽、复制源和成员记录均已清空。
2. 此时扩展仍在，两个库的 `doctor` 和 `init` 仍返回 1，未创建 `pgmms` 模式。移除各自的扩展后，两端预检通过，数量仍为 11 和 21。
3. 在 A 登记原表。B 保留原库，另开空库加入并从 A 取得快照。核对两行内容后，在 A 和新 B 库分别修改一行，双向各投递一笔事务，两端数量都变为 12 和 22。
4. 在 A 和新 B 库各新增一行。仅在新 B 库重新安装扩展，不加入原生组。A 的 `status` 仍通过，新 B 库报告 `no_direct_pgactive=false`。互换 `sync` 参数顺序重试，两次均拒绝同步，各自的新增行只在本地可见。
5. 移除新 B 库的扩展，无需重新登记就能补传各自的一笔写入。空轮两个方向均为 0 笔。两端各有 4 行，4 个行版本、4 个包和 4 条回执的摘要分别一致。B 原库保留切换前的两行。

测试只在一次性实例中拆除原生组。接入现有业务需要停写、备份、核对各端数据和单独的回退安排。此场景使用一个已核对的来源和空目标库，未验证两个非空库的原地合并。跨虚拟机切换仍需复验。

## PostgreSQL 内置逻辑订阅

2026-12-24（北京时间）在禁用外网的 Linux 容器中运行两个 PostgreSQL 18.7 实例，用 Unix 套接字连接。此项使用 PostgreSQL 内置的 `pgoutput`，不需要 pgactive。业务库的登记角色没有读取订阅连接串的权限。

1. 发布端向订阅端的 `items` 和 `metrics` 两张表写入数据，确认都已回放。修改前的开发版对订阅端 `items` 的预检返回 0。当前开发版的 `doctor --table public.items` 和 `init` 均拒绝接入，未创建内部模式或触发器。原生订阅继续收到下一笔更新，单纯发布该表的来源端通过预检。
2. 仅移除 `items` 的订阅映射后，A 可以登记并为 B 提供快照。两端各写一笔。在两端已交换状态、A 即将导出事务时刷新订阅，重新加入 `items`。导出拒绝封包。两端各保留一笔待传事务，包和回执均为零。
3. `status`、只读巡检、邀请、入组检查和两个方向的同步都识别出重叠。暂停订阅后，表映射仍在，检查继续拒绝同步。测试没有在重叠期间通过原订阅修改 `items`。
4. 删除重叠映射并刷新后，两端各补传一次，下一轮双向均为空闲。每端 3 行、2 个原包和 2 份回执。独立的 `metrics` 订阅仍能收到后续写入。另用 v0.9.0 创建原组再换用新版程序，未重装数据库对象也通过拦截和补传检查。

[订阅测试](../../tests/subscription.sh)已加入 `make integration`。这项检查只识别本库当前记录的[订阅表映射](https://www.postgresql.org/docs/18/catalog-pg-subscription-rel.html)。不阻止管理员并发改变复制配置，也不能恢复外部路径已经覆盖的数据。

## 提交前刷新订阅

2026-12-25（北京时间）用两个隔离的 PostgreSQL 18.7 实例复测。将接收库默认隔离级别设为 `REPEATABLE READ`。测试脚本等到当前事务查到预期的包数后，才让另一个会话刷新订阅，将 `items` 重新加入映射。测试期间原生订阅只传输 `metrics`。在 [9d2bc36](https://github.com/cuipengdba/PGMultiMasterSync/commit/9d2bc36bcd29b12d1b3f2fd3cf3c90a67d4af5e4) 上，导出和接收两次都返回 0。巡检已有节点告警，但两个方向都显示 `current` 和零积压。

| 刷新时机 | 开发版回滚结果 | 解除映射并重试 |
| --- | --- | --- |
| A 已封第 3 个包，尚未提交 | A、B 仍各有 2 个包。A 的本地写入保留 | A 到 B 投递 1 笔 |
| B 已提交导出，A 已应用第 4 个包，尚未提交 | B 保留 4 个包。A 仍有 3 个包和 3 份回执，未留下第 5 行 | B 到 A 投递 1 笔 |

重试后两端各有 5 行、4 个包和 4 份匹配的回执，双向下一轮均为空闲。独立订阅仍可传输。映射有效或暂停时，巡检在两个方向都报告 `native-replication`，JSON 和 Prometheus 均省略对应积压数。

The test refreshes a built-in subscription in a second session after sealing or applying a packet. The affected transaction rolls back even when the database defaults to repeatable read. After removing the overlap, each retry delivers one transaction. Both peers finish with five rows and four matching receipts. The check cannot exclude a configuration change after the final catalog snapshot. Pause writes and transfers before changing replication settings.

## 业务库新增 pgactive 后的巡检

2026-12-25（北京时间）在 [9483ad1](https://github.com/cuipengdba/PGMultiMasterSync/commit/9483ad1513b7b7ee4ce4d9d7641397869233bddf) 上，给已登记的业务库安装 pgactive 2.1.10，未让它入组。导出和接收都按预期回滚。`status` 已能识别扩展，巡检却显示 `query-failed` 和两个 `unknown`。原因是巡检还会读取传输用的表结构摘要，生成摘要的函数拒绝在此类业务库中执行。

开发版巡检在同一只读快照中跳过该库的传输摘要，保留节点统计和告警。`make native-test` 的套接字用例验证两端仍可读，两个方向都显示 `native-replication`，没有积压估计。移除实验扩展并同步后，巡检恢复正常。另在默认隔离级别为 `SERIALIZABLE` 的实验库中，分别在封包和应用后安装扩展，确认回滚、告警、重试和两端最终 5 行及 4 份回执。

首轮套接字测试中，B 未在 150 次轮询内确认脱离，脚本在移除扩展前停止。原因未确定。补充超时诊断后，在空实例上单独重跑通过。测试仍要求每端确认脱离，保留原轮询次数，不强制移除。

The first socket run stopped when B did not confirm detachment within 150 polls. A fresh isolated run passed with the same limit and additional timeout diagnostics. The cause of the initial timeout remains undetermined.

The monitor used to lose the pgactive alert when a transfer-only function rejected the business database. The socket case in `make native-test` verifies that stats remain readable, both directions report `native-replication` without backlog estimates, and monitoring recovers after cutover.

## 三机 TCP 演练入口

[English](#t12-over-tcp) · [实验实例](../../tests/native-lab.sh) · [本地回归](../../tests/native-rehearsal.sh)

2026-12-24 用 PostgreSQL 18.7 和 pgactive 2.1.10 在隔离容器中演练了三机命令。两套新实例绑定不同的回环地址，第三个地址作为控制端。登记前后各检查一次双向回放，同时从两端复制槽的活动进程核对流复制状态和对端地址。解除原生组后完成切换，再次装入扩展时两个投递方向都被拦截。移除扩展后两端各有 4 个行版本、4 个事务包和 4 份回执，下一轮双向都是零事务。**三台虚拟机的实测仍待完成。**

`make native-test` 依次覆盖 TCP 和 Unix 套接字。TCP 负例包括地址重复、A/B 互换、控制端来源不符、系统标识不符、口令错误、权限过宽、接替库非空和重复运行。控制器在写入探针前检查全部四个数据库。测试另查服务文件和本轮日志中有无测试口令。

随后用三个独立 Linux 账号及各自的运行目录重复 TCP 测试。精简环境带有 `llvmjit.so`，缺少它需要的 LLVM 动态库，首次在登记探针表时中止。现仅在 `--serve` 创建的两个临时实例中关闭 JIT，控制端在预检时核对该设置。相同运行环境重测通过。Unix 套接字用例保留默认配置。

### 在隔离内网复验

只在三台专用 Linux 实验机上执行。A 和 B 会各自新建一个实例并启用实验超级用户。C 通过 TCP 操作两个实例。采用 SCRAM 认证，未启用 TLS。只允许三台实验机互访，禁止接入生产网。

1. 使用同一提交的源码测试脚本。将 PostgreSQL 18.7 工具放在 `PATH` 前部，在 A 和 B 安装匹配的 pgactive 2.1.10 和 `pgactive_dump`。三端使用非 root 账号，在仓库外分别进入当前用户拥有、模式为 `0700` 的新空目录。向目录外写入运行日志。
2. 三端导出相同的 `CASE_DATABASE`，例如 `pgmms_native_trial1`，以及各自对应的三个互异私网 IPv4 地址 `CASE_A`、`CASE_B`、`CASE_C`。A、B 使用端口 17512。单独生成一次随机口令文件，内容为 64 个小写十六进制字符和一个换行。通过安全通道分发到各机工作目录之外，权限设为 `0600`。各机将 `CASE_KEY` 设为该文件的绝对路径，`SCRIPT` 设为 `tests/native.sh` 的绝对路径，并导出变量。
3. 在 A 执行 `bash "$SCRIPT" --serve a`，在 B 执行 `bash "$SCRIPT" --serve b`。保持进程运行。两端分别出现 `ready` 文件后，从各自目录的 `identity` 读取系统标识。
4. 在 C 导出 A、B 的标识 `CASE_ID_A`、`CASE_ID_B` 以及候选程序的绝对路径 `PGMMS`，执行 `bash "$SCRIPT" --lab`。保留三端退出码、构建摘要和已脱敏的结果。
5. 无论成功或失败，都在 A、B 各自的实验工作目录另开终端执行 `touch stop`，等待两个进程正常退出。检查各自的 `db/postmaster.pid` 已消失。不要上传实验目录、原始连接文件、口令或数据库文件。下一轮使用新目录和新口令。

### T12 over TCP

The rehearsal used separate loopback addresses inside one offline container. It tested SCRAM, two-way native replay, refusal to register, cutover to an empty successor and catch-up after the competing extension was removed. It also rejected a wrong endpoint, controller, system ID, key and occupied successor. Cross-VM verification is pending.

A second rehearsal used three separate Linux accounts and a relocatable PostgreSQL installation per account. The initial probe failed because the JIT module needed a missing LLVM library. Only the two temporary TCP servers now run with JIT disabled. The same rehearsal passed after this change.

1. Use three dedicated Linux guests on an isolated private network. The test creates disposable superuser accounts and uses SCRAM without TLS. Put the PostgreSQL 18.7 tools first on `PATH`. Install pgactive 2.1.10 and `pgactive_dump` on A and B. Run as a non-root user from a fresh, owned `0700` directory on each guest. Keep logs outside those directories.
2. On all three hosts export `SCRIPT` pointing to the same revision of `tests/native.sh`, `CASE_DATABASE=pgmms_native_trial1` and three distinct private IPv4 addresses in `CASE_A`, `CASE_B` and `CASE_C`. A and B listen on port 17512. Distribute one fresh secret file with 64 random lowercase hex digits followed by a newline through a secure channel. Export its absolute path outside each work directory as `CASE_KEY`. Use mode `0600`.
3. Run `bash "$SCRIPT" --serve a` on A and `bash "$SCRIPT" --serve b` on B. When both have written `ready`, copy each system identifier from `identity`. On C export them as `CASE_ID_A` and `CASE_ID_B`, set and export the absolute candidate binary path as `PGMMS` and run `bash "$SCRIPT" --lab`.
4. Even after a failure, run `touch stop` in each server work directory from another shell. Wait for both processes and check that both `db/postmaster.pid` files are gone. Keep exit codes, build hashes and sanitized results only. Use new directories and credentials for each run.

## 复现

按[传输实例说明](../../deploy/pgactive/README.md)准备匹配的扩展包后执行以下命令。

```bash
make native-test PGACTIVE_BUNDLE=/path/to/pgactive-test.tgz
```

- 原程序 SHA-256 为 `d1c20d524f97e59bb1f6365bdf27dc9a4f62bbe452a22f724b36c83d65456e49`。增加注册后安装扩展的检查后，旧程序在该断言处失败。
- 修复后程序 SHA-256 为 `d9867b52a63dc7d42f7c880bbfbfce679cc7c2317976f99d90e2086b9e2e45ec`，测试脚本 SHA-256 为 `96e7f7d141954ce46b342b96725bce31b2fc6aaa7437b8c57b50a6d4379b5125`。测试最终退出码为 0。
