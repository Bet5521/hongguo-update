#!/usr/bin/env bash
# sunnysky-web-update.sh — updater for sunnysky123/hongguo-web bundle installs.
#
# Installed by install-sunnysky-web.sh to /usr/local/sbin/. It is deliberately
# self-contained: the updater must keep working after the application directory
# is replaced. Configuration lives in /etc/hongguo-sunnysky-update.conf.
#
# The fork's player settings (default quality / playback speed) live in three
# web/ files that the upstream release bundle does NOT contain. The shared guard
# library (installed to /usr/local/lib/hongguo-fork-guard.sh) injects them into
# every new version directory; the updater refuses to run without it.
#
#   --check-only   report a newer release without changing anything
#   --force        reinstall the current latest release (drill / repair)
#   -h, --help     usage
set -Eeuo pipefail

BASE_DIR=/opt/hongguo-web-sunnysky
SERVICE=hongguo-web-sunnysky.service
DATA_DIR=/var/lib/hongguo-web-sunnysky
STATE_FILE=$DATA_DIR/state.json
REPO=sunnysky123/hongguo-web
PORT=8000
ASSET_SUFFIX=Linux-x64.zip
KEEP=3
CURL_MAX_TIME=900
SKIP_SELFTEST=0
HEALTH_RETRIES=20
LOG_FILE=/var/log/hongguo-web-sunnysky-update.log
LOCK_FILE=/run/hongguo-web-sunnysky-update.lock
CONF=/etc/hongguo-sunnysky-update.conf
GUARD_LIB=/usr/local/lib/hongguo-fork-guard.sh

if [ -f "$CONF" ]; then
  # shellcheck disable=SC1090
  . "$CONF"
fi
STATE_FILE=$DATA_DIR/state.json

DRY_RUN=0
FORCE=0
for arg in "$@"; do
  case "$arg" in
    --check-only) DRY_RUN=1 ;;
    --force)      FORCE=1 ;;
    -h|--help)    sed -n '2,12p' "$0"; exit 0 ;;
    *) printf 'unknown option: %s\n' "$arg" >&2; exit 2 ;;
  esac
done

log()  { printf '%s %s\n' "$(date '+%Y-%m-%d %H:%M:%S %Z')" "$*" | tee -a "$LOG_FILE"; }
warn() { log "WARN: $*"; }
die()  { log "ERROR: $*"; exit 1; }

mkdir -p "$DATA_DIR" "$(dirname "$LOG_FILE")" "$(dirname "$LOCK_FILE")"
exec 9>"$LOCK_FILE"
flock -n 9 || { log 'another run holds the lock, skip'; exit 0; }

state_get() {
  python3 - "$STATE_FILE" "$1" <<'PY'
import json, sys
try:
    d = json.load(open(sys.argv[1], encoding='utf-8'))
except Exception:
    d = {}
print(str(d.get(sys.argv[2], '') or ''))
PY
}
state_set() {
  python3 - "$STATE_FILE" "$@" <<'PY'
import json, os, sys
p = sys.argv[1]
try:
    d = json.load(open(p, encoding='utf-8'))
except Exception:
    d = {}
for kv in sys.argv[2:]:
    k, v = kv.split('=', 1)
    d[k] = v
os.makedirs(os.path.dirname(p), exist_ok=True)
tmp = p + '.tmp'
with open(tmp, 'w', encoding='utf-8') as f:
    json.dump(d, f, ensure_ascii=False, indent=2, sort_keys=True)
os.replace(tmp, p)
PY
}
ver_gt() {
  python3 - "$1" "$2" <<'PY'
import re, sys
def p(s):
    a = [int(x) for x in re.findall(r'\d+', s)[:3]]
    return tuple((a + [0, 0, 0])[:3])
sys.exit(0 if p(sys.argv[1]) > p(sys.argv[2]) else 1)
PY
}

# --- fork player settings guard -------------------------------------------
# 上游发行包不含 fork 的播放器设置。保护库负责在切换前把补丁注入新版本目录，
# 并在切换后校验。库缺失时拒绝更新——宁可不更新，也绝不丢设置功能。
if [ ! -r "$GUARD_LIB" ]; then
  log "ERROR: 缺少 $GUARD_LIB（播放器设置保护库），拒绝更新以保护设置功能"
  state_set last_result=fork-guard-missing last_check="$(date -Iseconds)"
  log '请重新运行 deploy/install-sunnysky-web.sh 补齐保护库'
  exit 1
fi
# shellcheck disable=SC1090
. "$GUARD_LIB"
log "fork guard: $(hg_fork_guard_info)"

TMP=''
cleanup() { [ -n "$TMP" ] && [ -d "$TMP" ] && rm -rf "$TMP"; }
trap cleanup EXIT

# --- current version -------------------------------------------------------
if [ ! -f "$STATE_FILE" ]; then
  CUR_TAG=$(basename "$(readlink -f "$BASE_DIR/current" 2>/dev/null || echo v0.0.0)")
  CUR_VER=${CUR_TAG#v}
  state_set version="$CUR_VER" tag="$CUR_TAG" last_result=initialized installed_at="$(date -Iseconds)"
  log "state bootstrap: version=$CUR_VER"
fi
CUR_VER=$(state_get version)
CUR_TAG=$(state_get tag)

log "checking https://api.github.com/repos/$REPO/releases/latest"
if ! META=$(curl -fsSL --max-time 30 --retry 2 --retry-delay 3 \
      -H 'Accept: application/vnd.github+json' \
      -H 'User-Agent: hongguo-sunnysky-update/1.0' \
      "https://api.github.com/repos/$REPO/releases/latest"); then
  warn 'GitHub API unavailable, skip this round'
  state_set last_result=check-failed last_check="$(date -Iseconds)"
  exit 0
fi
state_set last_check="$(date -Iseconds)"
read -r TAG NEW_VER PRE URL ASSET <<<"$(printf '%s' "$META" | python3 - "$ASSET_SUFFIX" <<'PY'
import json, sys
suffix = sys.argv[1]
d = json.load(sys.stdin)
tag = d.get('tag_name', '') or ''
ver = tag[1:] if tag.startswith('v') else tag
assets = [a for a in (d.get('assets') or []) if a.get('name', '').endswith(suffix)]
if not assets:
    print('', ver, '1', '', '')
else:
    a = assets[0]
    print(tag, ver, '1' if d.get('prerelease') else '0',
          a.get('browser_download_url', ''), a.get('name', ''))
PY
)"
[ -n "$TAG" ] && [ -n "$URL" ] || { warn 'no matching release asset, skip'; state_set last_result=check-failed; exit 0; }
if [ "$PRE" = 1 ]; then
  log "latest release $TAG is a prerelease, skip"
  state_set last_result=skipped-prerelease
  exit 0
fi

NEED=0
if ver_gt "$NEW_VER" "$CUR_VER"; then NEED=1; fi
[ "$FORCE" -eq 1 ] && NEED=1
if [ "$NEED" -eq 0 ]; then
  log "up to date: installed=$CUR_VER upstream=$TAG"
  state_set last_result=up-to-date last_upstream="$TAG"
  exit 0
fi
if [ "$DRY_RUN" -eq 1 ]; then
  log "UPDATE_AVAILABLE installed=$CUR_VER upstream=$TAG asset=$ASSET"
  exit 0
fi

log "update start: $CUR_VER -> $TAG ($ASSET)"
TMP=$(mktemp -d /tmp/hgsk-update.XXXXXX)
command -v curl >/dev/null 2>&1 || die '缺少 curl'
if ! curl -fsSL --max-time "$CURL_MAX_TIME" --retry 3 --retry-delay 5 -o "$TMP/src.zip" "$URL"; then
  warn 'download failed, live app untouched'
  state_set last_result=download-failed
  exit 0
fi
command -v unzip >/dev/null 2>&1 || die '缺少 unzip'
ENTRIES=$(unzip -Z1 "$TMP/src.zip")
for want in web/index.html server/src/main.js; do
  printf '%s\n' "$ENTRIES" | grep -qx "$want" \
    || { state_set last_result=archive-invalid; die "压缩包缺少 $want"; }
done
if ! printf '%s\n' "$ENTRIES" | grep -qE '^node/(bin/node|node)$'; then
  state_set last_result=archive-invalid
  die '压缩包缺少内置 node 运行时'
fi
unzip -q -o "$TMP/src.zip" -d "$TMP/src" || { state_set last_result=archive-invalid; die '解压失败'; }
NODE="$TMP/src/node/bin/node"
[ -x "$NODE" ] || NODE="$TMP/src/node/node"
[ -x "$NODE" ] || { state_set last_result=archive-invalid; die '内置 node 不可执行'; }
log "bundle node: $("$NODE" -v 2>/dev/null || echo unknown)"

if [ "$SKIP_SELFTEST" -ne 1 ]; then
  (cd "$TMP/src" && "$NODE" server/src/main.js --selftest >"$TMP/selftest.log" 2>&1) \
    || { tail -20 "$TMP/selftest.log" | tee -a "$LOG_FILE"; state_set last_result=selftest-failed; die '上游自检失败，线上未改动'; }
  tail -1 "$TMP/selftest.log" | tee -a "$LOG_FILE" || true
fi

# --- stage a versioned directory; keep user data outside of it -------------
TARGET="$BASE_DIR/versions/$TAG"
[ -d "$TARGET" ] && [ "$FORCE" -ne 1 ] \
  && { log "$TAG already staged, switching to it"; }
if [ ! -d "$TARGET" ] || [ "$FORCE" -eq 1 ]; then
  rm -rf "$TARGET"
  mkdir -p "$TARGET"
  cp -a "$TMP/src/." "$TARGET/"
fi
# 上游发行包里的 web/ 是原版：注入 fork 播放器设置后才允许切换入口。
# strict 模式下注入失败会中止，线上代码完全不动。
if ! hg_fork_guard_apply "$TARGET" "$BASE_DIR/current"; then
  state_set last_result=fork-guard-failed
  die '播放器设置补丁注入失败，线上未改动'
fi
PERSIST="$DATA_DIR/userdata"
mkdir -p "$PERSIST/download" "$PERSIST/stream-cache" "$PERSIST/config"
[ -f "$PERSIST/config/apikeys.json" ] || : > "$PERSIST/config/apikeys.json"
ln -sfn "$PERSIST/config/apikeys.json" "$TARGET/server/config/apikeys.json"
ln -sfn "$PERSIST/stream-cache" "$TARGET/server/stream-cache"
ln -sfn "$PERSIST/download" "$TARGET/download"

OLD=$(readlink -f "$BASE_DIR/current" 2>/dev/null || true)
switch_link() {
  ln -sfn "$1" "$BASE_DIR/.current.new"
  mv -f "$BASE_DIR/.current.new" "$BASE_DIR/current"
}
rollback() {
  log "ERROR: health check failed, rolling back to ${OLD:-<none>}"
  systemctl stop "$SERVICE" 2>/dev/null || true
  [ -n "$OLD" ] && [ -d "$OLD" ] && switch_link "$OLD" || true
  systemctl start "$SERVICE" 2>/dev/null || true
  if hcheck; then
    log 'rollback OK'
    state_set last_result=rolled-back backup="$OLD"
  else
    log 'FATAL: rollback health check failed, manual intervention required'
    state_set last_result=rollback-failed
  fi
}
hcheck() {
  local i
  for ((i = 1; i <= HEALTH_RETRIES; i++)); do
    if curl -fsS --max-time 4 "http://127.0.0.1:$PORT/health" >/dev/null 2>&1 \
       && curl -fsS --max-time 6 -o /dev/null "http://127.0.0.1:$PORT/"; then
      return 0
    fi
    sleep 2
  done
  return 1
}

if ! { systemctl stop "$SERVICE" && switch_link "$TARGET" && systemctl start "$SERVICE" && hcheck; }; then
  rollback
  exit 1
fi
# 切换后立刻确认播放器设置仍在；丢失则立即回滚，不等待健康重试
if ! hg_fork_guard_verify "$BASE_DIR/current"; then
  log 'ERROR: 切换后播放器设置标记丢失，立即回滚'
  rollback
  exit 1
fi

state_set version="$NEW_VER" tag="$TAG" asset="$ASSET" previous_tag="$CUR_TAG" \
          last_update="$(date -Iseconds)" last_result=updated last_upstream="$TAG" \
          fork_ref="$FORK_REF" fork_guard=ok
log "update OK: $TAG"

# Keep the three most recent *versioned* directories; user data is untouched.
ls -1dt "$BASE_DIR"/versions/*/ 2>/dev/null | tail -n +$((KEEP + 1)) \
  | while IFS= read -r d; do rm -rf "$d"; done || true
log "done; retained versions: $(ls -1d "$BASE_DIR"/versions/*/ 2>/dev/null | wc -l)"
exit 0
