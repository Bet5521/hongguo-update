#!/usr/bin/env bash
# oom-fix.sh — 在本机运行，给目标机部署 ShortDramaCat 的 OOM 防护
#
# 运行:  SDC_HOST=<目标机IP> bash oom-fix.sh        # 交互输入密码
#        SDC_HOST=<目标机IP> SDC_SSH_PASS='xxx' bash oom-fix.sh  # 非交互
#        SDC_HOST=<目标机IP> SDC_WEB_PORT=9587 bash oom-fix.sh
#
# 部署内容:
#   1) systemd drop-in: MemoryHigh/MemoryMax 硬隔离，避免整机 OOM
#   2) shortdramacat-memguard.sh + 每 3 分钟 timer：阈值自动重启回收
#   3) sysctl 调优：让 zram 换出更早介入
#   4) 仅在内存已高时重启止血；低内存重跑只刷新配置、零中断
# 幂等：可重复运行；不改动主 unit 与安装脚本，重装/升级后防护仍保留。
set -Eeuo pipefail

HOST=${SDC_HOST:-}
SSH_USER=${SDC_SSH_USER:-root}
SSH_PORT=${SDC_SSH_PORT:-22}
WEB_PORT=${SDC_WEB_PORT:-9587}
SELF_DIR=$(cd "$(dirname "$0")" && pwd)
GUARD="$SELF_DIR/shortdramacat-memguard.sh"
WORK=''

log()  { printf '[%s] %s\n' "$(date '+%F %T')" "$*"; }
die()  { printf '[%s] ERROR: %s\n' "$(date '+%F %T')" "$*" >&2; exit 1; }
need_cmd() { command -v "$1" >/dev/null 2>&1 || die "本机缺少命令: $1"; }

cleanup() {
  if [ -n "$WORK" ] && [ -d "$WORK" ]; then
    [ -f "$WORK/askpass.sh" ] && printf '%s\n' '#!/bin/sh' 'exit 0' > "$WORK/askpass.sh"
    rm -rf "$WORK"
  fi
  unset SDC_SSH_PASS SSH_ASKPASS SSH_ASKPASS_REQUIRE DISPLAY 2>/dev/null || true
}
trap cleanup EXIT INT TERM

[ -n "$HOST" ] || die '请用 SDC_HOST=<主机> 指定目标机'
[ -f "$GUARD" ] || die "缺少守护脚本: $GUARD"
bash -n "$GUARD" || die '守护脚本语法检查失败'
for c in ssh scp curl; do need_cmd "$c"; done

if [ -z "${SDC_SSH_PASS:-}" ]; then
  read -rsp "请输入 $SSH_USER@$HOST 的 SSH 密码（不回显）: " SDC_SSH_PASS
  echo
fi
[ -n "$SDC_SSH_PASS" ] || die '密码不能为空'
export SDC_SSH_PASS

if [ -d /d/buddy ]; then BASE_DIR=/d/buddy; else BASE_DIR=${TMPDIR:-/tmp}; fi
WORK="$BASE_DIR/.sdc-oom-$$"
mkdir -p "$WORK" || die "无法创建工作目录 $WORK"
cat > "$WORK/askpass.sh" <<'ASK'
#!/bin/sh
printf '%s\n' "$SDC_SSH_PASS"
ASK
chmod 0700 "$WORK/askpass.sh"
export SSH_ASKPASS="$WORK/askpass.sh" SSH_ASKPASS_REQUIRE=force DISPLAY=:0

SSH_OPTS=(-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null
          -o NumberOfPasswordPrompts=1 -o ConnectTimeout=12 -o LogLevel=ERROR
          -p "$SSH_PORT")
SCP_OPTS=(-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null
          -o NumberOfPasswordPrompts=1 -o ConnectTimeout=12 -o LogLevel=ERROR
          -P "$SSH_PORT")
rssh() { ssh "${SSH_OPTS[@]}" "$SSH_USER@$HOST" "$@"; }
rscp() { scp "${SCP_OPTS[@]}" "$@"; }

log "目标: $SSH_USER@$HOST:$SSH_PORT  服务端口 $WEB_PORT"
rssh 'mkdir -p /opt/shortdramacat' >/dev/null || die 'SSH 连接失败（密码/网络/sshd）'
log '上传内存守护脚本 ...'
rscp "$GUARD" "$SSH_USER@$HOST:/opt/shortdramacat/shortdramacat-memguard.sh" >/dev/null \
  || die '上传失败'

log '远端部署内存防护 ...'
rssh "bash -s -- $WEB_PORT" <<'REMOTE' || die '远端部署失败（详见上方输出）'
set -Eeuo pipefail
PORT=$1
D=/opt/shortdramacat
SVC=/etc/systemd/system/shortdramacat.service
log() { printf '[remote] %s\n' "$*"; }
die() { printf '[remote] ERROR: %s\n' "$*" >&2; exit 1; }

[ "$(id -u)" -eq 0 ] || die '需要 root'
command -v flock >/dev/null || die '缺少 flock (util-linux)'
command -v ss >/dev/null || die '缺少 ss (iproute2)'
command -v curl >/dev/null || die '缺少 curl'
[ -f "$D/shortdramacat-memguard.sh" ] || die '守护脚本未上传'
bash -n "$D/shortdramacat-memguard.sh" || die '守护脚本语法检查失败'
chmod 0755 "$D/shortdramacat-memguard.sh"

# 1) drop-in：只加内存限制，不动主 unit，重装/升级不会冲掉
mkdir -p "$SVC.d"
cat > "$SVC.d/10-memory.conf" <<'CONF'
[Service]
# qemu + 闭源应用堆泄漏场景：先节流，再兜底杀本服务，保住 sshd 等系统进程
MemoryHigh=560M
MemoryMax=700M
OOMPolicy=stop
Restart=on-failure
RestartSec=5s
# 减少 glibc arena 数量并更积极归还堆顶（musl 目标下无效但无害）
Environment=MALLOC_ARENA_MAX=2
Environment=MALLOC_TRIM_THRESHOLD_=131072
CONF
chmod 0644 "$SVC.d/10-memory.conf"

# 2) 守护 service + timer
cat > /etc/systemd/system/shortdramacat-memguard.service <<'EOF'
[Unit]
Description=ShortDramaCat memory guard check
After=shortdramacat.service

[Service]
Type=oneshot
ExecStart=/opt/shortdramacat/shortdramacat-memguard.sh
TimeoutStartSec=90
StandardOutput=journal
StandardError=journal
EOF
cat > /etc/systemd/system/shortdramacat-memguard.timer <<'EOF'
[Unit]
Description=ShortDramaCat memory guard (every 3 minutes)

[Timer]
OnBootSec=2m
OnUnitInactiveSec=3m
AccuracySec=30s
Persistent=false
Unit=shortdramacat-memguard.service

[Install]
WantedBy=timers.target
EOF
chmod 0644 /etc/systemd/system/shortdramacat-memguard.{service,timer}

# 3) 让 zram 换出更早介入，避免内存骤降时来不及回收
cat > /etc/sysctl.d/99-shortdramacat-oom.conf <<'EOF'
vm.swappiness=100
vm.page-cluster=0
vm.watermark_scale_factor=100
vm.min_free_kbytes=16384
EOF
sysctl -p /etc/sysctl.d/99-shortdramacat-oom.conf >/dev/null \
  || log 'WARN: sysctl 应用失败（不影响其余防护）'

# 4) 仅在内存已高时重启止血；低内存时重跑只刷新配置，不中断播放
CUR_PID=$(systemctl show -p ExecMainPID --value shortdramacat.service 2>/dev/null || echo 0)
CUR=0
if [ -r "/proc/$CUR_PID/status" ]; then
  CUR=$(awk '/^VmRSS:/{print $2}' "/proc/$CUR_PID/status" || echo 0)
fi
systemctl daemon-reload
systemd-analyze verify "$SVC" \
  /etc/systemd/system/shortdramacat-memguard.service \
  /etc/systemd/system/shortdramacat-memguard.timer 2>&1 | head -10 || true
systemctl enable --now shortdramacat-memguard.timer >/dev/null
if [ "$CUR" -gt 350000 ]; then
  log "当前 rss=${CUR}kB，重启服务释放内存（约 3 秒中断）..."
  systemctl stop shortdramacat.service >/dev/null 2>&1 || true
  sleep 1
  systemctl start shortdramacat.service
else
  log "当前 rss=${CUR}kB 处于低位，仅刷新配置，不中断服务"
fi

OK=0
for _ in $(seq 1 20); do
  if [ "$(curl -fsS -m 2 "http://127.0.0.1:$PORT/api/ping" 2>/dev/null || true)" = 'ok' ] \
     && curl -fsS -m 3 -o /dev/null "http://127.0.0.1:$PORT/" 2>/dev/null; then
    OK=1; break
  fi
  sleep 1
done
[ "$OK" -eq 1 ] || die '服务健康检查失败；排查 journalctl -u shortdramacat -n 50'

PID=$(systemctl show -p ExecMainPID --value shortdramacat.service)
RSS=$(awk '/^VmRSS:/{print $2}' "/proc/$PID/status")
log "服务已恢复: pid=$PID rss=${RSS}kB"
grep -E 'MemAvailable|SwapFree' /proc/meminfo | head -2 || true
echo "  limits: $(systemctl show shortdramacat -p MemoryHigh --value) / $(systemctl show shortdramacat -p MemoryMax --value)"
echo "  guard:  $(systemctl is-active shortdramacat-memguard.timer) / $(systemctl is-enabled shortdramacat-memguard.timer)"
systemctl list-timers shortdramacat-memguard.timer --no-pager 2>/dev/null | head -2 || true
REMOTE

log '本机局域网验证 ...'
if curl -fsS -m 10 "http://$HOST:$WEB_PORT/api/ping" >/dev/null 2>&1; then
  log "OK: http://$HOST:$WEB_PORT  (api/ping 可达)"
else
  log "警告: 从本机访问不通，检查目标机防火墙"
fi

log '部署完成'
cat <<EOF

  防护层1  cgroup: MemoryHigh=560M / MemoryMax=700M（只杀本服务，不拖垮整机）
  防护层2  守护:   每 3 分钟检查 RSS；空闲>350MB 或 >560MB 强制重启回收
  防护层3  内核:   swappiness/watermark 调优，zram 提前介入
  查看:    journalctl -u shortdramacat-memguard -n 30
  手动回收: ssh $SSH_USER@$HOST '/opt/shortdramacat/shortdramacat-memguard.sh -f'
  停用:    systemctl disable --now shortdramacat-memguard.timer
EOF
