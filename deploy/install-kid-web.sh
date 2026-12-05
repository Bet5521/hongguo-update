#!/usr/bin/env bash
# install-kid-web.sh — install kid941005/hongguo-web from source on THIS host.
#
#   sudo bash install-kid-web.sh [options]
#
# Creates the bare-metal systemd deployment under /opt/hongguo-web (the layout
# expected by the repository's hongguo-auto-update.sh), bootstraps a matching
# Node 22 runtime if the host has none, applies a memory profile, and installs
# the 2-hour updater.
#
# Options:
#   --port N          listen port (default 8787)
#   --bind ADDR       HOST (default 0.0.0.0)
#   --version TAG     install a specific release tag, e.g. v0.14.33
#   --track main      track main branch commits instead of release tags
#   --no-timer        do not enable the 2-hour update timer
#   --force           force reinstall / overwrite the current deployment
#   --dry-run         print the resolved plan without changing anything
#   -h, --help        usage
set -Eeuo pipefail

SELF_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck disable=SC1091
. "$SELF_DIR/lib/common.sh"

APP=/opt/hongguo-web
DATA=$APP/data
BIN=/usr/local/sbin
REPO=kid941005/hongguo-web
SERVICE=hongguo-web.service
USER_NAME=hongguo
PORT=8787
BIND=0.0.0.0
WANT_VER=''
TRACK=release
WITH_TIMER=1
FORCE=0
DRY_RUN=0
WORK=''
NODE_BIN=''
NODE_DIR=''

while [ $# -gt 0 ]; do
  case "$1" in
    --port)     PORT=${2:-}; shift 2 ;;
    --bind)     BIND=${2:-}; shift 2 ;;
    --version)  WANT_VER=${2:-}; shift 2 ;;
    --track)    TRACK=${2:-}; shift 2 ;;
    --no-timer) WITH_TIMER=0; shift ;;
    --force)    FORCE=1; shift ;;
    --dry-run)  DRY_RUN=1; shift ;;
    -h|--help)  sed -n '2,21p' "$0"; exit 0 ;;
    *) hdie "未知参数: $1（用 -h 查看用法）" ;;
  esac
done
[[ "$PORT" =~ ^[0-9]+$ ]] && [ "$PORT" -ge 1 ] && [ "$PORT" -le 65535 ] || hdie "端口不合法: $PORT"
case "$TRACK" in release|main) ;; *) hdie '--track 只能是 release 或 main' ;; esac

cleanup() { if [ -n "$WORK" ] && [ -d "$WORK" ]; then rm -rf "$WORK"; fi; return 0; }
trap cleanup EXIT INT TERM

hroot
for c in curl python3 tar systemctl flock; do hneed "$c"; done
[ -f "$SELF_DIR/../hongguo-auto-update.sh" ] || hdie '缺少仓库根目录的 hongguo-auto-update.sh'

detect_platform
detect_memory

if [ "$DRY_RUN" -eq 1 ]; then
  cat <<EOF
[dry-run] 目标: $APP
  主机       : $HG_OS_ID $HG_OS_VER / $HG_ARCH / ${HG_BITS}bit
  内存档位   : $HG_PROFILE -> MemoryHigh=$HG_APP_HIGH MemoryMax=$HG_APP_MAX node-heap=${HG_NODE_HEAP_MB}M
  源码       : $REPO / ${WANT_VER:-latest} / track=$TRACK
  端口/监听  : $PORT / $BIND
  自动更新   : $( [ "$WITH_TIMER" -eq 1 ] && echo '每 2 小时（滚动）' || echo '不启用' )
EOF
  exit 0
fi

# --- Node runtime: system >= 22.13, otherwise download an official binary ---
need_node_version=22130
sys_node=$(command -v node || true)
if [ -n "$sys_node" ]; then
  nv=$("$sys_node" -v 2>/dev/null | sed 's/^v//')
  nv_major=${nv%%.*}
  nv_rest=${nv#*.}; nv_minor=${nv_rest%%.*}
  if [ "$nv_major" -gt 22 ] || { [ "$nv_major" -eq 22 ] && [ "$nv_minor" -ge 13 ]; }; then
    NODE_BIN=$sys_node
    hlog "使用系统 Node: $($NODE_BIN -v)"
  else
    hlog "系统 Node $nv 过旧（需 22.13+），改用独立运行时"
  fi
fi
if [ -z "$NODE_BIN" ]; then
  case "$HG_ARCH" in
    x86_64) NODE_ARCH=x64 ;;
    aarch64) NODE_ARCH=arm64 ;;
    armv7l) NODE_ARCH=armv7l ;;
  esac
  INDEX=$(curl -fsSL --max-time 40 'https://nodejs.org/dist/index.json') \
    || hdie '无法获取 nodejs.org 版本索引'
  VER=$(printf '%s' "$INDEX" | python3 -c '
import json,sys
vs=[v["version"] for v in json.load(sys.stdin) if v.get("version","").startswith("v22.")]
if not vs: sys.exit("nodejs.org 无 v22 版本")
key=lambda s: tuple(int(x) for x in s[1:].split(".")[:3])
print(sorted(vs,key=key)[-1])')
  hlog "下载 Node 运行时: $VER / linux-$NODE_ARCH"
  WORK=$(mktemp -d /tmp/hgkid-install.XXXXXX)
  NODE_DIR=/opt/hongguo-web-runtime
  mkdir -p "$NODE_DIR"
  base="node-$VER-linux-$NODE_ARCH"
  if curl -fsSI --max-time 20 "https://nodejs.org/dist/$VER/$base.tar.xz" >/dev/null 2>&1; then
    hdownload "https://nodejs.org/dist/$VER/$base.tar.xz" "$WORK/node.tar.xz" 900
    tar -xJf "$WORK/node.tar.xz" -C "$NODE_DIR"
  else
    hdownload "https://nodejs.org/dist/$VER/$base.tar.gz" "$WORK/node.tar.gz" 900
    tar -xzf "$WORK/node.tar.gz" -C "$NODE_DIR"
  fi
  NODE_BIN="$NODE_DIR/$base/bin/node"
  [ -x "$NODE_BIN" ] || hdie 'Node 运行时解压后未找到 bin/node'
  ln -sfn "$NODE_BIN" "$NODE_DIR/node"
  npm_link="$NODE_DIR/$base/bin/npm"
  [ -e "$npm_link" ] && ln -sfn "$npm_link" "$NODE_DIR/npm"
  hlog "Node 运行时: $($NODE_BIN -v) -> $NODE_BIN"
fi

# --- resolve source release ------------------------------------------------
API="https://api.github.com/repos/$REPO/releases/latest"
[ -n "$WANT_VER" ] && API="https://api.github.com/repos/$REPO/releases/tags/${WANT_VER#v}"
if ! META=$(curl -fsSL --max-time 40 --retry 2 --retry-delay 3 \
      -H 'Accept: application/vnd.github+json' -H 'User-Agent: hongguo-deploy/1.0' "$API"); then
  hdie "查询 release 失败: $API"
fi
read -r TAG SRC_URL <<<"$(printf '%s' "$META" | python3 -c '
import json,sys
d=json.load(sys.stdin)
print(d.get("tag_name",""), d.get("tarball_url",""))')"
[ -n "$TAG" ] && [ -n "$SRC_URL" ] || hdie 'release 元数据缺少 tag_name/tarball_url'
hlog "目标版本: $TAG"

[ -n "$WORK" ] || WORK=$(mktemp -d /tmp/hgkid-install.XXXXXX)
STAGE="$WORK/src"
mkdir -p "$STAGE"
hdownload "$SRC_URL" "$WORK/src.tar.gz" 900
tar xzf "$WORK/src.tar.gz" -C "$STAGE" --strip-components=1
for want in server/index.mjs server/package.json web/index.html sources/builtin; do
  [ -e "$STAGE/$want" ] || hdie "源码包缺少 $want"
done

# --- staging checks before touching the live app ---------------------------
NODE_VERSION=$($NODE_BIN -v)
hlog "语法检查 ($NODE_VERSION) ..."
while IFS= read -r f; do
  "$NODE_BIN" --check "$f" >/dev/null 2>&1 || hdie "语法检查失败: ${f#$STAGE/}"
done < <(find "$STAGE/server" -type f \( -name '*.mjs' -o -name '*.cjs' \) -print)
NPM=$(dirname "$NODE_BIN")/npm
[ -x "$NPM" ] || NPM=$(command -v npm || true)
[ -n "$NPM" ] && [ -x "$NPM" ] || hdie '缺少 npm（无法安装生产依赖）'
hlog "安装生产依赖 ..."
if ! "$NPM" --prefix "$STAGE/server" install --omit=dev --no-audit --no-fund >"$WORK/npm.log" 2>&1; then
  tail -20 "$WORK/npm.log" >&2
  hdie 'npm install 失败，线上未改动'
fi
if [ -f "$STAGE/server/selftest.mjs" ]; then
  (cd "$STAGE" && "$NODE_BIN" server/selftest.mjs >"$WORK/selftest.log" 2>&1) \
    || { tail -20 "$WORK/selftest.log" >&2; hdie '上游离线自测失败，线上未改动'; }
  tail -1 "$WORK/selftest.log" || true
fi

# --- install into /opt/hongguo-web, preserving data/ ----------------------
if [ -d "$APP" ] && [ "$FORCE" -eq 0 ] && [ -f "$APP/server/package.json" ]; then
  CUR=$(python3 -c 'import json;print(json.load(open(sys.argv[1],encoding="utf-8"))["version"])' "$APP/server/package.json")
  hlog "已安装版本: $CUR（目标 $TAG）；继续 reinstall 以刷新服务与更新器"
fi
mkdir -p "$APP" "$DATA" /var/backups/hongguo-web
if [ -d "$APP/server" ]; then
  BAK="/var/backups/hongguo-web/preinstall-$(date +%Y%m%d-%H%M%S).tar.gz"
  tar czf "$BAK" -C "$APP" server web sources 2>/dev/null \
    && hlog "旧版本已备份: $BAK" || hwarn '旧版本备份失败'
fi
for d in server web sources; do
  rm -rf "$APP/$d"
  cp -a "$STAGE/$d" "$APP/$d"
done
for f in README.md LICENSE compose.yaml Dockerfile; do
  if [ -f "$STAGE/$f" ]; then cp -a "$STAGE/$f" "$APP/$f"; fi
done
id -u "$USER_NAME" >/dev/null 2>&1 \
  || useradd --system --create-home --home-dir "$APP" --shell /usr/sbin/nologin "$USER_NAME"
chown -R "$USER_NAME:$USER_NAME" "$APP" 2>/dev/null || hwarn "无法 chown $APP"
command -v ffmpeg >/dev/null 2>&1 || hwarn '未找到 ffmpeg；上游高清转码需要它（apt install ffmpeg）'

ENV_FILE=/etc/hongguo-web.env
cat > "$ENV_FILE" <<EOF
PORT=$PORT
HOST=$BIND
DATA_DIR=$DATA
SOURCES_DIR=$APP/sources/builtin
NODE_OPTIONS=--max-old-space-size=$HG_NODE_HEAP_MB
EOF
chmod 0644 "$ENV_FILE"
cat > "/etc/systemd/system/$SERVICE" <<EOF
[Unit]
Description=kid941005 hongguo-web ($TAG)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=$USER_NAME
WorkingDirectory=$APP/server
EnvironmentFile=$ENV_FILE
ExecStart=$NODE_BIN $APP/server/index.mjs
Restart=on-failure
RestartSec=5s
StandardOutput=journal
StandardError=journal
SyslogIdentifier=hongguo-web

[Install]
WantedBy=multi-user.target
EOF
chmod 0644 "/etc/systemd/system/$SERVICE"
hneed sysctl
hmemory_dropin "$SERVICE" node
hsysctl_oom

# --- updater (existing, proven script) + rolling 2-hour timer --------------
install -m 0755 "$SELF_DIR/../hongguo-auto-update.sh" "$BIN/hongguo-auto-update.sh"
CONF=/etc/hongguo-web-update.conf
if [ ! -f "$CONF" ]; then
  cat > "$CONF" <<EOF
TRACK=$TRACK
APP_DIR=$APP
SERVICE=$SERVICE
REPO=$REPO
HEALTH_URL=http://127.0.0.1:$PORT/health
HOME_URL=http://127.0.0.1:$PORT/
EOF
  chmod 0644 "$CONF"
else
  hlog "保留已有配置: $CONF"
fi
install -m 0644 "$SELF_DIR/../hongguo-web-update.service" /etc/systemd/system/hongguo-web-update.service
hinstall_timer hongguo-web-update hongguo-web-update.service 2h

systemctl daemon-reload
systemctl enable "$SERVICE" >/dev/null
systemctl restart "$SERVICE"
if [ "$WITH_TIMER" -eq 1 ]; then
  systemctl enable hongguo-web-update.timer >/dev/null
  systemctl restart hongguo-web-update.timer
else
  systemctl disable --now hongguo-web-update.timer >/dev/null 2>&1 || true
fi
if ! hhealthy "http://127.0.0.1:$PORT/health" 30; then
  hdie "服务未通过 /health，排查: journalctl -u $SERVICE -n 50"
fi
"$BIN/hongguo-auto-update.sh" --check-only || true

hsummary \
  "上游      : $REPO $TAG (track=$TRACK)" \
  "安装目录  : $APP（data/ 在更新时保留）" \
  "Node      : $NODE_VERSION ($NODE_BIN)" \
  "服务      : $SERVICE ($(systemctl is-active "$SERVICE"))" \
  "内存限制  : $HG_APP_HIGH / $HG_APP_MAX，node heap ${HG_NODE_HEAP_MB}M" \
  "自动更新  : $([ "$WITH_TIMER" -eq 1 ] && echo 'hongguo-web-update.timer（每 2 小时）' || echo '未启用')" \
  "访问      : http://<主机IP>:$PORT/" \
  "立即检查  : $BIN/hongguo-auto-update.sh --check-only"
