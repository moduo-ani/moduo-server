# 部署文件

香港服务器（Debian 13）上实际用的配置。程序在 Windows 上交叉编译：

```
dart compile exe bin/server.dart  --target-os linux --target-arch x64 -o moduo-server
dart compile exe bin/catalog.dart --target-os linux --target-arch x64 -o moduo-catalog
```

| 文件 | 放到 |
|---|---|
| `systemd/moduo-api.service` | `/etc/systemd/system/`；只听 127.0.0.1:8080 |
| `systemd/moduo-daemon.service` | `/etc/systemd/system/`；每天 05:30、每周三 12:00（北京时间） |
| `systemd/moduo-backup.service`、`.timer` | `/etc/systemd/system/`；每天 12:15 拍 `auxiliary.db`，留 14 份 |
| `systemd/journald-moduo.conf` | `/etc/systemd/journald.conf.d/moduo.conf` |
| `Caddyfile` | `/etc/caddy/Caddyfile`（上线时才启用） |
| `www/index.html` | `/var/www/moduo/` |

- 程序和 `data/`、`test/fixtures/golden.json` 解到 `/opt/moduo/releases/<提交号>/`，`/opt/moduo/current` 指过去。
- `/etc/moduo/moduo.env`（root:moduo 640）写 `BGM_DEVELOPER`、`MODUO_HOMEPAGE`，不进仓库。
- 运维命令用服务的身份跑，免得留下属主不对的文件：`cd /opt/moduo/current && sudo -u moduo ./moduo-catalog sites batches --home /var/lib/moduo`。带 `--yes` 的先 `systemctl stop moduo-daemon`，完了再启动。
- 数据目录 `/var/lib/moduo`，属 `moduo` 用户。接口服务也要对它可写：SQLite 的 WAL 要写 `-shm`。
- `--updates` 指的目录由另外的程序写，接口只读。目录不在时这几个接口回 503，别的接口不受影响。
