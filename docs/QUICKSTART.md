# 验证一次提交和一次回滚

在[安装](DEPLOY.md)完成后，用具有建库权限的测试角色在 Linux 上运行 `bash examples/local.sh`。脚本只会向自己刚创建的 `pgmms_demo` 写入。每条命令失败时立即退出，保留数据库供检查。

预期 `events` 为 2。同一事务插入和修改一行，删除操作随后回滚。运行以下查询确认库存为 90，日志表里的两个事件共用一个事务号。

```bash
psql -X -d pgmms_demo -c 'TABLE public.items'
psql -X -d pgmms_demo -c 'SELECT txid, op FROM pgmms.outbox ORDER BY event_id'
```

若报初始化失败，先运行 `pgmms doctor --db pgmms_demo --table public.items`。若报触发器异常，暂停测试写入并[检查事件缺口](DEPLOY.md)。
