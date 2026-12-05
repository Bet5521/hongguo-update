#!/usr/bin/env bash
# install-shortdramabox.sh — install kiroswu/hongguo-shortdramabox (ShortDramaCat
# headless binary) on THIS Linux host.
#
#   sudo bash install-shortdramabox.sh [options]
#
# Selects the Gitee release asset from the host architecture (qemu for armv7l),
# installs a systemd service + memory guard, and configures 2-hour auto-update.
#
# Options:
#   --port N          web port (default 9587)
#   --version TAG     install a specific Gitee tag, e.g. v0.9.9
#   --no-timer        do not enable the 2-hour update timer
#   --no-guard        do not install the memory guard timer
#   --force           force reinstall of the current release
#   --dry-run         print the resolved plan without changing anything
#   -h, --help        usage
set -Eeuo pipefail

SELF_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck disable=SC1091
. "$SELF_DIR/lib/common.sh"

BIN_DIR=/opt/shortdramacat
LINK=$BIN_DIR/shortdramacat
BIN=/usr/local/sbin
SERVICE=shortdramacat.service
UPDATER_NAME=shortdramacat-update
PORT=9587
WANT=''
WITH_TIMER=1
WITH_GUARD=1
FORCE=0
DRY_RUN=0
WORK=''

while [ $# -gt 0 ]; do
  case "$1" in
    --port)     PORT=${2:-}; shift 2 ;;
    --version)  WANT=${2:-}; shift 2 ;;
    --no-timer) WITH_TIMER=0; shift ;;
    --no-guard) WITH_GUARD=0; shift ;;
    --force)    FORCE=1; shift ;;
    --dry-run)  DRY_RUN=1; shift ;;
    -h|--help)  sed -n '2,19p' "$0"; exit 0 ;;
    *) hdie "未知参数: $1（用 -h 查看用法）" ;;
  esac
done
[[ "$PORT" =~ ^[0-9]+$ ]] && [ "$PORT" -ge 1 ] && [ "$PORT" -le 65535 ] || hdie "端口不合法: $PORT"

cleanup() { if [ -n "$WORK" ] && [ -d "$WORK" ]; then rm -rf "$WORK"; fi; return 0; }
trap cleanup EXIT INT TERM

hroot
for c in curl python3 systemctl flock; do hneed "$c"; done
[ -f "$SELF_DIR/shortdramacat-update.sh" ] || hdie '缺少 shortdramacat-update.sh'
[ -f "$SELF_DIR/../shortdramacat/shortdramacat-memguard.sh" ] || hdie '缺少内存守护脚本'
bash -n "$SELF_DIR/shortdramacat-update.sh" || hdie '更新脚本语法检查失败'
bash -n "$SELF_DIR/../shortdramacat/shortdramacat-memguard.sh" || hdie '内存守护脚本语法检查失败'

detect_platform
detect_memory

case "$HG_ARCH" in
  x86_64)  ASSET_KEY=x86_64-linux; ELF_MACHINE=62;  NEED_QEMU=0; ARCH_DESC='x86_64 原生' ;;
  aarch64) ASSET_KEY=aarch64-linux; ELF_MACHINE=183; NEED_QEMU=0; ARCH_DESC='AArch64 原生' ;;
  armv7l)  ASSET_KEY=aarch64-linux; ELF_MACHINE=183; NEED_QEMU=1; ARCH_DESC='armv7l + qemu-aarch64-static' ;;
esac
QEMU_PREFIX=''
[ "$NEED_QEMU" -eq 1 ] && QEMU_PREFIX=/usr/bin/qemu-aarch64-static

if [ "$DRY_RUN" -eq 1 ]; then
  cat <<EOF
[dry-run] 目标: $BIN_DIR
  主机       : $HG_OS_ID $HG_OS_VER / $HG_ARCH / ${HG_BITS}bit
  内存档位   : $HG_PROFILE -> MemoryHigh=$HG_APP_HIGH MemoryMax=$HG_APP_MAX
               软/硬回收阈值: $((HG_SDC_SOFT_KB / 1024))M / $((HG_SDC_HARD_KB / 1024))M
  发行附件   : ShortDramaCat-*-${ASSET_KEY} / ${WANT:-latest}
  执行方式   : $ARCH_DESC
  自动更新   : $( [ "$WITH_TIMER" -eq 1 ] && echo '每 2 小时（滚动）' || echo '不启用' )
  内存守护   : $( [ "$WITH_GUARD" -eq 1 ] && echo '每 3 分钟检查 RSS' || echo '不启用' )
EOF
  exit 0
fi

# --- resolve release on Gitee ----------------------------------------------
API='https://gitee.com/api/v5/repos/kiroswu/hongguo-shortdramabox/releases/latest'
[ -n "$WANT" ] && API='https://gitee.com/api/v5/repos/kiroswu/hongguo-shortdramabox/releases?per_page=100'
META=$(curl -fsSL --max-time 40 "$API") || hdie '查询 Gitee releases 失败'
read -r TAG URL ASSET <<<"$(printf '%s' "$META" | python3 - "$WANT" "$ASSET_KEY" <<'PY'
import json, sys
want, key = sys.argv[1], sys.argv[2]
d = json.load(sys.stdin)
rels = [d] if isinstance(d, dict) else d
if want:
    rels = [r for r in rels if r.get('tag_name') == want]
    if not rels: sys.exit('未找到版本 ' + want)
r = rels[0]
a = [x for x in (r.get('assets') or [])
     if 'dramacat' in x.get('name', '').lower() and key in x.get('name', '').lower()]
if not a: sys.exit('该版本无 ShortDramaCat ' + key + ' 附件')
x = a[0]
print(r['tag_name'], x.get('browser_download_url') or x.get('download_url') or '', x['name'])
PY
)"
[ -n "${TAG:-}" ] && [ -n "${URL:-}" ] && [ -n "${ASSET:-}" ] || hdie '发行版元数据不完整'
hlog "目标版本: $TAG / $ASSET / $ARCH_DESC"

WORK=$(mktemp -d /tmp/hgsdc-install.XXXXXX)
hdownload "$URL" "$WORK/$ASSET" 900
python3 - "$WORK/$ASSET" "$ELF_MACHINE" <<'PY' || hdie 'ELF 校验失败（架构不匹配或下载到了错误页）'
import os, struct, sys
p, want = sys.argv[1], int(sys.argv[2])
d = open(p, 'rb').read(20)
assert len(d) == 20 and d[:4] == b'\x7fELF', '不是 ELF'
assert d[4] == 2, '不是 64 位 ELF'
m = struct.unpack_from('<H', d, 18)[0]
assert m == want, '架构不匹配: 0x%X != 0x%X' % (m, want)
assert os.path.getsize(p) > 1_000_000, '文件异常小'
print('  ELF64 machine 0x%X / %d bytes OK' % (m, os.path.getsize(p)))
PY

# --- qemu prerequisite -----------------------------------------------------
if [ "$NEED_QEMU" -eq 1 ]; then
  hneed apt-get
  if [ ! -x "$QEMU_PREFIX" ]; then
    hlog '安装 qemu-user-static ...'
    DEBIAN_FRONTEND=noninteractive apt-get update -qq >/dev/null 2>&1 || true
    DEBIAN_FRONTEND=noninteractive apt-get install -y -qq qemu-user-static >/dev/null 2>&1 \
      || hdie 'qemu-user-static 安装失败'
  fi
  [ -x "$QEMU_PREFIX" ] || hdie 'qemu-aarch64-static 仍不可用'
  mkdir -p /etc/binfmt.d
  printf '%s\n' ':qemu-aarch64:M::\x7fELF\x02\x01\x01\x00\x00\x00\x00\x00\x00\x00\x00\x00\x02\x00\xb7\x00:\xff\xff\xff\xff\xff\xff\xff\x00\xff\xff\xff\xff\xff\xff\xff\xff\xfe\xff\xff\xff:/usr/bin/qemu-aarch64-static:F' \
    > /etc/binfmt.d/qemu-aarch64.conf
  chmod 0644 /etc/binfmt.d/qemu-aarch64.conf
  if [ -d /proc/sys/fs/binfmt_misc ] && [ ! -f /proc/sys/fs/binfmt_misc/qemu-aarch64 ]; then
    printf '%s\n' "$(cat /etc/binfmt.d/qemu-aarch64.conf)" > /proc/sys/fs/binfmt_misc/register || true
  fi
  systemctl restart systemd-binfmt >/dev/null 2>&1 || true
fi

# --- binary + fixed entry symlink ------------------------------------------
OLD=$(readlink "$LINK" 2>/dev/null || true)
mkdir -p "$BIN_DIR"
mv -f "$WORK/$ASSET" "$BIN_DIR/$ASSET"
chmod 0755 "$BIN_DIR/$ASSET"
ln -sfn "$ASSET" "$LINK"
${QEMU_PREFIX:+$QEMU_PREFIX }"$BIN_DIR/$ASSET" --version >/dev/null 2>&1 \
  || hwarn '二进制试跑失败（继续安装，健康检查会复核）'

cat > "/etc/systemd/system/$SERVICE" <<EOF
[Unit]
Description=ShortDramaCat $TAG headless service ($ARCH_DESC)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=root
WorkingDirectory=$BIN_DIR
ExecStart=${QEMU_PREFIX:+$QEMU_PREFIX }$LINK --foreground --port $PORT --bind 0.0.0.0
Restart=on-failure
RestartSec=5s
StandardOutput=journal
StandardError=journal
SyslogIdentifier=shortdramacat

[Install]
WantedBy=multi-user.target
EOF
chmod 0644 "/etc/systemd/system/$SERVICE"
hneed sysctl
hmemory_dropin "$SERVICE" sdc
hsysctl_oom

# --- updater + rolling 2-hour timer ----------------------------------------
install -m 0755 "$SELF_DIR/shortdramacat-update.sh" "$BIN/shortdramacat-update.sh"
CONF=/etc/shortdramacat-update.conf
cat > "$CONF" <<EOF
BIN_DIR=$BIN_DIR
SERVICE=$SERVICE
UNIT=/etc/systemd/system/$SERVICE
PORT=$PORT
ASSET_KEY=$ASSET_KEY
ELF_MACHINE=$ELF_MACHINE
QEMU_PREFIX='$QEMU_PREFIX'
KEEP=3
EOF
chmod 0644 "$CONF"
hinstall_oneshot "$UPDATER_NAME" "$BIN/shortdramacat-update.sh" 1800
hinstall_timer "$UPDATER_NAME" "$SERVICE" 2h

# --- memory guard ----------------------------------------------------------
if [ "$WITH_GUARD" -eq 1 ]; then
  install -m 0755 "$SELF_DIR/../shortdramacat/shortdramacat-memguard.sh" "$BIN_DIR/shortdramacat-memguard.sh"
  cat > /etc/systemd/system/shortdramacat-memguard.service <<EOF
[Unit]
Description=ShortDramaCat memory guard check
After=$SERVICE

[Service]
Type=oneshot
Environment=SDC_PORT=$PORT
Environment=SDC_SOFT_KB=$HG_SDC_SOFT_KB
Environment=SDC_HARD_KB=$HG_SDC_HARD_KB
ExecStart=$BIN_DIR/shortdramacat-memguard.sh
TimeoutStartSec=90
StandardOutput=journal
StandardError=journal
EOF
  chmod 0644 /etc/systemd/system/shortdramacat-memguard.service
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
  chmod 0644 /etc/systemd/system/shortdramacat-memguard.timer
fi

systemctl daemon-reload
systemctl enable "$SERVICE" >/dev/null
systemctl restart "$SERVICE"
[ "$WITH_TIMER" -eq 1 ] && { systemctl enable "$UPDATER_NAME.timer" >/dev/null; systemctl restart "$UPDATER_NAME.timer"; } \
  || systemctl disable --now "$UPDATER_NAME.timer" >/dev/null 2>&1 || true
if [ "$WITH_GUARD" -eq 1 ]; then
  systemctl enable shortdramacat-memguard.timer >/dev/null
  systemctl restart shortdramacat-memguard.timer
else
  systemctl disable --now shortdramacat-memguard.timer >/dev/null 2>&1 || true
fi

if ! hhealthy "http://127.0.0.1:$PORT/api/ping" 20; then
  hlog '健康检查失败，回滚入口'
  systemctl stop "$SERVICE" >/dev/null 2>&1 || true
  [ -n "$OLD" ] && [ -f "$BIN_DIR/$OLD" ] && ln -sfn "$OLD" "$LINK"
  systemctl start "$SERVICE" >/dev/null 2>&1 || true
  hdie "服务未通过 /api/ping，排查: journalctl -u $SERVICE -n 50"
fi

hsummary \
  "上游      : kiroswu/hongguo-shortdramabox $TAG" \
  "安装入口  : $LINK -> $ASSET" \
  "执行方式  : $ARCH_DESC" \
  "服务      : $SERVICE ($(systemctl is-active "$SERVICE"))" \
  "内存限制  : $HG_APP_HIGH / $HG_APP_MAX；回收 $((HG_SDC_SOFT_KB / 1024))M / $((HG_SDC_HARD_KB / 1024))M" \
  "自动更新  : $([ "$WITH_TIMER" -eq 1 ] && echo "$UPDATER_NAME.timer（每 2 小时）" || echo '未启用')" \
  "访问      : http://<主机IP>:$PORT/" \
  "立即更新  : systemctl start $UPDATER_NAME.service"
