# 发布验收

[v1.0 发布清单](RELEASE.md) · [签名与校验](VERIFY.md) · [T08 丢失回执与重放](acceptance/replay.md)

每次候选构建都要记录提交、运行平台、命令退出码、包摘要和未验证场景。以 [CI](https://github.com/cuipengdba/PGMultiMasterSync/actions/workflows/ci.yml) 对应的提交、发布说明与实际下载校验结果为准。

| 版本 | 自动测试 | 仍需单独验证 |
|---|---|---|
| v0.1.0 | `make test integration` 覆盖重复注册、权限、事务回滚、复合主键、外置字段与禁用触发器 | 解压发布包后运行 `examples/local.sh`，确认 2 条记录与最终库存 90 |
| [v0.2.0](acceptance/v0.2.0.md) | `tests/mesh.sh` 验证空库入组、重复投递、目标已提交且回执丢失、乱序提交和跨表冲突回滚 | 同一容器中的三个独立实例只验证直传，不能代替三台 VM、独立 pgactive 实例或持续 72 小时验证 |
| [v0.3.0](acceptance/v0.3.0.md) | [三台虚拟机 T01 停库追赶](acceptance/managed-t01.md)，容器内验证短暂及持续阻塞、WAL 清理、重建和切回。发布包已下载复验 | 单控制机预览。前一开发构建第 3 轮发生直传降级，未通过 72 小时。T02 和 T04 仍需完整验收 |
| [v0.4.0](acceptance/v0.4.0.md) | [三台虚拟机](acceptance/conflicts.md)验证 T09、整行裁决、改回原值、主键复用及迟到更新。离线容器验证旧版登记升级，发布包已下载复验 | 多方和跨行冲突保留待查。连续 72 小时、完整升级回退及签名尚未通过 |
| [v0.5.0](acceptance/v0.5.0.md) | [三台虚拟机](acceptance/archive.md)验证归档补缺、T02 真实 WAL 清理与六向切回、T04 重建中断恢复。已从 v0.4.0 升级并复验下载包 | T03 无归档时的共同基线、T04 传输损坏、T11 掉电和磁盘压力、连续 72 小时及正式发布检查仍需完成 |
| [v0.6.0](acceptance/v0.6.0.md) | [成员演练](acceptance/membership.md)覆盖 T05 退役中断、旧节点回归、未知原因移除与重复身份。三台虚拟机验证维护重入和六向切回，已验证升级和发布下载 | 非受管列变更可能导致本地状态误报。仍需跨机仲裁、凭据撤销、传输目录损坏及整套正式验收 |
| [v0.7.0](acceptance/v0.7.0.md) | 三台虚拟机演练离线结构迁移、事务隔离和原值恢复。主分支和标签 CI、托管回归及匿名下载复验通过 | 不兼容变更仅支持预演。仍需验证 T03 共同基线、跨机托管迁移和连续 72 小时运行 |
| [v0.8.0](acceptance/v0.8.0.md) | [共同基线](acceptance/baseline.md)、同伴与来源事件补包、[三台虚拟机基线恢复](acceptance/repair.md)、中断续跑、并发冲突、托管恢复和匿名下载复验 | 仅覆盖原回执及必要行版本完整的普通事务。断电、磁盘压力、混合故障、升级回退和 72 小时验收仍需完成 |
| [v0.9.0](acceptance/v0.9.0.md) | [巡检与告警](MONITOR.md) · [容量估算](CAPACITY.md) · [T10 组合故障](acceptance/compound.md)与[常驻自动恢复](acceptance/daemon.md) · [T11 归档压力与崩溃恢复](acceptance/pressure.md) · [T12 拒绝原生双写](acceptance/native.md) · [跨机断网与自动补传](acceptance/network.md) · [16 进程重连](acceptance/reconnect.md) · [T11 整机断电与凭据轮换](acceptance/power.md) · [托管升级与回退](acceptance/upgrade.md) · [业务库物理还原与分叉拦截](acceptance/backup.md) · [托管断网与恢复期间写入](acceptance/managed-network.md) | 断电演练覆盖直连模式和单个接收端。托管回退首次验证失败，保存分轮证据后重测通过。备份还原覆盖单个直连业务实例。已验证单控制机跨机断网。仍需连续 72 小时运行 |

## 独立来宾与故障实验

- [v0.8 开发版共同基线与只读对账](acceptance/baseline.md)验证 306 个键、两处历史缺口、明确删除与无证据缺行的区别。该轮为只读对照，后续见[自动恢复](acceptance/repair.md)。

- [v0.8 开发版原事务重建](acceptance/outbox-recovery.md)验证无原包时按完整来源记录恢复、拒绝缺失或错误证据、跨结构版本重试。

- [v0.8 开发版同伴补包](acceptance/peer-recovery.md)验证另一端仍有原包时的自动补存、冲突保留和损坏拒绝。无原包时见[共同基线恢复](acceptance/repair.md)。

- [v0.7 开发版列结构对照](acceptance/layout.md)验证五类非受管列变更的状态和注册检查。
- [T06 开发版三端验证](acceptance/migrations.md)覆盖离线加列、改名、同名复用、整数与字符串扩宽、跨版本冲突裁决、失败回滚和自动追赶。
- [T07 未登记列变更](acceptance/isolation.md)验证跨表事务整体暂存、无关写入双向同步、审计导出和无新包时自动恢复。
- [T07 影子值和规则修订](acceptance/shadow.md)在三个独立数据库实例核对长度超限、非空缺值和停用列旧写入。支持预演、修订和撤回，不做破坏性切换。

- [v0.5 开发版三台虚拟机归档实测](acceptance/archive.md)验证原始事务包和本地回执的恢复、冲突状态保留、异常文件拒绝以及继续同步。[缺段对照](acceptance/history-gap.md)验证入组和裁决保护。T03 受支持场景已验证[按原回执自动修复](acceptance/repair.md)。
- [v0.4 开发版冲突验收](acceptance/conflicts.md)记录 T09、两条单行分支的人工裁决、删除版本、三方竞争及过期决定的拒绝用例。
- [v0.4 开发版第 15 轮中断](acceptance/relay-timeout.md#第-15-轮中断与原组补传)记录 14 轮正常后发布超时、六向补传和三端复核。未通过 72 小时验收。
- [v0.3.0 发布包连续运行中断](acceptance/v0.3.0.md#发布包连续运行中断)记录发布超时、业务缺口及原批次重试。
- [三台 Ubuntu 来宾停库记录](acceptance/three-guests.md)记录直传环境下的新增、更新、删除和自动追赶。
- [v0.2.0 长测中断与补传](acceptance/three-guests.md#长测中断与补传)记录第六轮超时和恢复结果。这次未通过 72 小时验收。
- [开发版第五轮中断](acceptance/three-guests.md#开发版第五轮中断)保留退出时间、各连接耗时、I/O 等待与重试结果。
- [独立传输实例实验](../deploy/pgactive/README.md#本轮结果与边界)记录六向 pgactive 复制、T01 容器内停库追赶与 T02 复制槽失效后的补传。[托管恢复记录](acceptance/managed.md)列出自动重建、切回及中断恢复的证据与限制。
- [只读巡检](MONITOR.md)的[发布包回归](../tests/monitor.sh)核对多事件事务、单方向积压、离线成员、冲突、缺包和指标文件更新。另见[容量与验证范围](CAPACITY.md)。
- [开发版入组预检](../tests/roles.sh)在隔离容器内使用 PostgreSQL 18.7 两个数据库。修复前，目标缺少建模式权限时源端已兑换 1 张邀请、成员增至 2 个，目标没有安装元数据。修复后，目标缺少数据库 `CREATE`、`TEMP`、模式 `USAGE` 或 `CREATE`、默认只读、非空，以及源端缺少 `TEMP` 共七种情况均保留 1 张未兑换邀请和 1 个成员。恢复权限后原邀请入组一次。该测试未覆盖兑换后的跨机中断。
- [登记权限与凭据轮换](../tests/roles.sh)在 PostgreSQL 18.7 的两个直连数据库中逐项撤去登记权限。两个非超级用户完成双向同步，业务角色无法访问内部表或禁用触发器。禁用一端登录并轮换凭据后，旧口令被拒绝，新凭据补齐更新和删除，两端各有 4 份一致的回执。此项使用回环网络，未覆盖跨机证书撤销。
- [本地通知测试](../tests/alerting.sh)使用 [70c2220](https://github.com/cuipengdba/PGMultiMasterSync/commit/70c22203368d1af219f5976bd84acda979c09369) 开发包，在无外网容器中验证归档目录消失和采集文件缺失。两轮均收到告警及对应恢复通知。操作步骤见[监控文档](MONITOR.md)。
- [物理备份还原后的巡检](acceptance/backup.md)核对来源回退、同批分叉和分叉后继续写入。只读复查失败时保留其他方向的结果，省略未证实的积压数字。
- [T11 事件表和 WAL 卷写满](acceptance/pressure.md)在两套隔离实例中验证来源事务回滚、接收端崩溃、补传中再次中断和原包重放。恢复后两端摘要相同，离线页校验通过。跨机演练仍待完成。
- [T12 双写保护与切换](acceptance/native.md)在容器中验证解除原生回放后的登记和空库入组、重装扩展后的双向拦截及补传。仍需跨虚拟机复验。
- [T05 克隆库隔离](acceptance/membership.md)在容器中复验克隆库投递被拒绝、原节点用同一主键恢复六向同步和再次拦截。已走通实验入口，仍需三台虚拟机复验。
- [T04 候选传输实例坏页](acceptance/managed-damage.md)在控制器中断后验证未启动实例的隔离与同代重建。现场证据不完整时拒绝替换。三台虚拟机仍需复验。
- [传输实例关停回归](acceptance/managed-stop.md)覆盖首个请求阻塞、两个代次、重试和错误身份。正在运行的持续验收仍使用原始启动提交。
- [第 37 轮控制器超时](acceptance/soak-recovery.md)后，原组补齐 B 和 C 各缺的 1 份事务，三端一致。新组从零计时。
- [托管故障与持续运行](SOAK.md)先核对断网期间写入、恢复与原代次重启，再单独计时。完整通过前不计作 72 小时验收。
- [持续运行脚本](../tests/soak.sh)默认运行 72 小时，退出前逐轮核对每个来源的行与事务包。短测和旧版基线均不计作正式版验收。
- [托管长测第 16 轮中断与断线对照](acceptance/relay-timeout.md)记录三端数据补齐、发送超时、套接字失效和修订版扩展的回归结果。

## 正式版门槛

[设计稿 T01 至 T12](design.md#10-开发与验收) 分项记录真实故障。额外要求独立 Linux 主机、连续运行至少 72 小时、升级回退与备份恢复、负载与追赶数据、签名和下载复验。尚未完成上述验收。
