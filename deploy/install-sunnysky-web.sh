#!/usr/bin/env bash
# install-sunnysky-web.sh — install sunnysky123/hongguo-web on THIS Linux host.
#
#   sudo bash install-sunnysky-web.sh [options]
#
# Picks the platform bundle from uname/glibc, deploys it as a systemd service,
# applies a memory profile sized to the host, and installs a 2-hour updater.
# The fork's player settings (default quality / playback speed) are injected
# into every version directory and verified before the entry symlink is moved.
#
# Options:
#   --port N          listen port (default 8000)
#   --bind ADDR       BIND_HOST (default 0.0.0.0; set ADMIN_TOKEN automatically)
#   --version TAG     install a specific release tag, e.g. v1.4.0
#   --node24          force the glibc-2.27-compatible Node 24 bundle
#   --allow-qemu      allow armv7l to run the ARM64 bundle via qemu-user-static
#   --no-timer        do not enable the 2-hour update timer
#   --force           reinstall even when the version is already deployed
#   --dry-run         print the resolved plan without contacting the host's services
#   -h, --help        usage
set -Eeuo pipefail

SELF_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck disable=SC1091
. "$SELF_DIR/lib/common.sh"

BASE=/opt/hongguo-web-sunnysky
DATA_DIR=/var/lib/hongguo-web-sunnysky
DATA=$DATA_DIR
# shellcheck disable=SC1091
. "$SELF_DIR/lib/fork-guard.sh"
BIN=/usr/local/sbin
REPO=sunnysky123/hongguo-web
USER_NAME=hongguo-sk
SERVICE=hongguo-web-sunnysky.service
UPDATER_NAME=hongguo-web-sunnysky-update
PORT=8000
BIND=0.0.0.0
WANT_VER=''
NODE24=0
ALLOW_QEMU=0
WITH_TIMER=1
FORCE=0
DRY_RUN=0
WORK=''

while [ $# -gt 0 ]; do
  case "$1" in
    --port)       PORT=${2:-}; shift 2 ;;
    --bind)       BIND=${2:-}; shift 2 ;;
    --version)    WANT_VER=${2:-}; shift 2 ;;
    --node24)     NODE24=1; shift ;;
    --allow-qemu) ALLOW_QEMU=1; shift ;;
    --no-timer)   WITH_TIMER=0; shift ;;
    --force)      FORCE=1; shift ;;
    --dry-run)    DRY_RUN=1; shift ;;
    -h|--help)    sed -n '2,19p' "$0"; exit 0 ;;
    *) hdie "未知参数: $1（用 -h 查看用法）" ;;
  esac
done
[[ "$PORT" =~ ^[0-9]+$ ]] && [ "$PORT" -ge 1 ] && [ "$PORT" -le 65535 ] \
  || hdie "端口不合法: $PORT"

cleanup() { if [ -n "$WORK" ] && [ -d "$WORK" ]; then rm -rf "$WORK"; fi; return 0; }
trap cleanup EXIT INT TERM

hroot
hneed curl
hneed python3
hneed unzip
hneed tar
hneed systemctl
[ -f "$SELF_DIR/sunnysky-web-update.sh" ] || hdie "缺少 $SELF_DIR/sunnysky-web-update.sh"
bash -n "$SELF_DIR/sunnysky-web-update.sh" || hdie '更新脚本语法检查失败'

detect_platform
detect_memory

# --- asset selection -------------------------------------------------------
QEMU_PREFIX=''
case "$HG_ARCH" in
  x86_64)
    ASSET_SUFFIX=Linux-x64.zip
    [ "$HG_GLIBC_OLD" -eq 1 ] && ASSET_SUFFIX=Linux-x64-node24.zip
    ;;
  aarch64)
    ASSET_SUFFIX=Linux-arm.zip
    [ "$HG_GLIBC_OLD" -eq 1 ] && ASSET_SUFFIX=Linux-arm-node24.zip
    ;;
  armv7l)
    [ "$ALLOW_QEMU" -eq 1 ] || hdie 'armv7l 无原生发行包；请改用 --allow-qemu（ARM64 包 + qemu）或改部署 kid941005 源码版'
    ASSET_SUFFIX=Linux-arm-node24.zip
    QEMU_PREFIX='/usr/bin/qemu-aarch64-static'
    ;;
esac
if [ "$NODE24" -eq 1 ] && [[ "$ASSET_SUFFIX" != *-node24.zip ]]; then
  ASSET_SUFFIX="${ASSET_SUFFIX%.zip}-node24.zip"
fi
hlog "发行包: $ASSET_SUFFIX${QEMU_PREFIX:+ (qemu: $QEMU_PREFIX)}"

if [ "$DRY_RUN" -eq 1 ]; then
  cat <<EOF
[dry-run] 目标: $BASE
  主机       : $HG_OS_ID $HG_OS_VER / $HG_ARCH / ${HG_BITS}bit / glibc $HG_GLIBC
  内存档位   : $HG_PROFILE -> MemoryHigh=$HG_APP_HIGH MemoryMax=$HG_APP_MAX
  发行包     : $REPO / ${WANT_VER:-latest} / $ASSET_SUFFIX
  播放器设置 : 保护 web/ 三文件，补丁源 $FORK_REPO@$FORK_REF（更新不覆盖）
  端口/监听  : $PORT / $BIND
  自动更新   : $( [ "$WITH_TIMER" -eq 1 ] && echo '每 2 小时（滚动）' || echo '不启用' )
  执行方式   : ${QEMU_PREFIX:-原生}
EOF
  exit 0
fi

# --- resolve release -------------------------------------------------------
API="https://api.github.com/repos/$REPO/releases/latest"
[ -n "$WANT_VER" ] && API="https://api.github.com/repos/$REPO/releases/tags/${WANT_VER#v}"
if ! META=$(curl -fsSL --max-time 40 --retry 2 --retry-delay 3 \
      -H 'Accept: application/vnd.github+json' -H 'User-Agent: hongguo-deploy/1.0' "$API"); then
  hdie "查询 GitHub release 失败: $API"
fi
read -r TAG URL ASSET <<<"$(printf '%s' "$META" | python3 - "$ASSET_SUFFIX" <<'PY'
import json, sys
suffix = sys.argv[1]
d = json.load(sys.stdin)
tag = d.get('tag_name', '')
a = [x for x in (d.get('assets') or []) if x.get('name', '').endswith(suffix)]
if not tag or not a:
    sys.exit('该版本没有匹配 ' + suffix + ' 的发行包')
print(tag, a[0].get('browser_download_url', ''), a[0]['name'])
PY
)"
hlog "目标版本: $TAG / $ASSET"
WORK=$(mktemp -d /tmp/hgsk-install.XXXXXX)
hdownload "$URL" "$WORK/src.zip" 1200
hzip_extract "$WORK/src.zip" "$WORK/src"
for want in web/index.html server/src/main.js; do
  [ -f "$WORK/src/$want" ] || hdie "发行包缺少 $want"
done
NODE_BIN="$WORK/src/node/bin/node"
[ -x "$NODE_BIN" ] || NODE_BIN="$WORK/src/node/node"
[ -x "$NODE_BIN" ] || hdie '发行包缺少可执行的 node 运行时'

# --- install versioned tree ------------------------------------------------
mkdir -p "$BASE/versions" "$DATA/userdata" "$FORK_PATCH_DIR/web"
TARGET="$BASE/versions/$TAG"
if [ -d "$TARGET" ] && [ "$FORCE" -eq 0 ]; then
  hlog "已存在 $TARGET，复用并重新注入播放器设置补丁"
else
  rm -rf "$TARGET"
  mkdir -p "$TARGET"
  cp -a "$WORK/src/." "$TARGET/"
  hlog "已部署 $TARGET（上游发行包）"
fi
# 上游发行包的 web/ 是原版，不含 fork 的播放器设置。必须在切换入口软链
# 之前把补丁注入新版本目录；失败即中止，线上服务完全不受影响。
if ! hg_fork_guard_apply "$TARGET" "$BASE/current"; then
  hdie '播放器设置补丁注入失败；为保护设置功能已中止安装（线上入口未切换）'
fi
PERSIST="$DATA/userdata"
mkdir -p "$PERSIST/download" "$PERSIST/stream-cache" "$PERSIST/config"
[ -f "$PERSIST/config/apikeys.json" ] || : > "$PERSIST/config/apikeys.json"
ln -sfn "$PERSIST/config/apikeys.json" "$TARGET/server/config/apikeys.json"
ln -sfn "$PERSIST/stream-cache" "$TARGET/server/stream-cache"
ln -sfn "$PERSIST/download" "$TARGET/download"
id -u "$USER_NAME" >/dev/null 2>&1 \
  || useradd --system --no-create-home --shell /usr/sbin/nologin "$USER_NAME"
chown -R "$USER_NAME:$USER_NAME" "$PERSIST" 2>/dev/null \
  || hwarn "无法 chown $PERSIST，请检查目录权限"

switch_link() {
  ln -sfn "$1" "$BASE/.current.new"
  mv -f "$BASE/.current.new" "$BASE/current"
}
OLD=$(readlink -f "$BASE/current" 2>/dev/null || true)
switch_link "$TARGET"

if [ -n "$QEMU_PREFIX" ]; then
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
  systemctl restart systemd-binfmt >/dev/null 2>&1 || true
fi

# --- service + environment -------------------------------------------------
ENV_FILE=/etc/hongguo-sunnysky.env
TOKEN=''
[ -f "$ENV_FILE" ] && TOKEN=$(sed -n 's/^ADMIN_TOKEN=//p' "$ENV_FILE" | head -1)
[ -n "$TOKEN" ] || TOKEN=$(python3 -c 'import secrets; print(secrets.token_hex(32))')
cat > "$ENV_FILE" <<EOF
PORT=$PORT
BIND_HOST=$BIND
HG_OPEN_BROWSER=0
ADMIN_TOKEN=$TOKEN
HG_MEM_CACHE_MAX_MB=$HG_CACHE_MB
HG_IMG_CACHE_MAX_MB=$HG_IMG_CACHE_MB
HONGGUO_CACHE_MAX_FILES=$HG_CACHE_FILES
HONGGUO_DOWNLOAD_CONCURRENCY=$HG_DOWNLOAD_CONCURRENCY
EOF
chmod 0600 "$ENV_FILE"
[ "$BIND" = 0.0.0.0 ] && hwarn "已对外监听 0.0.0.0:$PORT，管理令牌: $TOKEN"

cat > "/etc/systemd/system/$SERVICE" <<EOF
[Unit]
Description=sunnysky123 hongguo-web ($TAG, $HG_ARCH)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=$USER_NAME
WorkingDirectory=$BASE/current
EnvironmentFile=$ENV_FILE
ExecStart=${QEMU_PREFIX:+$QEMU_PREFIX }$BASE/current/node/bin/node $BASE/current/server/src/main.js
Restart=on-failure
RestartSec=5s
StandardOutput=journal
StandardError=journal
SyslogIdentifier=hongguo-web-sunnysky

[Install]
WantedBy=multi-user.target
EOF
chmod 0644 "/etc/systemd/system/$SERVICE"
hneed sysctl
hmemory_dropin "$SERVICE" node
hsysctl_oom

# --- updater + 2-hour timer ------------------------------------------------
install -m 0755 "$SELF_DIR/sunnysky-web-update.sh" "$BIN/hongguo-sunnysky-update.sh"
# 更新器运行时依赖同一份保护库；放在版本目录之外，更新时不会被清理。
mkdir -p /usr/local/lib
install -m 0644 "$SELF_DIR/lib/fork-guard.sh" /usr/local/lib/hongguo-fork-guard.sh
CONF=/etc/hongguo-sunnysky-update.conf
if [ ! -f "$CONF" ]; then
  cat > "$CONF" <<EOF
BASE_DIR=$BASE
SERVICE=$SERVICE
DATA_DIR=$DATA
PORT=$PORT
ASSET_SUFFIX=$ASSET_SUFFIX
REPO=$REPO
KEEP=3
CURL_MAX_TIME=1200
# fork 播放器设置保护（见 deploy/lib/fork-guard.sh）
FORK_REPO=Bet5521/hongguo-web
FORK_REF=v1.4.7
FORK_PATCH_DIR=$DATA/fork-patch
FORK_PATCH_OFFLINE=0
FORK_PATCH_STRICT=1
FORK_PATCH_REFRESH=0
EOF
  chmod 0644 "$CONF"
else
  hlog "保留已有配置: $CONF"
fi
hinstall_oneshot "$UPDATER_NAME" "$BIN/hongguo-sunnysky-update.sh" 2400
hinstall_timer "$UPDATER_NAME" "$SERVICE.service" 2h

systemctl daemon-reload
systemctl enable "$SERVICE" >/dev/null
systemctl restart "$SERVICE"
if [ "$WITH_TIMER" -eq 1 ]; then
  systemctl enable "$UPDATER_NAME.timer" >/dev/null
  systemctl restart "$UPDATER_NAME.timer"
else
  systemctl disable --now "$UPDATER_NAME.timer" >/dev/null 2>&1 || true
fi

rollback_entry() {
  hlog '回滚入口软链'
  systemctl stop "$SERVICE" >/dev/null 2>&1 || true
  [ -n "$OLD" ] && [ -d "$OLD" ] && switch_link "$OLD" || true
  systemctl start "$SERVICE" >/dev/null 2>&1 || true
}

if ! hhealthy "http://127.0.0.1:$PORT/health" 30; then
  hlog '健康检查失败，回滚入口'
  rollback_entry
  hdie "服务未通过 /health，排查: journalctl -u $SERVICE -n 50"
fi
# 切换后再校验一次：确保线上入口里的播放器设置确实还在
if ! hg_fork_guard_verify "$BASE/current"; then
  hlog '播放器设置校验失败，回滚入口'
  rollback_entry
  hdie '线上版本缺少播放器设置（web/ 三文件），已回滚；请检查 fork 补丁缓存'
fi

hsummary \
  "上游      : $REPO $TAG" \
  "安装目录  : $BASE/current -> $TARGET" \
  "播放器设置: 已保护（web 三文件来自 $FORK_REPO@$FORK_REF，更新不覆盖）" \
  "用户数据  : $PERSIST（更新不会覆盖）" \
  "服务      : $SERVICE ($(systemctl is-active "$SERVICE"))" \
  "内存限制  : $HG_APP_HIGH / $HG_APP_MAX，node heap ${HG_NODE_HEAP_MB}M" \
  "自动更新  : $([ "$WITH_TIMER" -eq 1 ] && echo "$UPDATER_NAME.timer（每 2 小时）" || echo '未启用')" \
  "访问      : http://<主机IP>:$PORT/" \
  "立即更新  : systemctl start $UPDATER_NAME.service"
