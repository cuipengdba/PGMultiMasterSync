# 发布验收

每次候选构建都要记录提交、运行平台、命令退出码、包摘要和未验证场景。以 [CI](https://github.com/cuipengdba/PGMultiMasterSync/actions/workflows/ci.yml) 对应的提交、发布说明与实际下载校验结果为准。

| 版本 | 自动测试 | 仍需单独验证 |
|---|---|---|
| v0.1.0 | `make test integration` 覆盖重复注册、权限、事务回滚、复合主键、外置字段与禁用触发器 | 解压发布包后运行 `examples/local.sh`，确认 2 条记录与最终库存 90 |
| [v0.2.0](acceptance/v0.2.0.md) | `tests/mesh.sh` 验证空库入组、重复投递、目标已提交且回执丢失、乱序提交和跨表冲突回滚 | 同一容器中的三个独立实例只验证直传，不能代替三台 VM、独立 pgactive 实例或持续 72 小时验证 |

## 独立来宾与故障实验

- [三台 Ubuntu 来宾停库记录](acceptance/three-guests.md)记录直传环境下的新增、更新、删除和自动追赶。
- [v0.2.0 长测中断与补传](acceptance/three-guests.md#长测中断与补传)记录第六轮超时和恢复结果。这次未通过 72 小时验收。
- [开发版第五轮中断](acceptance/three-guests.md#开发版第五轮中断)保留退出时间、各连接耗时、I/O 等待与重试结果。
- [独立传输实例实验](../deploy/pgactive/README.md#本轮结果与边界)记录六向 pgactive 复制、T01 容器内停库追赶与 T02 复制槽失效后的补传。[托管恢复记录](acceptance/managed.md)列出自动重建、切回及中断恢复的证据与限制。
- [持续运行脚本](../tests/soak.sh)默认运行 72 小时，退出前逐轮核对每个来源的行与事务包。短测和旧版基线均不计作正式版验收。
- [托管长测第 16 轮中断与断线对照](acceptance/relay-timeout.md)记录三端数据补齐、发送超时、套接字失效和修订版扩展的回归结果。

## 正式版门槛

[设计稿 T01 至 T12](design.md#10-开发与验收) 分项记录真实故障。额外要求独立 Linux 主机、连续运行至少 72 小时、升级回退与备份恢复、负载与追赶数据、签名和下载复验。尚未完成上述验收。
