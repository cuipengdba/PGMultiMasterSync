# 安装与运维

v0.9.0 预览包增加 [只读巡检与告警](MONITOR.md)。部署前请核对[兼容范围和容量估算](CAPACITY.md)。

已有 v0.8.0 托管组请先阅读[升级和回退](UPGRADE.md)，程序和控制脚本一同切换。以下逐库升级步骤仅适用于更早版本。

[升级到 v0.8.0](RECOVERY.md)需要更新所有业务库并核对原回执。旧组先停写、同步和备份，再在每个库上以原角色、原节点名及已登记表执行 `init`。v0.5.0 托管组还需先完成[一次性绑定](MEMBERSHIP.md#从-v050-升级)。禁止新旧版本同时收发。

从[仓库发布页](https://github.com/cuipengdba/PGMultiMasterSync/releases)下载同一版本的 Linux amd64 包和 SHA256SUMS，放在单独目录。以测试角色解压。

```bash
sha256sum -c SHA256SUMS
tar xzf PGMultiMasterSync-*-linux-amd64.tar.gz
export PATH="$PWD:$PATH"
pgmms version
psql --version
```

发布包中的 BUILDINFO 记录提交、编译器和目标平台。SHA256SUMS 用来检查传输完整性。预览包尚未签名。源码编译见[贡献指南](../CONTRIBUTING.md)。

使用本地 Unix socket 或 libpq 环境变量。参考 [连接配置](../configs/pg.env.example)。使用权限为 0600 的 PGPASSFILE，应用角色只授予受管表所需的 DML 权限。

## 故障排查

- `doctor` 失败时检查版本、主键、对象类型、写权限与 pgactive 直接复制冲突。
- `init` 超时时先查 `status`，用原角色和相同参数重试。切勿直接删除元数据模式。
- 触发器被禁用后先停止相关写入，保留业务表和日志，核查异常期间的变更。重新启用只能保护后续写入。
- 监控日志占用，确保业务库和备份有足够磁盘空间。禁止手工清理仍需补传的记录。备份覆盖整个数据库，恢复到隔离实例核对业务行和事件。
- 从 v0.4.0 升级或回退前记录二进制版本与数据库结构。按[升级步骤](ARCHIVE.md#从-v040-升级)暂停写入、完成同步、备份并在所有节点重复登记。旧程序不能处理新版裁决包。禁止单独替换旧程序回退。[单库物理还原](BACKUP.md)已在直连组演练，请只使用隔离测试库。
