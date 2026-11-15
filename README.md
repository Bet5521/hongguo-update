# hongguo-update

两套面向「红果短剧」相关项目的**自动更新与运维脚本**，均为 systemd 驱动、带校验与失败回滚，不含任何上游程序代码或二进制。

| 模块 | 上游项目 | 部署形态 | 调度 | 目录 |
| --- | --- | --- | --- | --- |
| **hongguo-web** | [kid941005/hongguo-web](https://github.com/kid941005/hongguo-web) | 裸机 Node.js（`/opt/hongguo-web`） | 每 12 小时 | 仓库根目录 |
| **ShortDramaCat** | [kiroswu/hongguo-shortdramabox](https://gitee.com/kiroswu/hongguo-shortdramabox) | 闭源二进制 + systemd（`/opt/shortdramacat`），含 armv7l + qemu 适配 | 每天 04:00（北京时间） | [`shortdramacat/`](shortdramacat/README.md) |

两套模块**相互独立**，各自有安装脚本、单元与文档，可单独使用。

---

## 一、hongguo-web 自动更新（裸机 systemd）

[kid941005/hongguo-web](https://github.com/kid941005/hongguo-web) **裸机（systemd）部署**的自动更新工具：每 12 小时检查 GitHub 新版本，检测到更新后自动完成下载、校验、切换与验证，失败自动回滚。

> **为什么需要它**：上游官方 Docker 镜像只发布 `linux/amd64` + `linux/arm64`，在 armv7l / armhf 设备（玩客云、Armbian 小板等）上无法使用 `docker compose pull`，只能裸机跑 Node.js。这套脚本把「版本检测 → 安全升级」做成 systemd 定时器驱动的闭环。
>
> 已在 `192.168.6.190`（Armbian 25.11 / Debian 12 / armv7l / Node 22.23.5）上完成全链路演练。

### 特性

- **每 12 小时**自动检查一次（`00:00` / `12:00`，宕机错过自动补跑，带随机延迟）
- 按 GitHub `releases/latest` 的 tag 做**语义版本比较**；跳过预发布、不降级
- 可切换 `TRACK=main`：改为「main 分支有新 commit 就更新」
- 切换线上代码**之前**完成 4 重校验：源码包结构 → 全量 `node --check` → staging 安装生产依赖 → 上游项目自带 136 断言离线自测
- 切换**之后**做 `/health` + 首页双重健康检查，失败**自动从备份回滚**
- 数据目录 `data/` 永不覆盖；`flock` 防止并发；状态、日志、备份齐全
- 脚本安装在应用目录**之外**，不会被自己更新的源码覆盖

### 文件

| 文件 | 说明 |
| --- | --- |
| `hongguo-auto-update.sh` | 更新主脚本，支持 `--check-only` / `--force` / `--help` |
| `hongguo-web-update.service` | systemd oneshot 服务（由 timer 触发） |
| `hongguo-web-update.timer` | 12 小时调度 |
| `hongguo-web-update.conf` | 配置示例（安装到 `/etc/hongguo-web-update.conf`） |
| `install.sh` | 一键安装 / 卸载 |

运行时路径：

| 路径 | 内容 |
| --- | --- |
| `/usr/local/sbin/hongguo-auto-update.sh` | 主脚本 |
| `/var/lib/hongguo-web/state.json` | 当前版本、上次检查/更新结果、备份路径 |
| `/var/log/hongguo-web-update.log` | 文本日志（同时写 journald） |
| `/var/backups/hongguo-web/*.tar.gz` | 代码备份（含 `node_modules`，不含 `data/`），保留最近 5 份 |

### 前置条件

- 已按裸机方式部署 hongguo-web：`/opt/hongguo-web`（`server/` `web/` `sources/` `data/`），Node.js ≥ 22.5，systemd 服务名 `hongguo-web.service`，健康检查 `http://127.0.0.1:8787/health`
- root 权限、`systemd`、`flock`、`python3`、`dpkg`、`node`、`npm`、`curl`、`tar`
- 主机可访问 `api.github.com` 与 `codeload.github.com`

> 若部署路径 / 端口 / 服务名不同，改 `/etc/hongguo-web-update.conf` 里的变量即可，无需改脚本。

### 安装

```bash
git clone git@github.com:Bet5521/hongguo-update.git
cd hongguo-update
sudo bash install.sh
```

`install.sh` 会复制文件、设置权限、做 `bash -n` 语法检查、`daemon-reload` 并启用定时器。**已存在的 `/etc/hongguo-web-update.conf` 不会被覆盖**。

安装后确认：

```bash
systemctl list-timers hongguo-web-update.timer --no-pager
/usr/local/sbin/hongguo-auto-update.sh --check-only   # 首次运行会初始化状态文件
cat /var/lib/hongguo-web/state.json
```

卸载：`sudo bash install.sh --uninstall`（保留配置、状态与备份）。

### 工作原理

```
timer (每 12h) → oneshot service → hongguo-auto-update.sh
  1. 读取 state.json；首次运行从 server/package.json 初始化版本
  2. GET /repos/kid941005/hongguo-web/releases/latest
  3. dpkg --compare-versions 比较 tag 与已安装版本（TRACK=main 时比较 commit SHA）
  4. 下载 tag 源码包（codeload，失败回退 github.com archive）
  5. 结构校验 → node --check → npm install --omit=dev（staging）→ 离线自测
     ↑ 以上任一步失败：只记录状态并退出，线上服务完全不受影响
  6. 备份当前 server/web/sources（含依赖，不含 data/）
  7. systemctl stop → 替换目录 → systemctl start
  8. /health + 首页校验通过 → 写 state=updated
     校验失败 → 自动从备份回滚并再次健康检查 → 写 state=rolled-back
  9. 清理多余备份
```

### 配置

`/etc/hongguo-web-update.conf` 是普通 shell 变量文件，主脚本在启动时加载，**改完下次检查即生效，无需重启 timer**。

| 变量 | 默认 | 说明 |
| --- | --- | --- |
| `TRACK` | `release` | `release` = 按 release tag；`main` = 按 main 分支 commit |
| `APP_DIR` | `/opt/hongguo-web` | 应用根目录 |
| `SERVICE` | `hongguo-web.service` | 要重启的 systemd 服务 |
| `HEALTH_URL` | `http://127.0.0.1:8787/health` | 健康检查地址 |
| `HOME_URL` | `http://127.0.0.1:8787/` | 首页可达性检查 |
| `STATE_DIR` / `BACKUP_DIR` / `LOG_FILE` / `LOCK_FILE` | 见脚本 | 状态、备份、日志、锁位置 |
| `KEEP_BACKUPS` | `5` | 保留备份数量 |
| `SKIP_SELFTEST` | `0` | `1` = 跳过 136 断言离线自测（不推荐） |
| `CURL_MAX_TIME` | `600` | 单次源码包下载超时（秒） |
| `HEALTH_RETRIES` / `HEALTH_INTERVAL` | `20` / `2` | 重启后健康检查重试次数与间隔（秒） |
| `REPO` | `kid941005/hongguo-web` | 上游仓库 |

### 调度

默认 `OnCalendar=*-*-* 00,12:00`（主机时区；UTC 主机对应北京时间 08:00 / 20:00），`Persistent=true`，`RandomizedDelaySec=15min`。

改成「每次执行完成后 12 小时」的滚动间隔：编辑 timer，去掉 `OnCalendar` / `Persistent`，改为

```ini
OnBootSec=15min
OnUnitActiveSec=12h
```

然后 `sudo systemctl daemon-reload && sudo systemctl restart hongguo-web-update.timer`。

### 常用命令

```bash
/usr/local/sbin/hongguo-auto-update.sh --check-only   # 只检查有无新版本，不做任何改动
/usr/local/sbin/hongguo-auto-update.sh --force        # 强制重装当前最新版（演练/修复）
systemctl start hongguo-web-update.service            # 立即执行一轮完整检查
journalctl -u hongguo-web-update.service -f           # 实时日志
tail -f /var/log/hongguo-web-update.log               # 文本日志
cat /var/lib/hongguo-web/state.json                   # 状态
```

手动回滚到某次备份：

```bash
sudo systemctl stop hongguo-web
sudo rm -rf /opt/hongguo-web/{server,web,sources}
sudo tar xzf /var/backups/hongguo-web/<备份文件>.tar.gz -C /opt/hongguo-web
sudo systemctl start hongguo-web
curl -s http://127.0.0.1:8787/health
```

### 状态字段

| 字段 | 含义 |
| --- | --- |
| `version` / `tag` / `commit` | 当前已装版本、来源 tag、commit |
| `last_check` / `last_update` | 最近检查 / 更新时间 |
| `last_result` | `up-to-date` / `updated` / `rolled-back` / `check-failed` / `download-failed` / `selftest-failed` / `syntax-failed` / `deps-failed` / `upstream-older` / `skipped-prerelease` |
| `backup` | 最近一次备份路径 |
| `previous_version` / `rollback_at` | 上一版本与回滚时间 |

### 验证记录

在 192.168.6.190 上实际演练过：

| 场景 | 结果 |
| --- | --- |
| 版本一致 | `up to date`，无动作；timer → service 链路 `Result=success` |
| 把状态伪造成 `0.13.0` | 正确输出 `UPDATE_AVAILABLE installed=0.13.0 upstream=v0.14.0` |
| `--force` 全链路 | 语法检查、136/136 自测、1.2M 备份、切换重启、`/health` 200 |
| 注入「首页探测 404」 | 自动回滚成功，服务恢复健康 |
| 演练收尾 | 上游 smoke 6/6（含真实取流 22 MB）、局域网首页 200 |

### 已知限制

- 只适用于**裸机 systemd** 部署；Docker 部署请直接用 `docker compose pull && docker compose up -d`。
- 只替换 `server/` `web/` `sources/` 与仓库元数据文件，**不改**主服务的 unit 文件、`/etc` 配置和 `data/`（账号、历史、导入的源全部保留）。
- 更新会重启服务，有几十秒中断；建议把检查时间放在低峰。
- 依赖 GitHub API（未认证额度 60 次/小时，12 小时一次完全够用）；API 不可达或限流时**跳过本轮**，下一轮重试，不会误更新。
- 源码包来自 codeload / github.com archive，国内链路可能较慢（实测 4.6 MB 需 2–3 分钟），已设 600s 下载超时与 40 分钟 oneshot 超时。
- 预发布版本跳过；上游 tag 低于已装版本时不降级。

---

## 二、ShortDramaCat 自动更新与 OOM 防护

面向 Gitee 上发布**闭源二进制**的 Headless 版短剧猫：查 `releases/latest` → 下载 → ELF 架构校验 → 原子切换固定入口软链接 → 重启 → `/api/ping` + 首页健康检查 → 失败自动回滚。每天北京时间 04:00~04:30 执行一次，关机错过可补跑。

**适用场景**：x86_64 / aarch64 原生主机，或 armv7l / armhf 32 位小主机（自动装 `qemu-user-static` + 注册 binfmt 规则来跑 AArch64 二进制）。

```bash
cd hongguo-update/shortdramacat
bash install-shortDramaCat.sh -H <目标机IP> -u root     # 交互输一次 SSH 密码
SDC_HOST=<目标机IP> bash oom-fix.sh                     # 可选：小内存设备加装 OOM 防护
```

安装完成后访问 `http://<设备IP>:9587`。设备端日常运维：

```bash
systemctl list-timers shortdramacat-upgrade.timer          # 下次执行时间
systemctl start shortdramacat-upgrade.service              # 立即检测/升级
journalctl -u shortdramacat-upgrade --since today          # 每次检测结果
/opt/shortdramacat/upgrade-shortDramaCat.sh -f             # 强制重装当前版本
```

| 与 hongguo-web 模块的差异 | 说明 |
| --- | --- |
| 更新源 | Gitee Releases 附件（不是 GitHub 源码包） |
| 校验 | ELF magic / 位数 / machine，而非 `node --check` + 离线自测 |
| 切换方式 | 固定入口软链接原子切换 + 保留最近 3 个版本，而非整目录备份 |
| 额外能力 | 架构自适应（含 qemu 指令翻译）、binfmt 自愈、OOM 三层防护 |
| 编排位置 | 在**本机**通过 SSH 部署；hongguo-web 的 `install.sh` 是**目标机本地**执行 |

完整文档、文件清单、参数表、手工部署方法与实测记录见 **[shortdramacat/README.md](shortdramacat/README.md)**；二进制指纹、反编译不可行性、armv7l 跑 AArch64 的通用方法与 OOM 根因见 [shortdramacat/docs/reverse-notes.md](shortdramacat/docs/reverse-notes.md)。

---

## 许可

本仓库只包含运维脚本，不含上游项目代码或二进制。

- hongguo-web 上游采用 **GPL-3.0-only**；
- ShortDramaCat 上游为**闭源软件**，README 声明「仅供学习与技术交流使用，严禁商业用途」。本仓库未修改其二进制、未绕过授权机制、未分发任何反编译产物；正式使用请向上游索取授权或对应架构构建。

使用与分发请遵循各自上游的许可条款。
