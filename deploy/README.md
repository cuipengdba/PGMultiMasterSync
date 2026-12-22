# Linux 部署

先按[同步实验](../docs/SYNC.md)用 `run --once` 验证每一对节点。首节点必须是创建邀请的节点。只启动一个轮询进程即可。

[systemd 样例](systemd/pgmms.service)使用专用 Linux 账号 pgmms。将已验包的二进制安装到 `/usr/local/bin/pgmms`，为服务账号配置 `/etc/pgmms/pg_service.conf` 和权限为 0600 的 `/etc/pgmms/pgpass`。连接示例见 [configs](../configs/pg_service.conf.example)。两节点时在 `/etc/pgmms/pgmms.env` 写入 `PGMMS_PEERS=@a,@b`。

```bash
sudo install -m 0644 deploy/systemd/pgmms.service /etc/systemd/system/
sudo systemctl daemon-reload
sudo systemctl enable --now pgmms
sudo journalctl -u pgmms -n 20
```

### 启用可选归档

v0.9.0 预览版的直传服务样例保留 `ProtectSystem=strict`，为 `/var/lib/pgmms/archive` 指定可写例外。参见 [systemd 目录权限](https://man7.org/linux/man-pages/man5/systemd.exec.5.html)。新建组可以在确认归档磁盘已经挂载后，创建一个属于服务账号的私有目录。

```bash
sudo install -d -m 0700 -o pgmms -g pgmms /var/lib/pgmms/archive
sudo -u pgmms /usr/local/bin/pgmms archive --space --dir /var/lib/pgmms/archive
```

在 `/etc/pgmms/pgmms.env` 中单独加入一行 `PGMMS_ARCHIVE=/var/lib/pgmms/archive`，重启服务。使用其他目录时，需同步修改 unit 中的 `ReadWritePaths` 并重新加载。目录不存在时服务不会创建空归档。已有组先按[归档说明](../docs/ARCHIVE.md)补存历史，保留原文件。直传和[托管模式](pgactive/README.md)只能运行一个。

停止服务会暂停传输，业务写入仍记录本地日志。监控日志占用并妥善保护服务账号对各库的访问权限。
