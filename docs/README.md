# 文档索引

[首页](../README.md) · [English](en/README.md)

| 我想做什么 | 文档 |
|---|---|
| 检查积压、节点故障与归档空间 | [只读巡检与告警](MONITOR.md) · [容量与验证范围](CAPACITY.md) |
| 托管组连续运行验收 | [运行条件与证据核对](SOAK.md) |
| 核对断网期间写入和重连后的投递路径 | [托管三机实测](acceptance/managed-network.md) · [直连三机实测](acceptance/network.md) |
| 从物理备份恢复直连业务节点 | [还原步骤与分叉处理](BACKUP.md) · [三台虚拟机实测](acceptance/backup.md) |
| 升级已有的 v0.8.0 或 v0.9.0 托管组 | [升级和回退步骤](UPGRADE.md) · [已验证的版本和环境](acceptance/upgrade.md) |
| 检查常驻控制器与重复写入风险 | [自动续跑](acceptance/daemon.md) · [业务库原生回放预检](acceptance/native.md) |
| 传输故障、空间告警与恢复 | [三台虚拟机组合故障](acceptance/compound.md) · [归档盘与崩溃演练](acceptance/pressure.md) · [整机断电与凭据轮换](acceptance/power.md) |
| 双向同步、冲突与追赶 | [同步实验](SYNC.md) · [直传协议](protocol.md) |
| 节点离线时加列、改名或扩宽 | [v0.7 离线迁移与预演](MIGRATIONS.md) · [三端验证](acceptance/migrations.md) |
| 处理成员异常、重入、退役和 v0.6 升级 | [托管节点重入与退役](MEMBERSHIP.md) |
| 历史与归档都缺段，恢复并续跑 | [按共同基线恢复](RECOVERY.md) · [断点恢复实测](acceptance/repair.md) |
| 在健康时保存基线，按主键核对缺失与冲突 | [共同基线与只读对账](BASELINE.md) · [三台虚拟机实测](acceptance/baseline.md) |
| 归档已封包的事务、按回执恢复历史 | [本地归档](ARCHIVE.md) · [缺包实测](acceptance/archive.md) |
| 查看冲突、选择保留的版本或升级旧组 | [人工裁决](SYNC.md#人工裁决) · [三台虚拟机验证](acceptance/conflicts.md) |
| 核对独立 pgactive 通道和 WAL 失效实验 | [传输实验与复现](../deploy/pgactive/README.md) |
| 三个业务节点中有一台停机 | [三台虚拟机的追赶记录与复现](acceptance/managed-t01.md) |
| 用独立数据库验证写入与回滚 | [十分钟示例](QUICKSTART.md) |
| 理解命令、返回码与字段范围 | [使用说明](USAGE.md) |
| 下载、验包、配置权限与排障 | [安装和运维](DEPLOY.md) |
| 了解离线写入和并发修改的处理方案 | [设计稿](design.md) |
| 查看 v1.0 验收进度及签名流程 | [发布清单](RELEASE.md) · [签名与校验](VERIFY.md) |
| 查看每个版本的实际验证范围 | [验收](ACCEPTANCE.md) · [变更](../CHANGELOG.md) |
| 参与开发 | [路线图](../ROADMAP.md) · [贡献](../CONTRIBUTING.md) |
