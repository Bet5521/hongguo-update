#!/bin/bash
# hongguo-web auto updater for bare-metal systemd deployments.
#
# Checks GitHub every 2 hours (hongguo-web-update.timer). On a newer release it
# downloads the tarball, validates it, installs production deps in a staging
# directory, swaps the code in, restarts the service, health-checks it, and
# automatically rolls back from a backup if anything fails.
#
# Modes:
#   (no args)      normal check + update
#   --check-only   only report whether an update is available (no changes)
#   --force        update to the upstream HEAD even if versions match (drill/repair)
#   --help         usage
#
# Override defaults in /etc/hongguo-web-update.conf (shell variable assignments).
set -Eeuo pipefail

APP_DIR=/opt/hongguo-web
SERVICE=hongguo-web.service
STATE_DIR=/var/lib/hongguo-web
STATE_FILE="$STATE_DIR/state.json"
BACKUP_DIR=/var/backups/hongguo-web
LOG_FILE=/var/log/hongguo-web-update.log
LOCK_FILE=/run/hongguo-web-update.lock
HEALTH_URL=http://127.0.0.1:8787/health
HOME_URL=http://127.0.0.1:8787/
REPO=kid941005/hongguo-web
TRACK=release                 # release | main
KEEP_BACKUPS=5
HEALTH_RETRIES=20
HEALTH_INTERVAL=2
SKIP_SELFTEST=0
CURL_MAX_TIME=600

if [ -f /etc/hongguo-web-update.conf ]; then
  # shellcheck disable=SC1091
  . /etc/hongguo-web-update.conf
fi

DRY_RUN=0
FORCE=0
for arg in "$@"; do
  case "$arg" in
    --check-only) DRY_RUN=1 ;;
    --force)      FORCE=1 ;;
    --help|-h)    sed -n '2,20p' "$0"; exit 0 ;;
    *) echo "unknown option: $arg" >&2; exit 2 ;;
  esac
done

log()  { printf '%s %s\n' "$(date '+%Y-%m-%d %H:%M:%S %Z')" "$*" | tee -a "$LOG_FILE"; }
die()  { log "ERROR: $*"; exit 1; }
warn() { log "WARN: $*"; }

exec 9>"$LOCK_FILE"
if ! flock -n 9; then
  log "another update run holds the lock, skip"
  exit 0
fi

TMP=""
cleanup() { if [ -n "$TMP" ] && [ -d "$TMP" ]; then rm -rf "$TMP"; fi; }
trap cleanup EXIT

state_get() {
  python3 - "$STATE_FILE" "$1" <<'PY'
import json, sys
try:
    with open(sys.argv[1], encoding="utf-8") as f:
        d = json.load(f)
except Exception:
    d = {}
print(str(d.get(sys.argv[2], "") or ""))
PY
}

state_set() {
  python3 - "$STATE_FILE" "$@" <<'PY'
import json, os, sys
path = sys.argv[1]
try:
    with open(path, encoding="utf-8") as f:
        data = json.load(f)
except Exception:
    data = {}
for kv in sys.argv[2:]:
    k, v = kv.split("=", 1)
    data[k] = v
os.makedirs(os.path.dirname(path), exist_ok=True)
tmp = path + ".tmp"
with open(tmp, "w", encoding="utf-8") as f:
    json.dump(data, f, ensure_ascii=False, indent=2, sort_keys=True)
os.replace(tmp, path)
PY
}

api_get() {
  curl -fsSL --max-time 25 --retry 2 --retry-delay 3 \
    -H 'Accept: application/vnd.github+json' \
    -H 'User-Agent: hongguo-web-auto-update/1.0' "$1"
}

# dpkg --compare-versions is Debian-only; fall back to a numeric comparison so
# the updater also works on RHEL/Alpine hosts.
ver_gt() {
  if command -v dpkg >/dev/null 2>&1; then
    dpkg --compare-versions "$1" gt "$2" 2>/dev/null && return 0
    return 1
  fi
  python3 - "$1" "$2" <<'PY'
import re, sys
def p(s):
    v = [int(x) for x in re.findall(r'\d+', s)[:3]]
    return tuple((v + [0, 0, 0])[:3])
sys.exit(0 if p(sys.argv[1]) > p(sys.argv[2]) else 1)
PY
}

wait_health() {
  local i
  for ((i = 1; i <= HEALTH_RETRIES; i++)); do
    if curl -fsS --max-time 5 "$HEALTH_URL" 2>/dev/null \
       | python3 -c 'import json,sys; d=json.load(sys.stdin); sys.exit(0 if d.get("ok") is True else 1)' 2>/dev/null; then
      return 0
    fi
    sleep "$HEALTH_INTERVAL"
  done
  return 1
}

switch_to() {
  local src="$1"
  rm -rf "$APP_DIR/server" "$APP_DIR/web" "$APP_DIR/sources"
  cp -a "$src/server" "$src/web" "$src/sources" "$APP_DIR/"
  local f
  for f in README.md LICENSE compose.yaml Dockerfile; do
    if [ -f "$src/$f" ]; then cp -a "$src/$f" "$APP_DIR/"; fi
  done
  # data/ is never touched; make sure its ownership survives
  chown -R hongguo:hongguo "$APP_DIR/data" 2>/dev/null || true
}

rollback() {
  log "ERROR: new version failed verification, rolling back from $BACKUP"
  systemctl stop "$SERVICE" 2>/dev/null || true
  rm -rf "$APP_DIR/server" "$APP_DIR/web" "$APP_DIR/sources"
  tar xzf "$BACKUP" -C "$APP_DIR"
  chown -R hongguo:hongguo "$APP_DIR/data" 2>/dev/null || true
  systemctl start "$SERVICE" 2>/dev/null || true
  if wait_health; then
    log "rollback OK: service healthy on the previous version"
    state_set last_result="rolled-back" rollback_at="$(date -Iseconds)" backup="$BACKUP"
  else
    log "FATAL: rollback health check FAILED - manual intervention required, backup=$BACKUP"
    state_set last_result="rollback-failed" backup="$BACKUP"
  fi
}

mkdir -p "$STATE_DIR" "$BACKUP_DIR"

# --- bootstrap state from the installed package.json (first run) ---
if [ ! -f "$STATE_FILE" ]; then
  CUR_VER=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1], encoding="utf-8"))["version"])' "$APP_DIR/server/package.json")
  state_set version="$CUR_VER" tag="" commit="" track="$TRACK" \
            installed_at="$(date -Iseconds)" last_result="initialized"
  log "state bootstrap: version=$CUR_VER"
fi
CUR_VER=$(state_get version)
CUR_TAG=$(state_get tag)
CUR_SHA=$(state_get commit)

state_set last_check="$(date -Iseconds)"

# --- query upstream ---
case "$TRACK" in
  release)
    if ! REL_JSON=$(api_get "https://api.github.com/repos/$REPO/releases/latest"); then
      warn "GitHub releases/latest unavailable (network or rate limit), skip this round"
      state_set last_result="check-failed"
      exit 0
    fi
    read -r TAG LATEST_VER PRE <<<"$(printf '%s' "$REL_JSON" | python3 -c '
import json, sys
d = json.load(sys.stdin)
tag = d.get("tag_name", "") or ""
ver = tag[1:] if tag.startswith("v") else tag
print(tag, ver, "1" if d.get("prerelease") else "0")')"
    [ -n "$TAG" ] || { warn "no tag_name in API response, skip"; state_set last_result="check-failed"; exit 0; }
    if [ "$PRE" = "1" ]; then
      log "latest release $TAG is a prerelease, skip"
      state_set last_result="skipped-prerelease"
      exit 0
    fi
    DOWNLOAD_URL="https://codeload.github.com/$REPO/tar.gz/refs/tags/$TAG"
    SHA=""
    ;;
  main)
    if ! REF_JSON=$(api_get "https://api.github.com/repos/$REPO/commits/main"); then
      warn "GitHub commits/main unavailable, skip this round"
      state_set last_result="check-failed"
      exit 0
    fi
    SHA=$(printf '%s' "$REF_JSON" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("sha",""))')
    [ -n "$SHA" ] || { warn "no sha in API response, skip"; state_set last_result="check-failed"; exit 0; }
    TAG="main"
    LATEST_VER="$CUR_VER"
    DOWNLOAD_URL="https://codeload.github.com/$REPO/tar.gz/refs/heads/main"
    ;;
  *)
    die "TRACK must be release or main (got: $TRACK)"
    ;;
esac

# --- decide whether to update ---
NEED=0
if [ "$TRACK" = "release" ]; then
  if ! ver_gt "$LATEST_VER" "$CUR_VER"; then
    if ver_gt "$CUR_VER" "$LATEST_VER"; then
      log "upstream $TAG ($LATEST_VER) is older than installed $CUR_VER, no downgrade"
      state_set last_result="upstream-older"
      exit 0
    fi
    [ "$FORCE" -eq 1 ] && NEED=1
  else
    NEED=1
  fi
else
  [ "$SHA" != "$CUR_SHA" ] && NEED=1
  [ "$FORCE" -eq 1 ] && NEED=1
fi

if [ "$NEED" -eq 0 ]; then
  log "up to date: installed=$CUR_VER upstream=$TAG ($LATEST_VER)"
  state_set last_result="up-to-date" last_upstream="$TAG"
  exit 0
fi

if [ "$DRY_RUN" -eq 1 ]; then
  log "UPDATE_AVAILABLE installed=$CUR_VER upstream=$TAG ($LATEST_VER) track=$TRACK"
  exit 0
fi
[ "$FORCE" -eq 1 ] && log "--force: rehearsing full update pipeline to $TAG"
log "update start: $CUR_VER -> $TAG ($LATEST_VER), track=$TRACK"

# --- download + structural validation in a staging directory ---
TMP=$(mktemp -d /tmp/hongguo-update.XXXXXX)
mkdir -p "$TMP/src"
if [ "$TRACK" = "release" ]; then
  FALLBACK_URL="https://github.com/$REPO/archive/refs/tags/$TAG.tar.gz"
else
  FALLBACK_URL="https://github.com/$REPO/archive/refs/heads/main.tar.gz"
fi
ARCHIVE_OK=0
for URL in "$DOWNLOAD_URL" "$FALLBACK_URL"; do
  : > "$TMP/src.tar.gz"
  log "downloading $URL"
  if curl -fsSL --max-time "$CURL_MAX_TIME" --retry 2 --retry-delay 5 \
       --retry-all-errors -o "$TMP/src.tar.gz" "$URL" 2>>"$TMP/curl.log" \
     && tar tzf "$TMP/src.tar.gz" >/dev/null 2>&1; then
    ARCHIVE_OK=1
    break
  fi
  warn "archive from $URL incomplete or unavailable ($(du -h "$TMP/src.tar.gz" | cut -f1)), trying fallback"
done
if [ "$ARCHIVE_OK" -ne 1 ]; then
  tail -5 "$TMP/curl.log" 2>/dev/null | tee -a "$LOG_FILE" || true
  warn "download failed from all mirrors, skip this round (live app untouched)"
  state_set last_result="download-failed"
  exit 0
fi
tar xzf "$TMP/src.tar.gz" -C "$TMP/src" --strip-components=1
[ -f "$TMP/src/server/index.mjs" ] && [ -f "$TMP/src/server/package.json" ] \
  && [ -f "$TMP/src/web/index.html" ] && [ -d "$TMP/src/sources/builtin" ] \
  || { state_set last_result="archive-invalid"; die "archive layout invalid (missing server/index.mjs, web/index.html or sources/builtin)"; }
NEW_VER=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1], encoding="utf-8"))["version"])' "$TMP/src/server/package.json")
log "downloaded $(du -h "$TMP/src.tar.gz" | cut -f1), package version=$NEW_VER"

# --- syntax check + deps + offline selftest, all before touching the live app ---
# NOTE: npm install must run before selftest: staging has no node_modules yet and
# the ESM modules (provider.mjs etc.) import axios at load time.
while IFS= read -r f; do
  node --check "$f" >/dev/null 2>&1 \
    || { state_set last_result="syntax-failed"; die "syntax check failed: ${f#$TMP/src/}"; }
done < <(find "$TMP/src/server" -type f \( -name '*.mjs' -o -name '*.cjs' \) -print)
log "syntax check OK"

if ! npm --prefix "$TMP/src/server" install --omit=dev --no-audit --no-fund > "$TMP/npm.log" 2>&1; then
  tail -20 "$TMP/npm.log" | tee -a "$LOG_FILE"
  state_set last_result="deps-failed"
  die "npm install failed, update aborted (live app untouched)"
fi
log "production dependencies installed in staging"

if [ "$SKIP_SELFTEST" -ne 1 ]; then
  (cd "$TMP/src" && node server/selftest.mjs > "$TMP/selftest.log" 2>&1) \
    || { tail -20 "$TMP/selftest.log" | tee -a "$LOG_FILE"; state_set last_result="selftest-failed"; die "offline selftest failed, update aborted (live app untouched)"; }
  tail -1 "$TMP/selftest.log" | tee -a "$LOG_FILE"
fi

# --- backup live code (includes node_modules, excludes data/) ---
BACKUP="$BACKUP_DIR/${CUR_VER}-$(date +%Y%m%d-%H%M%S).tar.gz"
BAK_ITEMS=(server web sources)
for f in README.md LICENSE compose.yaml Dockerfile; do
  [ -f "$APP_DIR/$f" ] && BAK_ITEMS+=("$f")
done
tar czf "$BACKUP" -C "$APP_DIR" "${BAK_ITEMS[@]}"
log "backup created: $BACKUP ($(du -h "$BACKUP" | cut -f1))"

# --- swap, restart, verify; rollback on any failure ---
if ! { systemctl stop "$SERVICE" \
       && switch_to "$TMP/src" \
       && systemctl start "$SERVICE" \
       && wait_health \
       && curl -fsS --max-time 10 -o /dev/null "$HOME_URL"; }; then
  rollback
  exit 1
fi

HEALTH=$(curl -fsS --max-time 5 "$HEALTH_URL" 2>/dev/null || echo '(health body unavailable)')
log "update OK: $HEALTH"
state_set version="$NEW_VER" tag="$TAG" commit="$SHA" previous_version="$CUR_VER" \
          last_update="$(date -Iseconds)" last_result="updated" backup="$BACKUP" last_upstream="$TAG"

# --- keep only the most recent backups ---
ls -1t "$BACKUP_DIR"/*.tar.gz 2>/dev/null | tail -n +$((KEEP_BACKUPS + 1)) | xargs -r rm -f || true
log "done; retained backups: $(ls -1 "$BACKUP_DIR"/*.tar.gz 2>/dev/null | wc -l)"
exit 0
