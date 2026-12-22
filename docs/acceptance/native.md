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

这项检查以业务库为单位，发现 pgactive 扩展就会阻止接入，即使它尚未入组。控制器自己的独立传输库仍需安装 pgactive。该实验没有验证其他复制插件、内置逻辑订阅或外部写入进程。发现重叠路径时保留现有复制，先按切换计划停写、核对各端再迁移。

## 复现

按[传输实例说明](../../deploy/pgactive/README.md)准备匹配的扩展包后执行以下命令。

```bash
make native-test PGACTIVE_BUNDLE=/path/to/pgactive-test.tgz
```

- 原程序 SHA-256 为 `d1c20d524f97e59bb1f6365bdf27dc9a4f62bbe452a22f724b36c83d65456e49`。增加注册后安装扩展的检查后，旧程序在该断言处失败。
- 修复后程序 SHA-256 为 `d9867b52a63dc7d42f7c880bbfbfce679cc7c2317976f99d90e2086b9e2e45ec`，测试脚本 SHA-256 为 `96e7f7d141954ce46b342b96725bce31b2fc6aaa7437b8c57b50a6d4379b5125`。测试最终退出码为 0。
