#!/usr/bin/env bash
# upgrade-shortDramaCat.sh — armv7l + qemu-user-static 场景的设备端升级脚本
# 用法: /opt/shortdramacat/upgrade-shortDramaCat.sh [-v v0.8.0] [-f] [-h]
#   -v  指定版本（默认 latest）      -f  强制重装当前版本      -h  帮助
# 流程: 查 Gitee release -> 下载 -> ELF64/AArch64 校验 -> 原子切换软链接
#       -> 重启服务 -> 健康检查 -> 失败自动回滚 -> 清理旧版本
set -Eeuo pipefail

BIN_DIR=/opt/shortdramacat
LINK=$BIN_DIR/shortdramacat
UNIT=/etc/systemd/system/shortdramacat.service
SERVICE=shortdramacat.service
QEMU=/usr/bin/qemu-aarch64-static
PORT=9587
API_LATEST=https://gitee.com/api/v5/repos/kiroswu/hongguo-shortdramabox/releases/latest
API_ALL='https://gitee.com/api/v5/repos/kiroswu/hongguo-shortdramabox/releases?per_page=100'
BINFMT_CONF=/etc/binfmt.d/qemu-aarch64.conf
KEEP=3
FORCE=0
WANT=''

log() { printf '[%s] %s\n' "$(date '+%F %T')" "$*"; }
die() { log "ERROR: $*" >&2; exit 1; }

while getopts ':v:fh' o; do
  case $o in
    v) WANT=$OPTARG ;;
    f) FORCE=1 ;;
    h) sed -n '2,6p' "$0"; exit 0 ;;
    *) die "未知参数，用 -h 查看用法" ;;
  esac
done

[ "$(id -u)" -eq 0 ] || die '需要 root 运行'
for c in curl python3 systemctl; do
  command -v "$c" >/dev/null || die "缺少命令: $c"
done
[ -x "$QEMU" ] || die "缺少 $QEMU，请先执行: apt install -y qemu-user-static"

# binfmt 规则缺失时自动恢复（保证"直接执行"也可用）
if [ ! -f /proc/sys/fs/binfmt_misc/qemu-aarch64 ] && [ -f "$BINFMT_CONF" ]; then
  log '恢复 binfmt 规则'
  printf '%s\n' "$(cat "$BINFMT_CONF")" > /proc/sys/fs/binfmt_misc/register || true
fi

# 自愈：unit 必须指向固定入口，否则升级后路径会失效
if [ -f "$UNIT" ] && ! grep -qF "$LINK" "$UNIT"; then
  log '修正 systemd unit 的 ExecStart 指向固定入口'
  sed -i "s|^ExecStart=.*|ExecStart=$QEMU $LINK --foreground --port $PORT --bind 0.0.0.0|" "$UNIT"
  systemctl daemon-reload
fi
[ -f "$UNIT" ] || die "缺少 $UNIT"

API=$API_LATEST
[ -n "$WANT" ] && API=$API_ALL
log "查询发行版: ${WANT:-latest}"
META=$(curl -fsSL --max-time 40 "$API") || die '查询 Gitee API 失败（网络或仓库不可达）'

PARSED=$(python3 -c '
import json, sys
d = json.load(sys.stdin)
want = sys.argv[1]
rel = [d] if isinstance(d, dict) else d
if want:
    rel = [r for r in rel if r.get("tag_name") == want]
    if not rel:
        sys.exit("未找到版本 " + want)
r = rel[0]
assets = r.get("assets") or []
a = [x for x in assets
     if "aarch64-linux" in x.get("name", "").lower()
     and "dramacat" in x.get("name", "").lower()]
if not a:
    sys.exit("该版本无 ShortDramaCat aarch64-linux 附件")
print(r["tag_name"], a[0]["browser_download_url"], a[0]["name"])
' "$WANT" <<<"$META") || die "解析发行版元数据失败: $PARSED"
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

python3 - "$TMP" <<'PY' || die '二进制校验失败（非 AArch64 ELF 或文件损坏）'
import os, struct, sys
p = sys.argv[1]
d = open(p, 'rb').read(20)
assert len(d) == 20, '文件过小'
assert d[:4] == b'\x7fELF', '不是 ELF（可能下载到了 HTML 错误页）'
assert d[4] == 2, '不是 64 位 ELF'
assert struct.unpack_from('<H', d, 18)[0] == 0xB7, '不是 AArch64'
assert os.path.getsize(p) > 1_000_000, '文件异常小'
print('  ELF64 / AArch64 校验通过')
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
    OK=1
    break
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

# 仅保留最近 KEEP 个版本文件，便于人工回滚
OLD=$(ls -1t "$BIN_DIR"/*-aarch64-linux 2>/dev/null | tail -n +$((KEEP + 1)) || true)
if [ -n "$OLD" ]; then
  while IFS= read -r f; do [ -n "$f" ] && rm -f "$f"; done <<<"$OLD"
fi

log "升级完成: $TAG"
systemctl is-active --quiet "$SERVICE" && log '服务: active'
log "访问: http://$(hostname -I | awk '{print $1}'):$PORT"
