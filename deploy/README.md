# deploy/ — 本机安装部署脚本

这一层负责把三个上游项目**直接安装到当前 Linux 主机**，并在安装时配好 2 小时自动更新与内存保护。仓库根目录的脚本只负责更新已有部署，`shortdramacat/` 则是「本机 → 远端 SSH」的编排器。

## 文件

| 文件 | 作用 |
| --- | --- |
| `install.sh` | 统一入口：`sunnysky-web` / `kid-web` / `shortdramabox` / `all` / `--list` |
| `install-sunnysky-web.sh` | sunnysky123/hongguo-web：按架构/glibc 选平台包，版本化目录 + `current` 软链 |
| `install-kid-web.sh` | kid941005/hongguo-web：源码部署，必要时自动下载 Node 22，复用根目录更新器 |
| `install-shortdramabox.sh` | kiroswu/hongguo-shortdramabox：Gitee ELF 附件，armv7l 自动 qemu，含内存守护 |
| `sunnysky-web-update.sh` | 设备端更新器（安装到 `/usr/local/sbin/`），配置在 `/etc/hongguo-sunnysky-update.conf` |
| `shortdramacat-update.sh` | 设备端更新器（安装到 `/usr/local/sbin/`），配置在 `/etc/shortdramacat-update.conf` |
| `lib/common.sh` | 安装期共用：架构/OS/glibc/内存探测、下载、systemd 单元与 2h timer 生成 |

## 用法

```bash
sudo bash install.sh sunnysky-web --dry-run
sudo bash install.sh sunnysky-web --port 8000 [--bind 0.0.0.0] [--allow-qemu] [--node24]
sudo bash install.sh kid-web      --port 8787 [--track main|release] [--force]
sudo bash install.sh shortdramabox --port 9587 [--no-guard] [--force]
sudo bash install.sh all
```

所有安装脚本必须 root 运行；`--dry-run` 不需要联网下载，只打印探测结果。安装器不会覆盖已存在的 `ADMIN_TOKEN` 和 `/etc/*update.conf`，只会补齐缺失项。

## 调度与内存

统一使用滚动 timer：

```ini
OnBootSec=10min
OnUnitActiveSec=2h
AccuracySec=1min
RandomizedDelaySec=5min
```

内存档位从 `MemTotal` 推导（tiny/small/medium/normal）， systemd drop-in 写入 `MemoryHigh` / `MemoryMax` / `OOMPolicy=stop`，并给 Node 服务设 `--max-old-space-size`。完整表格见仓库根目录 [README.md](../README.md#三内存规范防止-oom-打死整机)。

## 校验

```bash
bash -n install.sh install-*.sh *-update.sh lib/common.sh
bash install.sh sunnysky-web --dry-run
bash install.sh kid-web --dry-run --port 9000
bash install.sh shortdramabox --dry-run
```
