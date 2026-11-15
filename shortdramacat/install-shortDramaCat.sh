#!/usr/bin/env bash
# install-shortDramaCat.sh — 在本机运行，通过 SSH 把 ShortDramaCat 装到目标主机
#
# 运行:  bash install-shortDramaCat.sh -H <目标机IP> -u root
#        SDC_HOST=<目标机IP> bash install-shortDramaCat.sh
#        bash install-shortDramaCat.sh --check x86_64   # 本地自检（不连目标机、不输密码）
#        bash install-shortDramaCat.sh --dry-run          # 只打印安装计划
#
# 密码: 运行时交互输入一次，经内存环境变量交给 SSH_ASKPASS，不写入任何文件、不打印。
# 架构: x86_64 / aarch64 原生执行；armv7l 自动安装 qemu-user-static + 注册 binfmt 规则。
# 内容: 二进制 + 固定入口软链接 + systemd 服务 + 通用升级脚本 + 每日 04:00 自动升级 timer。
# 前提: 目标机为 systemd 的 Linux，root 可 SSH 登录；本机有 ssh/scp/curl/python3。
set -Eeuo pipefail

HOST=${SDC_HOST:-}
SSH_USER=root
SSH_PORT=22
WEB_PORT=9587
WANT_VER=''
WITH_TIMER=1
FORCE=0
DRY_RUN=0
CHECK_ARCH=''

API_LATEST='https://gitee.com/api/v5/repos/kiroswu/hongguo-shortdramabox/releases/latest'
API_ALL='https://gitee.com/api/v5/repos/kiroswu/hongguo-shortdramabox/releases?per_page=100'
# 本机(Windows Git Bash)落 D:\buddy；若在 Linux 上运行则退回临时目录，避免污染 C 盘
if [ -d /d/buddy ]; then BASE_DIR=/d/buddy; else BASE_DIR=${TMPDIR:-/tmp}; fi
WORK=''
REMOTE_TMP=/tmp/sdc-install
PY=''

log()  { printf '[%s] %s\n' "$(date '+%F %T')" "$*"; }
die()  { printf '[%s] ERROR: %s\n' "$(date '+%F %T')" "$*" >&2; exit 1; }
usage() { sed -n '2,12p' "$0"; }

cleanup() {
  if [ -n "$WORK" ] && [ -d "$WORK" ]; then rm -rf "$WORK"; fi
  unset SDC_SSH_PASS SSH_ASKPASS SSH_ASKPASS_REQUIRE DISPLAY 2>/dev/null || true
}
trap cleanup EXIT INT TERM

need_cmd() { command -v "$1" >/dev/null 2>&1 || die "本机缺少命令: $1"; }

# 架构 -> 附件关键字 / ELF machine / 是否需要 qemu
map_arch() {
  local a=${1,,} bits=${2:-64}
  case "$a" in
    x86_64|amd64)      ASSET_KEY='x86_64-linux'; ELF_MACHINE=62;  NEED_QEMU=0; ARCH_DESC='x86_64 原生' ;;
    aarch64|arm64)
      if [ "$bits" = '32' ]; then
        ASSET_KEY='aarch64-linux'; ELF_MACHINE=183; NEED_QEMU=1; ARCH_DESC='32 位用户空间 + qemu 翻译'
      else
        ASSET_KEY='aarch64-linux'; ELF_MACHINE=183; NEED_QEMU=0; ARCH_DESC='AArch64 原生'
      fi ;;
    armv7l|armhf|armv6l|arm)
      ASSET_KEY='aarch64-linux'; ELF_MACHINE=183; NEED_QEMU=1; ARCH_DESC='armv7l + qemu-aarch64-static 指令翻译' ;;
    *) die "不支持的目标架构: $1（仅支持 x86_64 / aarch64 / armv7l）" ;;
  esac
}

# 查 Gitee release，按架构挑附件，输出 "TAG URL ASSET"
resolve_release() {
  local api=$API_LATEST
  [ -n "$WANT_VER" ] && api=$API_ALL
  log "查询发行版: ${WANT_VER:-latest} / $ASSET_KEY"
  curl -fsSL --max-time 40 -o "$WORK/release.json" "$api" \
    || die '查询 Gitee API 失败（本机网络不可达或仓库异常）'
  PARSED=$("$PY" - "$WANT_VER" "$ASSET_KEY" "$WORK/release.json" <<'PY'
import json, sys
want, key, path = sys.argv[1:4]
d = json.load(open(path, encoding='utf-8'))
rel = [d] if isinstance(d, dict) else d
if want:
    rel = [r for r in rel if r.get('tag_name') == want]
    if not rel:
        sys.exit('未找到版本 ' + want)
r = rel[0]
assets = [x for x in (r.get('assets') or [])
          if 'dramacat' in x.get('name', '').lower()
          and key in x.get('name', '').lower()]
if not assets:
    sys.exit('该版本无 ShortDramaCat ' + key + ' 附件')
a = assets[0]
url = a.get('browser_download_url') or a.get('download_url') or ''
print(r['tag_name'], url, a['name'])
PY
) || die "解析发行版元数据失败"
  read -r TAG URL ASSET <<<"$PARSED"
  [ -n "${TAG:-}" ] && [ -n "${URL:-}" ] && [ -n "${ASSET:-}" ] || die '元数据不完整'
  [[ "$TAG" =~ ^v[0-9]+\.[0-9]+\.[0-9]+([.-][A-Za-z0-9.]+)?$ ]] || die "版本号格式异常: $TAG"
  [[ "$ASSET" =~ ^[A-Za-z0-9._-]+$ ]] || die "附件名异常: $ASSET"
  log "目标版本: $TAG / $ASSET"
}

# 下载 + ELF 校验（class=2 64bit，machine 与目标架构一致）
fetch_and_verify() {
  log '本机下载二进制 ...'
  curl -fsSL --max-time 600 -o "$PAYLOAD/$ASSET" "$URL" || die '下载失败'
  "$PY" - "$PAYLOAD/$ASSET" "$ELF_MACHINE" <<'PY' || die '二进制校验失败（可能下载到 HTML 错误页或架构不匹配）'
import os, struct, sys
p, want = sys.argv[1], int(sys.argv[2])
d = open(p, 'rb').read(20)
assert len(d) == 20 and d[:4] == b'\x7fELF', '不是 ELF 文件'
assert d[4] == 2, '不是 64 位 ELF'
m = struct.unpack_from('<H', d, 18)[0]
assert m == want, '架构不匹配: ELF=0x%X 期望=0x%X' % (m, want)
assert os.path.getsize(p) > 1_000_000, '文件异常小'
print('  ELF64 / machine 0x%X / %d bytes 校验通过' % (m, os.path.getsize(p)))
PY
}

# ---- 参数解析 ----
while [ $# -gt 0 ]; do
  case "$1" in
    -H|--host)      HOST=${2:-};      [ -n "$HOST" ]      || die '--host 需要值'; shift 2 ;;
    -u|--user)      SSH_USER=${2:-};  [ -n "$SSH_USER" ]  || die '--user 需要值'; shift 2 ;;
    --ssh-port)     SSH_PORT=${2:-};  shift 2 ;;
    --web-port)     WEB_PORT=${2:-};  shift 2 ;;
    -v|--version)   WANT_VER=${2:-};  shift 2 ;;
    --no-timer)     WITH_TIMER=0;     shift ;;
    -f|--force)     FORCE=1;          shift ;;
    --dry-run)      DRY_RUN=1;        shift ;;
    --check)        CHECK_ARCH=${2:-}; [ -n "$CHECK_ARCH" ] || die '--check 需要架构 (x86_64/aarch64/armv7l)'; shift 2 ;;
    -h|--help)      usage; exit 0 ;;
    *) die "未知参数: $1（用 -h 查看用法）" ;;
  esac
done

[[ "$SSH_PORT" =~ ^[0-9]+$ ]] && [[ "$WEB_PORT" =~ ^[0-9]+$ ]] \
  || die '端口必须是数字'

# ---- --check: 不连目标机、不输密码，仅验证 API 解析 + 下载 + ELF 校验 ----
if [ -n "$CHECK_ARCH" ]; then
  need_cmd curl
  PY=$(command -v python3 || command -v python) || die '缺少 python3'
  WORK="$BASE_DIR/.sdc-check-$$"; PAYLOAD="$WORK/payload"
  mkdir -p "$PAYLOAD" || die "无法创建 $WORK"
  CHECK_BITS=64
  case "$CHECK_ARCH" in armv7l|armhf|armv6l|arm) CHECK_BITS=32 ;; esac
  map_arch "$CHECK_ARCH" "$CHECK_BITS"
  resolve_release
  fetch_and_verify
  log "自检通过: $CHECK_ARCH -> $ASSET_KEY -> $ASSET (qemu=$NEED_QEMU)"
  exit 0
fi

if [ "$DRY_RUN" -eq 1 ]; then
  HOST=${HOST:-'<未指定主机>'}
  cat <<EOF
[dry-run] 仅打印计划，不连接目标机、不要求密码
  目标主机   : $SSH_USER@$HOST:$SSH_PORT
  服务端口   : $WEB_PORT
  版本       : ${WANT_VER:-latest}
  架构       : SSH 探测后自动选择 (x86_64 / aarch64 / armv7l+qemu)
  安装内容   : /opt/shortdramacat/ 二进制 + 固定入口软链接
               /etc/systemd/system/shortdramacat.service (enabled)
               /opt/shortdramacat/upgrade-shortDramaCat.sh (通用升级脚本)
               每日 04:00 自动升级 timer: $( [ "$WITH_TIMER" -eq 1 ] && echo 启用 || echo 禁用 )
  强制重装   : $( [ "$FORCE" -eq 1 ] && echo 是 || echo 否 )
EOF
  exit 0
fi

[ -n "$HOST" ] || die '请用 -H <主机> 或 SDC_HOST=<主机> 指定目标机'
for c in ssh scp curl; do need_cmd "$c"; done
PY=$(command -v python3 || command -v python) || die '缺少 python3'

WORK="$BASE_DIR/.sdc-install-$$"
PAYLOAD="$WORK/payload"
mkdir -p "$PAYLOAD" || die "无法创建工作目录 $WORK"

log "目标: $SSH_USER@$HOST:$SSH_PORT  服务端口 $WEB_PORT"
read -rsp "请输入 $SSH_USER@$HOST 的 SSH 密码（不回显，只输入一次）: " SDC_SSH_PASS
echo
[ -n "$SDC_SSH_PASS" ] || die '密码不能为空'
export SDC_SSH_PASS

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

# ---- 1. 远端只读探测 ----
log '探测目标机环境 ...'
PROBE=$(rssh 'bash -s' 2>"$WORK/probe.err" <<'PROBE_EOF'
echo "ARCH=$(uname -m)"
echo "BITS=$(getconf LONG_BIT 2>/dev/null || echo 64)"
echo "OS=$(. /etc/os-release 2>/dev/null; echo "${ID:-unknown}")"
echo "INIT=$(ps -p 1 -o comm= 2>/dev/null | tr -d ' ')"
echo "SYSTEMD=$(command -v systemctl || echo none)"
echo "DISKFREE_KB=$(df -k /opt 2>/dev/null | tail -1 | awk '{print $4}')"
echo "EXIST=$(readlink /opt/shortdramacat/shortdramacat 2>/dev/null || echo none)"
echo "CURL=$(command -v curl || echo none)"
echo "PY3=$(command -v python3 || echo none)"
echo "APT=$(command -v apt-get || echo none)"
PROBE_EOF
) || { cat "$WORK/probe.err" >&2; die 'SSH 连接失败（密码错误 / 网络 / sshd 配置）'; }
get() { printf '%s\n' "$PROBE" | sed -n "s/^$1=//p" | head -1; }
R_ARCH=$(get ARCH); R_BITS=$(get BITS); R_OS=$(get OS)
R_INIT=$(get INIT); R_SYSTEMD=$(get SYSTEMD); R_DISK=$(get DISKFREE_KB)
R_EXIST=$(get EXIST); R_APT=$(get APT)
[ -n "$R_ARCH" ] || die '无法读取目标机架构'
[ "$R_SYSTEMD" != 'none' ] && [ "$R_INIT" = 'systemd' ] \
  || die "目标机不是 systemd（init=$R_INIT），本脚本仅支持 systemd 主机"
[[ "$R_DISK" =~ ^[0-9]+$ ]] && [ "$R_DISK" -ge 60000 ] \
  || die "目标机 /opt 可用空间不足 60MB（当前 ${R_DISK}KB）"
map_arch "$R_ARCH" "$R_BITS"
log "目标机: $R_OS / $R_ARCH / ${R_BITS}bit / $ARCH_DESC / systemd / 剩余 ${R_DISK}KB"
[ "$R_EXIST" = 'none' ] || log "检测到已有安装: $R_EXIST"

# ---- 2. 版本解析 + 下载校验 ----
resolve_release
fetch_and_verify

# ---- 3. 生成本地 payload ----
if [ "$NEED_QEMU" -eq 1 ]; then
  EXEC='/usr/bin/qemu-aarch64-static /opt/shortdramacat/shortdramacat'
  QEMU_PREFIX='/usr/bin/qemu-aarch64-static'
else
  EXEC='/opt/shortdramacat/shortdramacat'
  QEMU_PREFIX=''
fi

cat > "$PAYLOAD/shortdramacat.service" <<EOF
[Unit]
Description=ShortDramaCat $TAG headless service ($ARCH_DESC)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=root
WorkingDirectory=/opt/shortdramacat
ExecStart=$EXEC --foreground --port $WEB_PORT --bind 0.0.0.0
Restart=on-failure
RestartSec=5s
StandardOutput=journal
StandardError=journal

[Install]
WantedBy=multi-user.target
EOF

cat > "$PAYLOAD/shortdramacat-upgrade.service" <<'EOF'
[Unit]
Description=ShortDramaCat daily upgrade check
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=/opt/shortdramacat/upgrade-shortDramaCat.sh
TimeoutStartSec=900
StandardOutput=journal
StandardError=journal
EOF

cat > "$PAYLOAD/shortdramacat-upgrade.timer" <<'EOF'
[Unit]
Description=Daily ShortDramaCat upgrade check (04:00 Asia/Shanghai)

[Timer]
# 显式时区：目标机为 UTC 时仍能按北京时间凌晨 04:00 低峰执行（systemd >= 246）
OnCalendar=*-*-* 04:00:00 Asia/Shanghai
RandomizedDelaySec=30m
Persistent=true
Unit=shortdramacat-upgrade.service

[Install]
WantedBy=timers.target
EOF

if [ "$NEED_QEMU" -eq 1 ]; then
  cat > "$PAYLOAD/qemu-aarch64.conf" <<'EOF'
:qemu-aarch64:M::\x7fELF\x02\x01\x01\x00\x00\x00\x00\x00\x00\x00\x00\x00\x02\x00\xb7\x00:\xff\xff\xff\xff\xff\xff\xff\x00\xff\xff\xff\xff\xff\xff\xff\xff\xfe\xff\xff\xff:/usr/bin/qemu-aarch64-static:F
EOF
fi

# 通用升级脚本：占位符稍后替换，避免本地 shell 展开远端脚本中的 $
cat > "$PAYLOAD/upgrade-shortDramaCat.sh" <<'UPGRADE'
#!/usr/bin/env bash
# 由 install-shortDramaCat-188.sh 生成，按目标机架构自动升级，失败自动回滚
# 用法: upgrade-shortDramaCat.sh [-v vX.Y.Z] [-f] [-h]
set -Eeuo pipefail

BIN_DIR=/opt/shortdramacat
LINK=$BIN_DIR/shortdramacat
UNIT=/etc/systemd/system/shortdramacat.service
SERVICE=shortdramacat.service
PORT=@@PORT@@
ASSET_KEY='@@ASSET_KEY@@'
ELF_MACHINE=@@ELF_MACHINE@@
QEMU_PREFIX='@@QEMU_PREFIX@@'
BINFMT_CONF=/etc/binfmt.d/qemu-aarch64.conf
API_LATEST='https://gitee.com/api/v5/repos/kiroswu/hongguo-shortdramabox/releases/latest'
API_ALL='https://gitee.com/api/v5/repos/kiroswu/hongguo-shortdramabox/releases?per_page=100'
KEEP=3
FORCE=0
WANT=''

log() { printf '[%s] %s\n' "$(date '+%F %T')" "$*"; }
die() { log "ERROR: $*" >&2; exit 1; }
while getopts ':v:fh' o; do
  case $o in
    v) WANT=$OPTARG ;;
    f) FORCE=1 ;;
    h) sed -n '2,5p' "$0"; exit 0 ;;
    *) die '未知参数，用 -h 查看用法' ;;
  esac
done
[ "$(id -u)" -eq 0 ] || die '需要 root 运行'
for c in curl python3 systemctl; do command -v "$c" >/dev/null || die "缺少命令: $c"; done
[ -f "$UNIT" ] || die "缺少 $UNIT"

if [ -n "$QEMU_PREFIX" ]; then
  [ -x "$QEMU_PREFIX" ] || die "缺少 $QEMU_PREFIX，请先 apt install -y qemu-user-static"
  if [ ! -f /proc/sys/fs/binfmt_misc/qemu-aarch64 ] && [ -f "$BINFMT_CONF" ]; then
    log '恢复 binfmt 规则'
    printf '%s\n' "$(cat "$BINFMT_CONF")" > /proc/sys/fs/binfmt_misc/register || true
  fi
  EXPECT="${QEMU_PREFIX} ${LINK}"
else
  EXPECT="$LINK"
fi

# 自愈：unit 必须指向固定入口
if ! grep -qF "$LINK" "$UNIT"; then
  log '修正 systemd unit 的 ExecStart 指向固定入口'
  sed -i "s|^ExecStart=.*|ExecStart=$EXPECT --foreground --port $PORT --bind 0.0.0.0|" "$UNIT"
  systemctl daemon-reload
fi

API=$API_LATEST
[ -n "$WANT" ] && API=$API_ALL
log "查询发行版: ${WANT:-latest}"
META=$(curl -fsSL --max-time 40 "$API") || die '查询 Gitee API 失败'
PARSED=$(python3 -c '
import json, sys
d = json.load(sys.stdin)
want, key = sys.argv[1], sys.argv[2]
rel = [d] if isinstance(d, dict) else d
if want:
    rel = [r for r in rel if r.get("tag_name") == want]
    if not rel: sys.exit("未找到版本 " + want)
r = rel[0]
a = [x for x in (r.get("assets") or [])
     if "dramacat" in x.get("name", "").lower() and key in x.get("name", "").lower()]
if not a: sys.exit("该版本无 ShortDramaCat " + key + " 附件")
x = a[0]
print(r["tag_name"], x.get("browser_download_url") or x.get("download_url") or "", x["name"])
' "$WANT" "$ASSET_KEY" <<<"$META") || die '解析元数据失败'
read -r TAG URL NAME <<<"$PARSED"
[ -n "$TAG" ] && [ -n "$URL" ] && [ -n "$NAME" ] || die '元数据不完整'
log "目标版本: $TAG / $NAME"

TARGET=$BIN_DIR/$NAME
CUR=$(readlink "$LINK" 2>/dev/null || true)
if [ "$CUR" = "$NAME" ] && [ -f "$TARGET" ] && [ "$FORCE" -eq 0 ]; then
  log "已是 $TAG，无需升级（-f 可强制重装）"
  exit 0
fi

TMP=$(mktemp "$BIN_DIR/.download.XXXXXX")
trap 'rm -f "$TMP"' EXIT
log '下载中 ...'
curl -fsSL --max-time 600 -o "$TMP" "$URL" || die '下载失败'
python3 - "$TMP" "$ELF_MACHINE" <<'PY' || die '二进制校验失败（架构不匹配或文件损坏）'
import os, struct, sys
p, want = sys.argv[1], int(sys.argv[2])
d = open(p, 'rb').read(20)
assert len(d) == 20 and d[:4] == b'\x7fELF', '不是 ELF'
assert d[4] == 2, '不是 64 位 ELF'
m = struct.unpack_from('<H', d, 18)[0]
assert m == want, '架构不匹配: 0x%X != 0x%X' % (m, want)
assert os.path.getsize(p) > 1_000_000, '文件异常小'
PY

mv "$TMP" "$TARGET"
chmod 0755 "$TARGET"
trap - EXIT
ln -sfn "$NAME" "$LINK"
log "已切换入口: $LINK -> $NAME"
systemctl restart "$SERVICE" || die '服务重启失败'

OK=0
for _ in $(seq 1 20); do
  if [ "$(curl -fsS -m 2 "http://127.0.0.1:$PORT/api/ping" 2>/dev/null || true)" = 'ok' ] \
     && curl -fsS -m 3 -o /dev/null "http://127.0.0.1:$PORT/" 2>/dev/null; then
    OK=1; break
  fi
  sleep 1
done
if [ "$OK" -ne 1 ]; then
  log "健康检查失败，回滚到 ${CUR:-<none>}"
  if [ -n "$CUR" ] && [ -f "$BIN_DIR/$CUR" ]; then
    ln -sfn "$CUR" "$LINK"
    systemctl restart "$SERVICE" || true
  fi
  die "升级失败已回滚；排查: journalctl -u $SERVICE -n 50"
fi

OLD=$(ls -1t "$BIN_DIR"/*-"$ASSET_KEY" 2>/dev/null | tail -n +$((KEEP + 1)) || true)
if [ -n "$OLD" ]; then
  while IFS= read -r f; do [ -n "$f" ] && rm -f "$f"; done <<<"$OLD"
fi
log "升级完成: $TAG"
systemctl is-active --quiet "$SERVICE" && log '服务: active'
log "访问: http://$(hostname -I | awk '{print $1}'):$PORT"
UPGRADE
sed -i "s|@@PORT@@|$WEB_PORT|g; s|@@ASSET_KEY@@|$ASSET_KEY|g; s|@@ELF_MACHINE@@|$ELF_MACHINE|g; s|@@QEMU_PREFIX@@|$QEMU_PREFIX|g" \
  "$PAYLOAD/upgrade-shortDramaCat.sh"
sed -i 's/\r$//' "$PAYLOAD/upgrade-shortDramaCat.sh"
bash -n "$PAYLOAD/upgrade-shortDramaCat.sh" || die '生成的升级脚本语法检查失败'

{
  printf 'SDC_TAG=%q\n' "$TAG"
  printf 'SDC_ASSET=%q\n' "$ASSET"
  printf 'SDC_WEB_PORT=%q\n' "$WEB_PORT"
  printf 'SDC_NEED_QEMU=%q\n' "$NEED_QEMU"
  printf 'SDC_FORCE=%q\n' "$FORCE"
  printf 'SDC_WITH_TIMER=%q\n' "$WITH_TIMER"
  printf 'SDC_ARCH_DESC=%q\n' "$ARCH_DESC"
} > "$PAYLOAD/install.env"

# ---- 4. 上传 ----
log '上传安装文件 ...'
rssh "rm -rf '$REMOTE_TMP' && mkdir -p '$REMOTE_TMP'" >/dev/null
rscp "$PAYLOAD"/* "$SSH_USER@$HOST:$REMOTE_TMP/" >/dev/null \
  || die 'scp 上传失败'

# ---- 5. 远端安装 ----
log '执行远端安装 ...'
rssh 'bash -s' <<'REMOTE' || die '远端安装失败（详见上方输出）'
set -Eeuo pipefail
D=/tmp/sdc-install
set -a; . "$D/install.env"; set +a
BIN_DIR=/opt/shortdramacat
LINK=$BIN_DIR/shortdramacat
UNIT=/etc/systemd/system/shortdramacat.service
PORT=$SDC_WEB_PORT

log() { printf '[remote] %s\n' "$*"; }
die() { printf '[remote] ERROR: %s\n' "$*" >&2; exit 1; }
http_get() {
  if command -v curl >/dev/null 2>&1; then
    curl -fsS -m 3 "$1" 2>/dev/null
  elif command -v python3 >/dev/null 2>&1; then
    python3 -c 'import sys,urllib.request;print(urllib.request.urlopen(sys.argv[1],timeout=3).read().decode())' "$1" 2>/dev/null
  else
    return 1
  fi
}

[ "$(id -u)" -eq 0 ] || die '需要 root（当前 SSH 用户不是 root）'
command -v systemctl >/dev/null || die '缺少 systemctl'
OLD=$(readlink "$LINK" 2>/dev/null || true)

if [ -n "$OLD" ] && [ "$OLD" = "$SDC_ASSET" ] && [ "$SDC_FORCE" -eq 0 ]; then
  log "已安装 $SDC_TAG / $SDC_ASSET，跳过（-f 可强制重装）"
  systemctl is-active --quiet shortdramacat.service && log '服务: active'
  http_get "http://127.0.0.1:$PORT/api/ping" || true
  exit 0
fi

# 端口占用检查（排除本服务自身）
# qemu 前缀下进程 comm 为 qemu-aarch64-st，按进程名判断会误判，改查 cmdline
if command -v ss >/dev/null 2>&1; then
  BUSY=$(ss -ltnp 2>/dev/null | grep ":$PORT " || true)
  if [ -n "$BUSY" ]; then
    SELF=0
    PIDS=$(printf '%s\n' "$BUSY" | grep -oE 'pid=[0-9]+' | cut -d= -f2 | sort -u || true)
    if [ -n "$PIDS" ]; then
      for pid in $PIDS; do
        if tr '\0' ' ' < "/proc/$pid/cmdline" 2>/dev/null | grep -qi 'shortdramacat'; then SELF=1; fi
      done
    else
      if systemctl is-active --quiet shortdramacat.service 2>/dev/null; then SELF=1; fi
    fi
    [ "$SELF" -eq 1 ] || die "端口 $PORT 已被占用: $BUSY"
  fi
fi

# qemu 模式：安装解释器 + 注册 binfmt
if [ "$SDC_NEED_QEMU" -eq 1 ]; then
  if [ ! -x /usr/bin/qemu-aarch64-static ]; then
    command -v apt-get >/dev/null || die '缺少 qemu-aarch64-static 且无 apt-get，请手动安装 qemu-user-static'
    log '安装 qemu-user-static ...'
    DEBIAN_FRONTEND=noninteractive apt-get update -qq >/dev/null 2>&1 || true
    DEBIAN_FRONTEND=noninteractive apt-get install -y -qq qemu-user-static >/dev/null 2>&1 \
      || die 'qemu-user-static 安装失败（检查软件源与网络）'
  fi
  [ -x /usr/bin/qemu-aarch64-static ] || die 'qemu-aarch64-static 仍不可用'
  mkdir -p /etc/binfmt.d
  cp "$D/qemu-aarch64.conf" /etc/binfmt.d/qemu-aarch64.conf
  chmod 0644 /etc/binfmt.d/qemu-aarch64.conf
  if [ -d /proc/sys/fs/binfmt_misc ] && [ ! -f /proc/sys/fs/binfmt_misc/qemu-aarch64 ]; then
    printf '%s\n' "$(cat /etc/binfmt.d/qemu-aarch64.conf)" > /proc/sys/fs/binfmt_misc/register \
      || log 'binfmt 即时注册失败，服务将用显式 qemu 前缀启动（不影响运行）'
  fi
  systemctl restart systemd-binfmt >/dev/null 2>&1 || true
  EXEC='/usr/bin/qemu-aarch64-static /opt/shortdramacat/shortdramacat'
else
  EXEC='/opt/shortdramacat/shortdramacat'
fi

# 落盘二进制 + 固定入口
mkdir -p "$BIN_DIR"
mv -f "$D/$SDC_ASSET" "$BIN_DIR/$SDC_ASSET"
chmod 0755 "$BIN_DIR/$SDC_ASSET"
ln -sfn "$SDC_ASSET" "$LINK"
log "入口: $LINK -> $SDC_ASSET"

# 安装前试跑（提前暴露动态链接库缺失等问题）
$EXEC --version >/dev/null 2>&1 || die '二进制无法执行（架构不匹配 / 缺动态库 / qemu 未就绪）'

# systemd 单元
cp "$D/shortdramacat.service" "$UNIT"; chmod 0644 "$UNIT"
cp "$D/upgrade-shortDramaCat.sh" "$BIN_DIR/upgrade-shortDramaCat.sh"
chmod 0755 "$BIN_DIR/upgrade-shortDramaCat.sh"
cp "$D/shortdramacat-upgrade.service" /etc/systemd/system/shortdramacat-upgrade.service
chmod 0644 /etc/systemd/system/shortdramacat-upgrade.service

systemctl daemon-reload
systemctl enable shortdramacat.service >/dev/null
systemctl restart shortdramacat.service
if [ "$SDC_WITH_TIMER" -eq 1 ]; then
  cp "$D/shortdramacat-upgrade.timer" /etc/systemd/system/shortdramacat-upgrade.timer
  chmod 0644 /etc/systemd/system/shortdramacat-upgrade.timer
  systemctl daemon-reload
  systemctl enable shortdramacat-upgrade.timer >/dev/null
  systemctl restart shortdramacat-upgrade.timer
else
  systemctl disable --now shortdramacat-upgrade.timer >/dev/null 2>&1 || true
fi

# 健康检查
OK=0
for _ in $(seq 1 20); do
  if [ "$(http_get "http://127.0.0.1:$PORT/api/ping" || true)" = 'ok' ] \
     && [ -n "$(http_get "http://127.0.0.1:$PORT/" || true)" ]; then
    OK=1; break
  fi
  sleep 1
done
if [ "$OK" -ne 1 ]; then
  log '健康检查失败，回滚入口'
  if [ -n "$OLD" ] && [ -f "$BIN_DIR/$OLD" ]; then
    ln -sfn "$OLD" "$LINK"
    systemctl restart shortdramacat.service >/dev/null 2>&1 || true
  fi
  die '服务未通过健康检查；排查: journalctl -u shortdramacat -n 50'
fi

log "服务: $(systemctl is-active shortdramacat.service) / 开机自启: $(systemctl is-enabled shortdramacat.service)"
if [ "$SDC_WITH_TIMER" -eq 1 ]; then
  log "每日升级 timer: $(systemctl is-active shortdramacat-upgrade.timer)"
fi
log "架构: $SDC_ARCH_DESC  版本: $SDC_TAG"
log "访问: http://$(hostname -I 2>/dev/null | awk '{print $1}'):$PORT"
REMOTE

# ---- 6. 本机侧局域网验证 + 清理 ----
log '局域网访问验证 ...'
if curl -fsS -m 10 "http://$HOST:$WEB_PORT/api/ping" >/dev/null 2>&1; then
  log "OK: http://$HOST:$WEB_PORT  (api/ping 可达)"
else
  log "警告: 从本机访问 $HOST:$WEB_PORT 不通（目标机服务本身已健康）；检查目标机防火墙/网段"
fi
rssh "rm -rf '$REMOTE_TMP'" >/dev/null 2>&1 || true

log '安装完成'
cat <<EOF

  访问地址 : http://$HOST:$WEB_PORT
  版本     : $TAG  ($ASSET)
  架构     : $ARCH_DESC
  远端目录 : /opt/shortdramacat/
  服务     : systemctl status|restart|stop shortdramacat
  手动升级 : ssh $SSH_USER@$HOST '/opt/shortdramacat/upgrade-shortDramaCat.sh'
  每日升级 : $( [ "$WITH_TIMER" -eq 1 ] && echo '已启用（04:00~04:30）' || echo '未启用' )
  日志     : journalctl -u shortdramacat -n 50
EOF
