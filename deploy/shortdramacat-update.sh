#!/usr/bin/env bash
# shortdramacat-update.sh — device-side updater for kiroswu/hongguo-shortdramabox.
#
# Installed to /usr/local/sbin/ by install-shortdramabox.sh. Unlike the legacy
# shortdramacat/upgrade-shortDramaCat.sh (hardcoded armv7l + qemu), this script
# reads /etc/shortdramacat-update.conf, so the same file works on x86_64,
# aarch64 and qemu-translated armv7l hosts.
#
#   -v TAG   install a specific Gitee release tag
#   -f       force reinstall of the current release
#   -h       usage
set -Eeuo pipefail

BIN_DIR=/opt/shortdramacat
LINK=$BIN_DIR/shortdramacat
UNIT=/etc/systemd/system/shortdramacat.service
SERVICE=shortdramacat.service
PORT=9587
ASSET_KEY=aarch64-linux
ELF_MACHINE=183
QEMU_PREFIX=''
BINFMT_CONF=/etc/binfmt.d/qemu-aarch64.conf
KEEP=3
LOG_FILE=/var/log/shortdramacat-update.log
LOCK_FILE=/run/shortdramacat-update.lock
CONF=/etc/shortdramacat-update.conf
API_LATEST='https://gitee.com/api/v5/repos/kiroswu/hongguo-shortdramabox/releases/latest'
API_ALL='https://gitee.com/api/v5/repos/kiroswu/hongguo-shortdramabox/releases?per_page=100'

if [ -f "$CONF" ]; then
  # shellcheck disable=SC1090
  . "$CONF"
fi
LINK=$BIN_DIR/shortdramacat

WANT=''
FORCE=0
while getopts ':v:fh' o; do
  case "$o" in
    v) WANT=$OPTARG ;;
    f) FORCE=1 ;;
    h) sed -n '2,12p' "$0"; exit 0 ;;
    *) printf '未知参数，用 -h 查看用法\n' >&2; exit 2 ;;
  esac
done

log() { printf '%s %s\n' "$(date '+%F %T')" "$*" | tee -a "$LOG_FILE"; }
die() { log "ERROR: $*"; exit 1; }

mkdir -p "$(dirname "$LOG_FILE")" "$(dirname "$LOCK_FILE")" "$BIN_DIR"
exec 9>"$LOCK_FILE"
flock -n 9 || { log 'another run holds the lock, skip'; exit 0; }

[ "$(id -u)" -eq 0 ] || die '需要 root 运行'
for c in curl python3 systemctl flock; do command -v "$c" >/dev/null || die "缺少命令: $c"; done
[ -f "$UNIT" ] || die "缺少 $UNIT"

if [ -n "$QEMU_PREFIX" ]; then
  [ -x "$QEMU_PREFIX" ] || die "缺少 $QEMU_PREFIX（请先安装 qemu-user-static）"
  if [ ! -f /proc/sys/fs/binfmt_misc/qemu-aarch64 ] && [ -f "$BINFMT_CONF" ]; then
    log '恢复 binfmt 规则'
    printf '%s\n' "$(cat "$BINFMT_CONF")" > /proc/sys/fs/binfmt_misc/register || true
  fi
  EXPECT="$QEMU_PREFIX $LINK"
else
  EXPECT=$LINK
fi
# Self-heal: the unit must always point at the fixed entry symlink.
if ! grep -qF "$LINK" "$UNIT"; then
  log '修正 systemd unit 的 ExecStart 指向固定入口'
  sed -i "s|^ExecStart=.*|ExecStart=$EXPECT --foreground --port $PORT --bind 0.0.0.0|" "$UNIT"
  systemctl daemon-reload
fi

API=$API_LATEST
[ -n "$WANT" ] && API=$API_ALL
log "查询发行版: ${WANT:-latest} / $ASSET_KEY"
META=$(curl -fsSL --max-time 40 "$API") || { log 'Gitee API 不可用，跳过本轮'; exit 0; }
read -r TAG URL NAME <<<"$(printf '%s' "$META" | python3 - "$WANT" "$ASSET_KEY" <<'PY'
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
[ -n "${TAG:-}" ] && [ -n "${URL:-}" ] && [ -n "${NAME:-}" ] || die '元数据不完整'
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
curl -fsSL --max-time 900 -o "$TMP" "$URL" || die '下载失败（线上未改动）'
python3 - "$TMP" "$ELF_MACHINE" <<'PY' || die '二进制校验失败（架构不匹配或文件损坏）'
import os, struct, sys
p, want = sys.argv[1], int(sys.argv[2])
d = open(p, 'rb').read(20)
assert len(d) == 20 and d[:4] == b'\x7fELF', '不是 ELF（可能下载到 HTML 错误页）'
assert d[4] == 2, '不是 64 位 ELF'
m = struct.unpack_from('<H', d, 18)[0]
assert m == want, '架构不匹配: 0x%X != 0x%X' % (m, want)
assert os.path.getsize(p) > 1_000_000, '文件异常小'
print('  ELF64 / machine 0x%X / %d bytes 校验通过' % (m, os.path.getsize(p)))
PY

mv "$TMP" "$TARGET"
chmod 0755 "$TARGET"
trap - EXIT
ln -sfn "$NAME" "$LINK"
log "已切换入口: $LINK -> $NAME"

if ! systemctl restart "$SERVICE"; then die '服务重启失败'; fi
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
    systemctl restart "$SERVICE" >/dev/null 2>&1 || true
  fi
  die "升级失败已回滚；排查: journalctl -u $SERVICE -n 50"
fi

ls -1t "$BIN_DIR"/*-"$ASSET_KEY" 2>/dev/null | tail -n +$((KEEP + 1)) \
  | while IFS= read -r f; do [ -n "$f" ] && rm -f "$f"; done || true
log "升级完成: $TAG / $(systemctl is-active "$SERVICE")"
exit 0
