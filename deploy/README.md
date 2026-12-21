# Linux 部署

先按[同步实验](../docs/SYNC.md)用 `run --once` 验证每一对节点。首节点必须是创建邀请的节点。只启动一个轮询进程即可。

[systemd 样例](systemd/pgmms.service)使用专用 Linux 账号 pgmms。将已验包的二进制安装到 `/usr/local/bin/pgmms`，为服务账号配置 `/etc/pgmms/pg_service.conf` 和权限为 0600 的 `/etc/pgmms/pgpass`。连接示例见 [configs](../configs/pg_service.conf.example)。两节点时在 `/etc/pgmms/pgmms.env` 写入 `PGMMS_PEERS=@a,@b`。

```bash
sudo install -m 0644 deploy/systemd/pgmms.service /etc/systemd/system/
sudo systemctl daemon-reload
sudo systemctl enable --now pgmms
sudo journalctl -u pgmms -n 20
```

停止服务会暂停传输，业务写入仍记录本地日志。监控日志占用并妥善保护服务账号对各库的访问权限。
