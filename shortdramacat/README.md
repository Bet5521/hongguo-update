# ShortDramaCat 自动更新与运维模块

针对 [kiroswu/hongguo-shortdramabox](https://gitee.com/kiroswu/hongguo-shortdramabox) 的 **Headless 版「短剧猫 ShortDramaCat」**：一键安装、每 2 小时自动检查更新、失败自动回滚，以及 armv7l 设备上播放导致 OOM 的防护。

> **本机直接安装**请优先用 [`../deploy/install-shortdramabox.sh`](../deploy/install-shortdramabox.sh)：`sudo bash ../deploy/install.sh shortdramabox`，它按主机架构选附件、按内存档位配置 cgroup 与回收阈值、生成 2 小时 timer，并使用不硬编码架构的 `../deploy/shortdramacat-update.sh`。本目录的脚本是**从本机通过 SSH 部署到远端**的旧编排入口，二者按需选用。

> 上游仓库只有 README 与截图，程序以**闭源二进制**形式发布在 Gitee Releases。本模块只做版本检测、安全切换与进程守护，不含任何程序二进制或反编译产物。

## 两个更新脚本的分工（重要）

仓库里有两份同名逻辑的升级脚本，用途不同，**不要混用**：

| 文件 | 运行位置 | 适用 | 说明 |
| --- | --- | --- | --- |
| `install-shortDramaCat.sh` | **本机**（Windows Git Bash / Linux） | 全部架构 | 编排脚本，通过 SSH 部署到目标机；会**内嵌生成**一份与目标架构匹配的通用升级脚本（含 `PORT` / `ASSET_KEY` / `ELF_MACHINE` / `QEMU_PREFIX` 参数），覆盖设备端同名文件 |
| `upgrade-shortDramaCat.sh` | **设备端** `/opt/shortdramacat/` | armv7l + qemu 场景 | 已在 armv7l/armhf 小主机上实测的设备端脚本，可直接 scp 上去单独使用（例如手工修复定时升级链路）；硬编码 `QEMU=/usr/bin/qemu-aarch64-static`、`ASSET_KEY=aarch64-linux` |

x86_64 / aarch64 **原生**架构请用 `install-shortDramaCat.sh`，它生成的版本不带 qemu 前缀、按架构选 `x86_64-linux` 或 `aarch64-linux` 附件。

## 文件

| 文件 | 说明 |
| --- | --- |
| `install-shortDramaCat.sh` | 本机编排安装：探测架构 → 下载 → ELF 校验 → 上传 → systemd 服务/timer → 健康检查 |
| `upgrade-shortDramaCat.sh` | 设备端升级脚本（armv7l + qemu），`-v` 指定版本 / `-f` 强制重装 |
| `oom-fix.sh` | 本机编排：给已部署设备加装 OOM 三层防护，幂等、低内存时零中断 |
| `shortdramacat-memguard.sh` | 设备端内存守护，按 RSS + 播放连接数决定是否重启回收 |
| `systemd/*.service` `*.timer` `*.conf` | 已验证的参考单元与配置，供手工部署或对照 |
| `docs/reverse-notes.md` | 二进制指纹、反编译不可行性、armv7l 跑 AArch64 的通用方法、OOM 根因与实测记录 |

## 运行时路径（目标机）

| 路径 | 内容 |
| --- | --- |
| `/opt/shortdramacat/shortdramacat` | **固定入口软链接** → 版本化二进制 |
| `/opt/shortdramacat/ShortDramaCat-vX.Y.Z-<arch>-linux` | 版本化二进制，保留最近 3 个 |
| `/opt/shortdramacat/upgrade-shortDramaCat.sh` | 升级脚本（2 小时 timer 调用） |
| `/opt/shortdramacat/shortdramacat-memguard.sh` | 内存守护（OOM 防护启用后） |
| `/etc/systemd/system/shortdramacat{,-upgrade,-memguard}.{service,timer}` | 服务与定时器 |
| `/etc/systemd/system/shortdramacat.service.d/10-memory.conf` | cgroup 内存限制 drop-in |
| `/etc/sysctl.d/99-shortdramacat-oom.conf` | 内核回收参数 |
| `/etc/binfmt.d/qemu-aarch64.conf` | armv7l 透明执行 AArch64 ELF 的规则 |
| `http://<设备IP>:9587` | Web 前端；`/api/ping` 为健康检查 |

## 快速开始

### 1. 安装（在本机执行）

```bash
git clone git@github.com:Bet5521/hongguo-update.git
cd hongguo-update/shortdramacat

bash install-shortDramaCat.sh -H <目标机IP> -u root
# 或 SDC_HOST=<目标机IP> bash install-shortDramaCat.sh
```

会提示**交互输入一次 SSH 密码**（不回显、不落盘、不写脚本），后续多次 ssh/scp 复用。前提：目标机是 systemd 的 Linux、root 可 SSH 登录；本机有 `ssh` / `scp` / `curl` / `python3`。

常用参数：

| 参数 | 默认 | 说明 |
| --- | --- | --- |
| `-H, --host` | 必填（或 `SDC_HOST`） | 目标机 IP |
| `-u, --user` | `root` | SSH 用户 |
| `--ssh-port` / `--web-port` | `22` / `9587` | SSH 端口 / Web 端口 |
| `-v, --version` | `latest` | 指定安装版本 |
| `--no-timer` | — | 不启用自动升级 |
| `-f, --force` | — | 强制重装当前版本 |
| `--dry-run` | — | 只打印计划，不联网、不要密码 |
| `--check <arch>` | — | 本地自检资产解析与 ELF 校验（`x86_64` / `aarch64` / `armv7l`） |

架构自适应：

| 目标架构 | 附件 | 执行方式 |
| --- | --- | --- |
| `x86_64` / `amd64` | `*-x86_64-linux` | 原生 |
| `aarch64` / `arm64`（64 位用户空间） | `*-aarch64-linux` | 原生 |
| `armv7l` / `armhf` / 32 位用户空间 | `*-aarch64-linux` | 自动装 `qemu-user-static` + 注册 binfmt，unit 带 qemu 前缀 |

### 2. 手动升级 / 查看更新结果

```bash
ssh root@<设备IP> '/opt/shortdramacat/upgrade-shortDramaCat.sh'       # 检查并升级
ssh root@<设备IP> '/opt/shortdramacat/upgrade-shortDramaCat.sh -f'    # 强制重装当前版本
systemctl start shortdramacat-upgrade.service                          # 在设备端立即跑一轮
journalctl -u shortdramacat-upgrade --since today                       # 看每次检测结果
systemctl list-timers shortdramacat-upgrade.timer                       # 下次执行时间
```

无新版本时只查一次 Gitee API 就退出，**不重启服务**；有新版本约 3 秒中断，健康检查失败自动回滚旧入口。

### 3. OOM 防护（armv7l 小内存设备建议装）

```bash
SDC_HOST=<设备IP> bash oom-fix.sh
# 非交互：SDC_HOST=<设备IP> SDC_SSH_PASS='xxx' bash oom-fix.sh
```

幂等可重复运行；当前 RSS 低于 350 MB 时只刷新配置、零中断。守护阈值可用 `SDC_SOFT_KB` / `SDC_HARD_KB` / `SDC_PORT` 调整。

```bash
journalctl -u shortdramacat-memguard -n 30                              # 回收记录
ssh root@<设备IP> '/opt/shortdramacat/shortdramacat-memguard.sh -f'    # 手动回收
systemctl disable --now shortdramacat-memguard.timer                    # 停用守护
```

## 手工部署（不用编排脚本）

参考 `systemd/` 下的单元：

```bash
install -m 755 upgrade-shortDramaCat.sh /opt/shortdramacat/
install -m 644 systemd/shortdramacat-upgrade.service /etc/systemd/system/
install -m 644 systemd/shortdramacat-upgrade.timer  /etc/systemd/system/
systemctl daemon-reload
systemctl enable --now shortdramacat-upgrade.timer
```

`shortdramacat.service` 默认是 **armv7l + qemu** 版本；x86_64 / aarch64 原生机器把 `ExecStart` 里的 `/usr/bin/qemu-aarch64-static` 前缀去掉。

`qemu-aarch64.conf` 必须只含**一行**规则（不能有注释），因为升级脚本的 binfmt 自愈逻辑会直接把整个文件内容写进 `/proc/sys/fs/binfmt_misc/register`。

## 调度说明

调度已统一为**滚动 2 小时**：

```ini
OnBootSec=10min
OnUnitActiveSec=2h
AccuracySec=1min
RandomizedDelaySec=5min
```

开机 10 分钟后首检，之后每轮结束 2 小时再检；无新版本时更新脚本只查一次 API 即退出，不重启服务。改间隔（例如 6 小时）：

```bash
sed -i 's/^OnUnitActiveSec=.*/OnUnitActiveSec=6h/' /etc/systemd/system/shortdramacat-upgrade.timer
systemctl daemon-reload && systemctl restart shortdramacat-upgrade.timer
```

## 实测记录

| 场景 | 结果 |
| --- | --- |
| 三架构 `--check` | 真实下载并校验：x86_64 `0x3E`、aarch64 `0xB7`、armv7l 自动挂 qemu |
| stub 全流程 | 三种架构生成的远端脚本与 payload `bash -n` 通过、占位符 0 残留 |
| 异常输入 | 错误版本 `-v v9.9.9` 报错且服务保持 active；非法端口/架构正确拒绝 |
| 真实部署 | armv7l 设备完整安装 rc=0，服务 active+enabled，局域网首页 200 |
| 自动升级 | 上游发布 v0.8.0 后次日 04:08 自动升级成功；后续两天检测均 `Result=success` |
| 新版本兼容复核（2026-11-16） | 上游已迭代至 v0.8.6；`--check x86_64` / `aarch64` 均能正确解析附件并通过 ELF 校验（`0x3E` / `0xB7`），aarch64 仍为静态链接，qemu 分支兼容 |
| binfmt 持久化 | 注销规则 → `systemctl restart systemd-binfmt` 自动恢复 → AArch64 ELF 透明执行 |
| OOM 防护 | RSS 725 MB → 20 MB、可用 160 MB → 810 MB；硬阈值强制回收 + 健康检查通过 |
| 幂等 | 安装脚本重复运行跳过；oom-fix 低内存重跑零中断 |

## 已知限制

- **上游闭源**：不能重编译、不能改内存泄漏；armv7l 走 qemu 指令翻译，重负载性能低于原生。
- **播放仍会周期性中断**：1GB 设备持续播放约每 45 分钟触发一次回收（约 3 秒）。根治需迁到内存充足的 x86_64 / aarch64 原生主机。
- 上游若改附件命名或发布 armhf 原生版，需要相应调整脚本匹配规则或去掉 qemu 前缀；这两种情况脚本都会保留旧版本、不会损坏服务。
- H.265 解码发生在**播放端浏览器**，与服务端无关；Linux Chrome 不支持 HEVC 时需在应用内开「软件解码」或改用 Firefox。
- 编排脚本默认把临时文件放 `/d/buddy`（Windows Git Bash 环境，避免污染 C 盘），Linux 上自动回退 `${TMPDIR:-/tmp}`。
