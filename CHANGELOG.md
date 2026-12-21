# 更新日志

[English](CHANGELOG.en.md) · [发布包](https://github.com/cuipengdba/PGMultiMasterSync/releases)

## v0.1.0 · 本地捕获预览

- 新增 `doctor`、`init` 与 `status`。按表注册，支持复合主键，检查触发器健康状态。
- 业务记录与日志同事务提交，保留跨表事务、空值和大字段。阻止主键变更和 TRUNCATE。
- 提供 Linux amd64 包、独立 PG18 测试、连接示例和安装指南。
- 仅用于测试本地捕获。尚无远端同步、自动清理和生产升级承诺。
