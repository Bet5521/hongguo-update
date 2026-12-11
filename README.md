# hongguo-update

面向「红果短剧」相关项目的**安装部署 + 自动更新 + OOM 防护**脚本集。仓库只含运维脚本，不含任何上游程序代码或二进制。

三个上游项目均可一键部署在本机（systemd Linux），安装时自动识别系统/CPU 架构选择合适产物，按主机内存套用统一的内存档位，并同步配置**每 2 小时**滚动执行的自动更新。

| 上游项目 | 安装脚本 | 部署形态 | 端口/健康检查 | 更新源 |
| --- | --- | --- | --- | --- |
| [sunnysky123/hongguo-web](https://github.com/sunnysky123/hongguo-web) | `deploy/install-sunnysky-web.sh` | 官方平台发行包（自带 Node 运行时），版本化目录 + 固定软链 | `8000` / `/health` | GitHub Releases 资产 |
| [kid941005/hongguo-web](https://github.com/kid941005/hongguo-web) | `deploy/install-kid-web.sh` | 源码 + Node 22 裸机部署（`/opt/hongguo-web`） | `8787` / `/health` | GitHub Release 源码包 |
| [kiroswu/hongguo-shortdramabox](https://github.com/kiroswu/hongguo-shortdramabox) | `deploy/install-shortdramabox.sh` | ShortDramaCat 闭源 headless 二进制 + systemd | `9587` / `/api/ping` | Gitee Releases 附件 |

旧的两套脚本（仓库根目录的 `install.sh`、`shortdramacat/install-shortDramaCat.sh`）仍然可用，调度已统一改为每 2 小时，见文末「兼容旧入口」。

---

## 一、快速开始

在目标 Linux 主机（root 或 sudo）上：

```bash
git clone https://github.com/Bet5521/hongguo-update.git
cd hongguo-update

sudo bash deploy/install.sh sunnysky-web            # 或 kid-web / shortdramabox
sudo bash deploy/install.sh all                     # 三个都装（默认参数）

sudo bash deploy/install.sh sunnysky-web --dry-run  # 只看探测结果和计划，不改动系统
sudo bash deploy/install.sh --list                  # 列出模块名
```

每个安装脚本也可以直接调用，并支持各自的参数：

```bash
sudo bash deploy/install-sunnysky-web.sh --port 8000 --bind 0.0.0.0 --allow-qemu
sudo bash deploy/install-kid-web.sh --port 8787 --track release
sudo bash deploy/install-shortdramabox.sh --port 9587 --no-guard
```

安装流程的共同步骤：

1. 读取 `/etc/os-release`、`uname -m`、glibc 版本和 `MemTotal`，打印主机画像；
2. 按架构从上游选取匹配产物（见下表），校验压缩包结构或 ELF 头；
3. 先在 staging 目录完成校验/依赖安装/上游自检，**再**切换线上目录，健康检查失败自动回滚；
4. 写入 systemd service + cgroup 内存 drop-in + 更新器 oneshot + 2 小时 timer；
5. 立即拉起服务并做健康检查，输出访问地址、内存档位和运维命令。

---

## 二、架构与产物选择

| 主机架构 | sunnysky-web | kid-web | shortdramabox |
| --- | --- | --- | --- |
| `x86_64` / `amd64` | `Linux-x64.zip` | Node `linux-x64`（源码安装） | `ShortDramaCat-*-x86_64-linux` 原生 |
| `aarch64` / `arm64` | `Linux-arm.zip` | Node `linux-arm64` | `ShortDramaCat-*-aarch64-linux` 原生 |
| `armv7l` / `armhf`（32 位用户空间） | 需 `--allow-qemu`：ARM64 包 + `qemu-aarch64-static`（建议用 `--node24` 变体） | Node `linux-armv7l`，源码安装 | `aarch64-linux` 附件 + qemu-user-static + binfmt 注册 |
| glibc < 2.28（CentOS 7 / Debian 9-10 / Ubuntu 18.04） | 自动改用 `-node24` 变体 | 自带下载的 Node 22，不受系统 glibc 影响 | 静态链接二进制，无依赖 |

不识别的架构会直接报错退出，不会下载错误产物。sunnysky 的 `-node24` 变体与默认包功能完全一致，只是内置 Node 24 以兼容老系统。

---

## 三、内存规范（防止 OOM 打死整机）

安装脚本按 `MemTotal` 选四档，**所有模块共用同一张表**：

| 档位 | MemTotal | `MemoryHigh` | `MemoryMax` | Node heap 上限 | 缓存/图片缓存 | SDC 软/硬回收 |
| --- | --- | --- | --- | --- | --- | --- |
| `tiny` | < 1 GiB | 448M | 560M | 192M | 32 / 16 MB | 350 / 560 MB |
| `small` | 1–2 GiB | 768M | 960M | 384M | 64 / 32 MB | 560 / 700 MB |
| `medium` | 2–4 GiB | 1280M | 1600M | 768M | 128 / 64 MB | 900 / 1100 MB |
| `normal` | ≥ 4 GiB | 2048M | 2560M | 1536M | 192 / 96 MB | 1400 / 1800 MB |

上限还会再按「给内核和 sshd 预留 256 MiB（小机）/ 512 MiB（大机）」二次收敛，因此极小内存主机也不会把整机吃满。

实际落地的四层保护：

1. **cgroup 硬隔离**：`/etc/systemd/system/<service>.d/10-memory.conf` 写入 `MemoryHigh` / `MemoryMax` / `OOMPolicy=stop`，最坏只杀本服务并自动重启；
2. **进程级上限**：Node 服务带 `NODE_OPTIONS=--max-old-space-size=<档位>`，sunnysky 另设 `HG_MEM_CACHE_MAX_MB` / `HG_IMG_CACHE_MAX_MB` / 缓存文件数 / 下载并发；
3. **主动回收**：ShortDramaCat 每 3 分钟检查 RSS，空闲超软阈值或达硬阈值时重启回收，带健康检查和活跃连接判断；
4. **内核回收**：`/etc/sysctl.d/99-hongguo-deploy-oom.conf` 调整 `swappiness` / `page-cluster` / `watermark_scale_factor`，让 zram/swap 更早介入。

查看实际值：

```bash
systemctl show hongguo-web-sunnysky -p MemoryHigh -p MemoryMax
cat /etc/systemd/system/hongguo-web-sunnysky.service.d/10-memory.conf
journalctl -u shortdramacat-memguard -n 30
```

---

## 四、自动更新（每 2 小时）

三个模块各有一套 `oneshot service + rolling timer`，统一为：

```ini
OnBootSec=10min
OnUnitActiveSec=2h
AccuracySec=1min
RandomizedDelaySec=5min
```

即开机 10 分钟后首检，之后每轮结束 2 小时再检，带 5 分钟随机抖动。timer 只负责触发，**真正的更新器自带 `flock` 并发锁和网络失败跳过逻辑**：无新版本不重启服务，API 不可达只记状态等下一轮。

| 模块 | timer | 更新器 | 状态/日志 |
| --- | --- | --- | --- |
| sunnysky-web | `hongguo-web-sunnysky-update.timer` | `/usr/local/sbin/hongguo-sunnysky-update.sh` | `/var/lib/hongguo-web-sunnysky/state.json`、`/var/log/hongguo-web-sunnysky-update.log` |
| kid-web | `hongguo-web-update.timer` | `/usr/local/sbin/hongguo-auto-update.sh` | `/var/lib/hongguo-web/state.json`、`/var/log/hongguo-web-update.log` |
| shortdramabox | `shortdramacat-update.timer` | `/usr/local/sbin/shortdramacat-update.sh` | `/var/log/shortdramacat-update.log` |

通用运维命令：

```bash
systemctl list-timers '*update*' --no-pager              # 下次触发时间
systemctl start hongguo-web-sunnysky-update.service     # 立即跑一轮
systemctl start hongguo-web-update.service
systemctl start shortdramacat-update.service
journalctl -u shortdramacat-update --since today
```

更新器均为「先校验、后切换、失败回滚」：

- sunnysky：GitHub release 资产 → 校验包内 `web/index.html`、`server/src/main.js`、内置 node → 上游 `--selftest` → **注入 fork 播放器设置补丁** → 切换固定软链 → `/health` + 首页 + **设置标记校验** → 失败回滚，保留最近 3 个版本；
- kid-web：源码包结构 → `node --check` → staging `npm install --omit=dev` → 136 断言离线自测 → 备份并切换 → `/health` + 首页 → 失败回滚，`data/` 永不覆盖；
- shortdramabox：Gitee release 附件 → ELF64/machine 校验 → 切换固定入口软链 → 重启 → `/api/ping` + 首页 → 失败回滚，保留最近 3 个二进制。

用户数据（账号、历史、密钥、缓存、下载剧集）都放在版本目录之外，更新不会覆盖；sunnysky 的 `apikeys.json`、`download/`、`stream-cache/` 在 `/var/lib/hongguo-web-sunnysky/userdata/`。

### 4.1 播放器全局设置保护（sunnysky-web，重要）

[`Bet5521/hongguo-web`](https://github.com/Bet5521/hongguo-web) fork 在
`web/index.html`、`web/styles.css`、`web/app.js` 里增加了**播放器全局设置**
（默认清晰度、播放倍速，偏好存浏览器 `localStorage:hg_player_pref`）。
上游 `sunnysky123/hongguo-web` 的发行包**不含这些改动**；而本模块的 sunnysky
安装/更新每次都会创建全新版本目录并完整解压发行包，若不处理，设置功能会被
直接覆盖丢失。

`deploy/lib/fork-guard.sh` 提供统一保护，安装器与更新器都会调用：

| 阶段 | 动作 |
| --- | --- |
| 切换入口**之前** | 把 fork 版三份前端文件注入新版本目录（上游业务代码、内置 Node 保持原样） |
| 注入后 | 校验 8 个必需标记：`streamQualityParam` / `applyVideoPrefs` / `hg_player_pref` / `id="setQuality"` / `id="setSpeed"` / `id="settingsBtn"` / `.set-group {` / `.set-control {`；并禁止字幕代码残留 |
| 切换入口**之后** | 再校验一次线上 `current` 目录，标记丢失立即回滚到旧版本 |
| 任何一步失败 | 严格模式（默认）**中止切换**，线上代码保持不变 —— 宁可不更新，也不丢设置 |

补丁来源优先级（一次拉取后即可完全离线更新）：

1. `$FORK_PATCH_DIR`（默认 `/var/lib/hongguo-web-sunnysky/fork-patch/`，在版本目录之外，不会被清理）；
2. 当前线上版本 `current/web/` 的三份文件（离线延续用户正在用的设置代码）；
3. 联网拉取 `Bet5521/hongguo-web` 的 `v1.4.7` 源码 tarball，只提取三份前端文件写入缓存。

配置项在 `/etc/hongguo-sunnysky-update.conf`（重新运行安装脚本即可补齐保护库）：

| 变量 | 默认 | 说明 |
| --- | --- | --- |
| `FORK_REPO` | `Bet5521/hongguo-web` | 补丁源仓库 |
| `FORK_REF` | `v1.4.7` | 补丁 tag / 分支；fork 更新设置功能后改这里并置 `FORK_PATCH_REFRESH=1` |
| `FORK_PATCH_DIR` | `$DATA_DIR/fork-patch` | 持久补丁缓存 |
| `FORK_PATCH_OFFLINE` | `0` | `1` = 只用缓存 / 线上版本，不联网 |
| `FORK_PATCH_STRICT` | `1` | **保持 `1`**；设为 `0` 时补丁缺失会降级为上游原版（设置功能会丢） |
| `FORK_PATCH_REFRESH` | `0` | `1` = 强制联网刷新缓存 |

**已有部署升级**：重新跑一次 `sudo bash deploy/install.sh sunnysky-web`，
会安装 `/usr/local/lib/hongguo-fork-guard.sh` 并给现有版本目录补注入补丁。
更新器在保护库缺失时**拒绝执行**（日志 `fork-guard-missing`），避免悄悄覆盖设置。

排查：

```bash
cat /var/lib/hongguo-web-sunnysky/fork-patch/PATCH_INFO
grep -c 'streamQualityParam' /opt/hongguo-web-sunnysky/current/web/app.js   # 应 > 0
journalctl -u hongguo-web-sunnysky-update --since today | grep fork-guard
```

> 保护只覆盖三份前端文件；上游后续的前端改动需按 `hongguo-web` 仓库
> README 10.8 的一键合并流程手动同步，后端 `server/` 仍自动跟随上游。

---

## 五、各模块说明

### 5.1 sunnysky123/hongguo-web

```bash
sudo bash deploy/install.sh sunnysky-web --port 8000
curl http://127.0.0.1:8000/health
```

- 安装目录：`/opt/hongguo-web-sunnysky/versions/<tag>`，`current` 为固定入口软链；
- 服务：`hongguo-web-sunnysky.service`，运行用户 `hongguo-sk`；
- 配置：`/etc/hongguo-sunnysky.env`（`PORT` / `BIND_HOST` / `HG_OPEN_BROWSER=0` / `ADMIN_TOKEN` / 缓存上限）。已存在的 `ADMIN_TOKEN` 不会被覆盖；
- 更新配置：`/etc/hongguo-sunnysky-update.conf`（`ASSET_SUFFIX`、端口、`KEEP`、下载超时，以及 `FORK_*` 播放器设置保护项，见 4.1）；
- 播放器设置补丁：`/usr/local/lib/hongguo-fork-guard.sh` 与 `/var/lib/hongguo-web-sunnysky/fork-patch/`，更新时不会被覆盖；
- armv7l 必须显式加 `--allow-qemu`；该架构无原生发行包，默认拒绝安装以免误用 ARM64 二进制。

手动检查/强制重装：

```bash
/usr/local/sbin/hongguo-sunnysky-update.sh --check-only
/usr/local/sbin/hongguo-sunnysky-update.sh --force
```

### 5.2 kid941005/hongguo-web

```bash
sudo bash deploy/install.sh kid-web --port 8787 --track release
curl http://127.0.0.1:8787/health
```

- 安装目录：`/opt/hongguo-web`（`server/` `web/` `sources/` `data/`），运行用户 `hongguo`；
- 若系统 Node < 22.13，会自动下载官方 Node 22 到 `/opt/hongguo-web-runtime/`，按架构选 `x64` / `arm64` / `armv7l`；
- 服务：`hongguo-web.service`，环境变量 `/etc/hongguo-web.env`；
- 更新器沿用根目录已验证的 `hongguo-auto-update.sh`，`TRACK=release` 按 tag 比较，`TRACK=main` 按 commit 比较；
- `ffmpeg` 由上游转码链路使用，缺失时安装脚本只告警（按需 `apt install ffmpeg`）。

```bash
/usr/local/sbin/hongguo-auto-update.sh --check-only
/usr/local/sbin/hongguo-auto-update.sh --force
```

### 5.3 kiroswu/hongguo-shortdramabox（ShortDramaCat）

```bash
sudo bash deploy/install.sh shortdramabox --port 9587
curl http://127.0.0.1:9587/api/ping
```

- 安装目录：`/opt/shortdramacat/`，`shortdramacat` 为固定入口软链；
- 服务：`shortdramacat.service`，单元位于 `/etc/systemd/system/`；
- 更新配置：`/etc/shortdramacat-update.conf`（`ASSET_KEY` / `ELF_MACHINE` / `QEMU_PREFIX` / `PORT`）；同一份更新器脚本适配三种架构，不再像旧脚本那样硬编码 armv7l+qemu；
- 内存守护：每 3 分钟检查 RSS，阈值由安装时的内存档位写入 `/etc/systemd/system/shortdramacat-memguard.service`；`--no-guard` 可关闭。
- 上游为**闭源软件**，脚本只做下载、校验、守护和切换，不含二进制或反编译产物。

```bash
/usr/local/sbin/shortdramacat-update.sh -f          # 强制重装当前版本
/usr/local/sbin/shortdramacat-update.sh -v v0.9.9   # 指定版本
/opt/shortdramacat/shortdramacat-memguard.sh -f     # 手动回收内存
```

历史故障分析（OOM 根因、armv7l 跑 AArch64 的方法、二进制指纹）见 [`shortdramacat/docs/reverse-notes.md`](shortdramacat/docs/reverse-notes.md)。

---

## 六、兼容旧入口

仓库根目录的 `install.sh` 与 `shortdramacat/` 模块仍保留，适合「应用已经装好、只想装更新器」或「从本机通过 SSH 部署到远端」的场景。

```bash
sudo bash install.sh                                       # 仅装 kid-web 更新器（2 小时）
bash shortdramacat/install-shortDramaCat.sh -H <IP> -u root # 从本机 SSH 部署 ShortDramaCat
SDC_HOST=<IP> bash shortdramacat/oom-fix.sh                # 给已部署设备补 OOM 防护
```

- 旧入口生成的 timer 也已改为 `OnUnitActiveSec=2h`；参考单元 `shortdramacat/systemd/shortdramacat-upgrade.timer` 同步更新；
- 旧模块各自文档见 [`shortdramacat/README.md`](shortdramacat/README.md)；
- 新入口（`deploy/`）是**本机安装**，旧 ShortDramaCat 入口是**本机编排 + 远端安装**，二者不要混用在同一套文件上。

---

## 七、验证脚本

本仓库脚本在提交前做以下检查（Windows Git Bash 亦可）：

```bash
bash -n deploy/*.sh deploy/lib/*.sh install.sh hongguo-auto-update.sh \
       shortdramacat/*.sh shortdramacat/systemd/*.conf
bash deploy/install.sh sunnysky-web --dry-run     # 需要 root 权限才会执行探测
bash deploy/install.sh kid-web --dry-run --port 9000
bash deploy/install.sh shortdramabox --dry-run
```

`--dry-run` 只打印架构探测、内存档位、产物选择和调度计划，不联网下载、不写 systemd。
`tests/test-deploy.sh` 另含 12 项 **fork 播放器设置保护**断言（上游原版识别、离线延续、
缓存复用、严格模式拒绝、字幕残留检测、安装器/更新器接线检查），全部离线运行。

---

## 八、许可

本仓库只包含运维脚本，不含上游项目代码或二进制。

- sunnysky123/hongguo-web：MIT；kid941005/hongguo-web：GPL-3.0-only；
- ShortDramaCat：闭源，上游声明「仅供学习与技术交流使用，严禁商业用途」。本仓库未修改其二进制、未绕过授权、未分发反编译产物；正式使用请向上游索取授权或对应架构构建。

使用与分发请遵循各自上游的许可条款。
