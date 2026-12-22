# 贡献指南

[English](CONTRIBUTING.en.md)

使用 Go 1.25+、Make 和 Linux Docker。在仓库根目录执行 `make test integration`。集成测试会创建隔离的临时实例。`make package` 需要 Linux amd64、Git、Bash、GNU tar 和干净的工作区。

修改巡检或告警时，在源码根目录运行 `promtool test rules tests/alerts.yml`。用例检查缺失、延迟、故障和恢复时的触发时间与标签。已用 Prometheus 3.13.5 验证。

`cmd/pgmms` 提供命令入口，`cmd/pgmms-monitor` 负责只读巡检，`internal/db` 管理嵌入式 SQL，`tests` 负责数据库回归，`scripts` 负责构建，`configs` 和 `examples` 面向使用者。行为变更请同时提交失败路径测试、中英文变更说明和升级影响。不得上传凭据、数据库目录或真实行镜像。
