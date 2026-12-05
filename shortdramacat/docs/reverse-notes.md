# ShortDramaCat 逆向分析与 armv7l 兼容适配笔记

> 最初基于 v0.7.0（AArch64）分析，2026-11-16 补充 v0.8.0 自动升级与 OOM 防护的实测结论。
> 本文只记录技术结论；本仓库不含任何二进制或反编译产物。

## 1. 二进制指纹

| 项 | 值 |
| --- | --- |
| 文件 | `ShortDramaCat-v0.7.0-aarch64-linux` |
| 大小 / MD5 | 5,989,720 B / `67ec3fa90d6212a68720313572fbfbe9` |
| 格式 | ELF64 little-endian / machine `0xB7` AArch64 / type `EXEC` |
| 链接 | 静态链接（无 `PT_INTERP`） |
| 符号 | 已 stripped（无 `.symtab`） |
| 区段 | `.text` 3,079,936 B；`.rodata` 1,814,148 B；`.eh_frame` 525,800 B |
| 指纹 | `rustc/` ×98、`library/std/src` ×41 → Rust 工具链 |
| 排除 | 无 Go build info / `.gopclntab` / .NET BSJB / PyInstaller / Node SEA / Electron / UPX |

结论：**Rust 原生静态编译产物**，不是打包的解释型程序。

后续版本复核：v0.8.0（6,055,256 B）与 v0.8.6（6,121,080 B）均为 ELF64 / `0xB7` / `EXEC` / **静态链接（无 `PT_INTERP`）**，附件命名规则未变，qemu 分支直接兼容，升级不会因动态链接或缺库失败。

## 2. 为什么「反编译取源码」不可行

1. 编译优化后类型、命名、注释、模块边界、控制流结构均已不可逆丢失，只剩 AArch64 机器码。
2. 二进制 stripped，没有函数名/符号表；反编译器最多产出汇编或伪 C，无法产出可重新编译的 Rust 源码。
3. 即便有伪代码，AArch64 → ARM32 是跨指令集移植，无法自动转换。
4. 没有源码就无法 `rustc --target armv7-unknown-linux-gnueabihf` 重编译出原生 armhf 版本。

上游 README 自述「完整源代码的开源正在考虑中」，仓库各分支/tag 只有 `README.MD` + 18 张截图；Releases 中的 `Source code (tar.gz)` 只是 tag 快照，实测 0 个 ELF / 0 个脚本 / 0 个配置文件。

## 3. 静态分析实际可恢复的信息

- **依赖**：290 个 Rust crate，主要有 tokio 1.53.2 / hyper 1.12.0 / reqwest 0.12.28 / rustls 0.23.45 / rusqlite 0.40.2 / tiny_http 0.12.0 / tower-http 0.6.11 / serde_json / uuid / flate2 / aes / sha2。
- **源码路径**：432 条 panic 字符串内嵌路径，项目自有模块 `src/bin/shortDramaCat.rs`、`account.rs`、`catalog.rs`、`cenc.rs`、`clip.rs`、`content_crypt.rs`、`creator.rs`、`device_pool.rs`、`device_profile.rs`、`dispatch.rs`、`downloader.rs`、`hive.rs`、`hostname.rs`、`http_session.rs`、`listen.rs` 等（仅文件名，**无实现**）。
- **CLI**：`run` / `status` / `stop`；`-f --foreground`、`--port`（9587）、`--bind`（0.0.0.0）、`--log`、`--pid-file`、`--ready-file`、`--crlspath`、`-h`、`-V`。
- **HTTP**：`/api/ping`、`/api/call`；内嵌前端 `index.html` + `assets/index-*.js`、`vendor-*.js`、`index-*.css`；另有 `hevcdec.*.wasm`（H.265 软解，前端 `softDecode` 为手动开关）。
- **存储**：SQLite `app.db`（192 条 SQL 字符串）、`config.json`、`online-*.json`、`shortDramaCat.pid`；配置 `/root/.config/.shortDramaBox`，数据 `/root/.local/share/shortDramaBox`。
- **外部域名**：上游站点、`api.github.com`、`gitee.com/api/v5`、jsdelivr / unpkg / npmmirror CDN。

## 4. 真正让它在 armv7l 上跑起来的方案

不做反编译，改用**用户态指令集翻译**（qemu-user）。

目标环境：armv7l 32 位内核 + armhf 32 位用户空间，Armbian/Debian 12，`binfmt_misc=enabled`。

关键发现：`qemu-user-static` 与 `/usr/bin/qemu-aarch64-static` 往往**本已安装**，直接执行 AArch64 ELF 仍报 `Exec format error` / rc=126，根因是**缺少 aarch64 的 binfmt_misc 注册规则**，不是架构不支持。

修复四步：

1. 注册规则 `:qemu-aarch64:M::…:/usr/bin/qemu-aarch64-static:F`（见 `systemd/qemu-aarch64.conf`）。
2. 持久化到 `/etc/binfmt.d/qemu-aarch64.conf`，由 `systemd-binfmt` 开机恢复（已模拟注销后重启验证）。
3. 二进制放 `/opt/shortdramacat/`，用**固定入口软链接** `shortdramacat -> <版本化文件>`。
4. `shortdramacat.service` 的 `ExecStart` 指向软链接并显式带 `qemu-aarch64-static` 前缀。

实测：`--version` rc=0；`GET /` 200 / 8728 B；前端 3 个 JS/CSS 全 200；`/api/ping` 200 `ok`；局域网 200；ping 延迟 11–31 ms；空闲 CPU ~1%、RSS ~31 MB；SQLite/config 正常生成。

## 5. 通用方法：在 armv7l 上执行任意 AArch64 二进制

`qemu-aarch64-static` 本身是 32 位 armhf 原生程序；内核只看到一个 32 位进程，由它在用户态翻译 AArch64 指令并转发系统调用，因此 32 位内核也能跑 64 位用户态程序。`binfmt_misc` 只是让内核按 ELF magic 自动挂上解释器，属于可选便利。

三个必要条件：

1. 解释器 `/usr/bin/qemu-aarch64-static`（缺则 `apt install -y qemu-user-static`）。
2. 透明执行（可选）：规则写入 `/etc/binfmt.d/qemu-aarch64.conf`。
3. 运行库：静态链接最省事；动态链接需 arm64 sysroot（`dpkg --add-architecture arm64 && apt install -y libc6:arm64`，运行时 `qemu-aarch64-static -L /usr/aarch64-linux-gnu ./app`）。判断方法：`readelf -l <bin> | grep INTERP`。

两种执行方式：

```bash
/usr/bin/qemu-aarch64-static /path/to/app_arm64 [args]   # A 显式，最稳
/path/to/app_arm64 [args]                                 # B 透明（需 binfmt）
```

架构自检：读 ELF 头，`EI_CLASS == 2` 且 `e_machine == 0xB7`。

| 现象 | 原因 | 处理 |
| --- | --- | --- |
| `Exec format error` / rc=126 | binfmt 规则丢失 | 注册规则或改用方式 A |
| `No such file or directory` | 动态链接器/库缺失 | 加 `-L` 或装 arm64 libc |
| `Illegal instruction` / 段错误 | qemu 版本旧 | 升级 `qemu-user-static` |
| 启动即退出 | 服务配置 | `journalctl -u <service> -n 50` |
| 明显偏慢 | 翻译开销 | 换 aarch64 原生系统最彻底 |

边界：仅用户态翻译；内核模块、依赖 64 位内核特性的程序不可用；ioctl/ABI、`/proc` 自指、ptrace 类场景可能有坑。

## 6. 更新链路与自动更新（每 2 小时）

固定入口是关键：systemd unit 指向 `/opt/shortdramacat/shortdramacat`（软链接），升级只换链接指向，**不改 unit**，也不会被安装脚本重装冲掉。

设备端升级脚本流程：查 Gitee `releases/latest` → 按架构挑 `*-aarch64-linux` / `*-x86_64-linux` 附件 → 校验 ELF magic / 64 位 / machine → 原子切换软链接 → `systemctl restart` → `/api/ping` + 首页健康检查 → 失败自动回滚旧入口 → 保留最近 3 个版本；附带自愈缺失的 binfmt 规则与 unit 路径。

调度用 systemd timer（日志统一进 journal，关机错过可补跑）：

```ini
OnBootSec=10min                           # 开机 10 分钟后首检
OnUnitActiveSec=2h                        # 之后每轮结束 2 小时再检
RandomizedDelaySec=5min                   # 随机抖动，避免多机同时打 API
Persistent=true                           # 错过补跑
```

行为：无新版本只查一次 API 后退出（不重启服务）；有新版本下载/校验/切换/重启约 3 秒中断；网络异常当次记 failed、次日重试；启动失败自动回滚。

**实测时间线**（设备为 UTC，换算北京时间）：

| 日期 | 事件 |
| --- | --- |
| 11-08 | 部署 v0.7.0，timer active+enabled，首次补跑「已是 v0.7.0」 |
| 11-09 16:20 (UTC+8) | 上游发布 v0.8.0 |
| 11-10 04:08 (UTC+8) | timer 检出 v0.8.0 → 下载/校验/切换/健康检查 → 「升级完成: v0.8.0」 |
| 11-11 / 11-12 04:0x | 连续两天「已是 v0.8.0，无需升级」，`Result=success`、`ExecMainStatus=0` |

## 7. OOM 根因与三层防护

现象：远程浏览器播放时设备内存持续上涨最终整机 OOM。实测 1GB RAM 的 armv7l 设备：

- RSS 单调增长约 **12 MB/min** 且不回落；`smaps_rollup` 显示 `Pss_Anon` 705 MB / `Private_Dirty` 705 MB，文件页仅 7 MB → 全是匿名脏页，`drop_caches` 无效。
- 日志 `[media] plan ... total=8MiB` / `fill#N` → 服务端在堆里缓冲媒体数据不归还，属**应用层泄漏**，闭源无法修复。
- zram 存在但换出速度跟不上增长；`MALLOC_ARENA_MAX` / `MALLOC_TRIM_THRESHOLD_` 实测对增长率无改善，确认不是 glibc arena 问题。

三层防护：

1. **cgroup 隔离** `10-memory.conf`：`MemoryHigh=560M` / `MemoryMax=700M` / `OOMPolicy=stop` / `Restart=on-failure` → 最坏只杀本服务自动重启，不拖垮 sshd 与整机。drop-in 独立于主 unit，升级/重装不会冲掉。
2. **主动回收** `shortdramacat-memguard.sh` + 每 3 分钟 timer：`<350MB` 不动；`≥350MB` 且无播放连接 → 无感重启；`≥560MB` 强制回收；有连接且未达硬阈值 → DEFER 保护播放；重启后轮询 `/api/ping`，`flock` 防并发。
3. **内核回收** `99-shortdramacat-oom.conf`：`swappiness=100` / `page-cluster=0` / `watermark_scale_factor=100` / `min_free_kbytes=16384`，让 zram 更早介入。

实测：首次部署 RSS 725 MB → 20 MB、可用内存 160 MB → 810 MB；幂等重跑零中断；硬阈值强制回收释放 539 MB 且健康检查通过。

**已知限制**：持续播放约每 45 分钟仍会强制回收一次、中断约 3 秒。根治只有换到 x86_64 / aarch64 原生 64 位主机（内存充足）跑对应原生二进制。

## 8. 边界、风险与合规

- 指令翻译有 CPU 开销，空闲无感；高并发/媒体重负载下明显低于原生。
- 若上游将来发布 armhf 原生版，去掉 unit 里的 qemu 前缀即可获得原生性能；若新版改动态链接，健康检查会失败并自动回滚，需补 arm64 sysroot。
- 若附件命名规则变化（不再是 `*-aarch64-linux`），升级脚本会报错并保持旧版本，需调整匹配规则；两种情况都不会把服务搞坏。
- **软件闭源**，上游 README 声明「仅供学习与技术交流使用，严禁商业用途」。本仓库只提供运维脚本：未修改二进制、未绕过任何授权机制、未分发任何反编译产物。正式使用请向上游索取 armhf 构建或源码。
