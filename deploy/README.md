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
- 账号库的备份留 30 天。`<账号目录>/deleted.txt` 是注销名单（账号编号和时间，留 31 天），和账号库分开备份，**只留最新的一份**，不要跟着旧备份走。
- 从备份恢复账号库（`<账号目录>` 是 `--accounts` 指的，`<备份>` 是备份的 `accounts.db`，不能老过 30 天），四步按顺序跑，**第 3 步没跑成不算恢复完，不要启动服务**：
  1. `systemctl stop moduo-api`，把 `<账号目录>` 里的 `accounts.db`、`accounts.db-wal`、`accounts.db-shm` 挪到别处。后两个不挪走，会和恢复的库混在一起。`deleted.txt` 留在原处；它也丢了的话，放回最新备份的那份。
  2. `install -m 600 -o moduo -g moduo <备份> <账号目录>/accounts.db`
  3. `cd /opt/moduo/current && sudo -u moduo ./moduo-server --accounts <账号目录> --after-restore`，看到「照注销名单删了 … 个账号；账号库标记已换」才算成。它做两件事：把备份以后注销的账号再删一遍；换掉标记，各台电脑才会把记录整个比一遍、补回丢的那段。说没有注销名单时，照第 1 步放回来再跑。
  4. `systemctl start moduo-api`
- `--updates` 指的目录由另外的程序写，接口只读。目录不在时这几个接口回 503，别的接口不受影响。
