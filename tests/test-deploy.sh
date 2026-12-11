#!/usr/bin/env bash
# test-deploy.sh — offline validation for deploy/ scripts (no system changes).
#
#   bash tests/test-deploy.sh
#
# Covers: shell syntax, OS/arch detection, glibc selection, memory profiles,
# version ordering and every installer's --dry-run path (via stubs).
set -Eeuo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
PASS=0
FAIL=0

ok()   { printf '  ok   %s\n' "$1"; PASS=$((PASS + 1)); }
bad()  { printf '  FAIL %s\n' "$1"; FAIL=$((FAIL + 1)); }
check() { if "$@"; then ok "$*"; else bad "$*"; fi; }
contains() { local needle=$1; shift; local out; out=$("$@" 2>&1) || return 1; [[ "$out" == *"$needle"* ]]; }
eq()   { [ "$1" = "$2" ] || { printf '       expected=%s actual=%s\n' "$2" "$1"; return 1; }; }

printf '== 1. syntax ==\n'
while IFS= read -r f; do
  if bash -n "$f"; then ok "bash -n ${f#$ROOT/}"; else bad "bash -n ${f#$ROOT/}"; fi
done < <(find "$ROOT" -type f \( -name '*.sh' \) -not -path '*/.git/*' | sort)

printf '\n== 2. helpers with stubs ==\n'
TEST_ARCH=x86_64
TEST_GLIBC=2.36
TEST_MEM_KB=2097152
uname() { [ "${1:-}" = '-s' ] && printf 'Linux\n' || printf '%s\n' "$TEST_ARCH"; }
ldd()   { printf 'ldd (GNU libc) %s\n' "$TEST_GLIBC"; }
awk()   { case "$*" in *MemTotal*) printf '%s\n' "$TEST_MEM_KB" ;; *) command awk "$@" ;; esac; }
id()    { [ "${1:-}" = '-u' ] && printf '0\n' || command id "$@"; }
systemctl() { :; }
unzip() { :; }
flock() { :; }
curl()  { :; }
export -f uname ldd awk id systemctl unzip flock curl
export TEST_ARCH TEST_GLIBC TEST_MEM_KB

# shellcheck disable=SC1091
. "$ROOT/deploy/lib/common.sh"

detect_platform >/dev/null
eq "$HG_ARCH" x86_64 && ok 'detect arch x86_64'
eq "$HG_GLIBC_OLD" 0 && ok 'glibc 2.36 -> modern bundle'

TEST_GLIBC=2.27
detect_platform >/dev/null
eq "$HG_GLIBC_OLD" 1 && ok 'glibc 2.27 -> -node24 bundle'

TEST_ARCH=armv7l
detect_platform >/dev/null
eq "$HG_ARCH" armv7l && ok 'detect arch armv7l'

TEST_MEM_KB=524288
detect_memory >/dev/null
eq "$HG_PROFILE" tiny && ok '512 MiB -> tiny profile'
eq "$HG_APP_MAX" 256M && ok 'tiny MemoryMax capped to 256M on a 512MiB host'

TEST_MEM_KB=1572864
detect_memory >/dev/null
eq "$HG_PROFILE" small && ok '1.5 GiB -> small profile'
eq "$HG_NODE_HEAP_MB" 384 && ok 'small node heap=384M'

TEST_MEM_KB=4194304
detect_memory >/dev/null
eq "$HG_PROFILE" normal && ok '4 GiB -> normal profile'
eq "$HG_SDC_SOFT_KB" 1433600 && ok 'normal SDC soft=1400M'

check hver_gt 1.4.0 1.3.9
if hver_gt 1.3.9 1.4.0; then bad 'hver_gt 1.3.9 1.4.0 (should be false)'; else ok 'hver_gt 1.3.9 1.4.0 false'; fi

printf '\n== 3. installer dry-runs ==\n'
TEST_ARCH=x86_64; TEST_GLIBC=2.36; TEST_MEM_KB=2097152
if contains 'Linux-x64.zip' bash "$ROOT/deploy/install.sh" sunnysky-web --dry-run --port 8123; then
  ok 'sunnysky dry-run picks Linux-x64.zip'
else bad 'sunnysky dry-run picks Linux-x64.zip'; fi
if contains 'v1.4.7' bash "$ROOT/deploy/install.sh" sunnysky-web --dry-run --port 8123; then
  ok 'sunnysky dry-run shows fork player-settings guard'
else bad 'sunnysky dry-run shows fork player-settings guard'; fi
if contains 'track=release' bash "$ROOT/deploy/install.sh" kid-web --dry-run --port 9000; then
  ok 'kid-web dry-run'
else bad 'kid-web dry-run'; fi
if contains 'x86_64-linux' bash "$ROOT/deploy/install.sh" shortdramabox --dry-run; then
  ok 'shortdramabox dry-run picks x86_64 asset'
else bad 'shortdramabox dry-run picks x86_64 asset'; fi

TEST_ARCH=armv7l; TEST_GLIBC=2.31; TEST_MEM_KB=1048576
if contains 'Linux-arm-node24.zip' bash "$ROOT/deploy/install.sh" sunnysky-web --dry-run --allow-qemu; then
  ok 'armv7l + old glibc -> Linux-arm-node24.zip'
else bad 'armv7l + old glibc -> Linux-arm-node24.zip'; fi
if bash "$ROOT/deploy/install.sh" sunnysky-web --dry-run >/dev/null 2>&1; then
  bad 'armv7l without --allow-qemu must fail'
else ok 'armv7l without --allow-qemu rejected'; fi
if contains 'qemu' bash "$ROOT/deploy/install.sh" shortdramabox --dry-run; then
  ok 'armv7l shortdramabox -> qemu'
else bad 'armv7l shortdramabox -> qemu'; fi

printf '\n== 4. fork player-settings guard ==\n'
# shellcheck disable=SC1091
. "$ROOT/deploy/lib/fork-guard.sh"

FG=$(mktemp -d /tmp/hg-fork-guard.XXXXXX)
mkdir -p "$FG/upstream/web" "$FG/fork/web" "$FG/patch/web" \
         "$FG/current/web" "$FG/t1/web" "$FG/t2/web" "$FG/t3/web"

# 最小 fixture：上游原版不含任何设置标记；fork 版含全部必需标记
printf '<html>upstream</html>\n' > "$FG/upstream/web/index.html"
printf '/* upstream */\n'          > "$FG/upstream/web/styles.css"
printf '// upstream\n'             > "$FG/upstream/web/app.js"
cat > "$FG/fork/web/app.js" <<'EOF'
const hg_player_pref = 'hg_player_pref';
function streamQualityParam() { return ''; }
function applyVideoPrefs() {}
EOF
cat > "$FG/fork/web/index.html" <<'EOF'
<button id="settingsBtn"></button>
<select id="setQuality"></select>
<select id="setSpeed"></select>
EOF
cat > "$FG/fork/web/styles.css" <<'EOF'
.set-group { display: grid; }
.set-control { display: block; }
EOF
for d in current t1 t2 t3; do cp -a "$FG/fork/web/." "$FG/$d/web/"; done
for d in t1 t2 t3; do cp -a "$FG/upstream/web/." "$FG/$d/web/"; done

FORK_PATCH_DIR="$FG/patch"
FORK_PATCH_OFFLINE=1
FORK_PATCH_STRICT=1
FORK_PATCH_REFRESH=0

if hg_fork_guard_verify "$FG/upstream" 2>/dev/null; then
  bad 'upstream bundle must NOT pass verify'
else ok 'upstream bundle has no player settings'; fi
if hg_fork_guard_verify "$FG/fork" 2>/dev/null; then
  ok 'fork bundle passes verify'
else bad 'fork bundle passes verify'; fi

# 1) 离线时从当前线上版本延续设置，并填充持久缓存
if hg_fork_guard_apply "$FG/t1" "$FG/current" >/dev/null 2>&1; then
  ok 'apply from current (offline)'
else bad 'apply from current (offline)'; fi
if hg_fork_guard_verify "$FG/t1" 2>/dev/null; then
  ok 'target now has player settings'
else bad 'target now has player settings'; fi
if hg_fork_guard_verify "$FORK_PATCH_DIR" 2>/dev/null; then
  ok 'patch cache populated'
else bad 'patch cache populated'; fi

# 2) 严格模式：无缓存 + 无 current + 离线 -> 必须拒绝，且目标不被改动
EMPTY=$(mktemp -d /tmp/hg-fork-empty.XXXXXX)
FORK_PATCH_DIR="$EMPTY"
if hg_fork_guard_apply "$FG/t2" '' >/dev/null 2>&1; then
  bad 'strict mode must refuse without patch'
else ok 'strict mode refuses without patch'; fi
if hg_fork_guard_verify "$FG/t2" 2>/dev/null; then
  bad 'refused target must stay untouched'
else ok 'refused target stays untouched'; fi

# 3) 缓存就绪后，离线且无 current 也能注入
FORK_PATCH_DIR="$FG/patch"
if hg_fork_guard_apply "$FG/t3" '' >/dev/null 2>&1 \
   && hg_fork_guard_verify "$FG/t3" 2>/dev/null; then
  ok 'apply from cache (offline, no current)'
else bad 'apply from cache (offline, no current)'; fi

# 4) 字幕代码残留说明拿错了版本
printf 'function parseSubtitles(){}\n' >> "$FG/fork/web/app.js"
if hg_fork_guard_verify "$FG/fork" 2>/dev/null; then
  bad 'subtitle leftover must fail verify'
else ok 'subtitle leftover rejected'; fi

# 5) 非严格模式仅告警降级，目标保持上游原版
FORK_PATCH_DIR="$EMPTY"; FORK_PATCH_STRICT=0
cp -a "$FG/upstream/web/." "$FG/t2/web/"
if hg_fork_guard_apply "$FG/t2" '' >/dev/null 2>&1; then
  ok 'non-strict degrades with warning'
else bad 'non-strict degrades with warning'; fi
FORK_PATCH_STRICT=1

if contains 'repo=' hg_fork_guard_info; then ok 'hg_fork_guard_info'; else bad 'hg_fork_guard_info'; fi

# 6) 安装脚本与更新脚本确实接入了保护
if grep -q 'hg_fork_guard_apply' "$ROOT/deploy/install-sunnysky-web.sh" \
   && grep -q 'hg_fork_guard_apply' "$ROOT/deploy/sunnysky-web-update.sh" \
   && grep -q 'hg_fork_guard_verify' "$ROOT/deploy/sunnysky-web-update.sh" \
   && grep -q 'hongguo-fork-guard.sh' "$ROOT/deploy/install-sunnysky-web.sh"; then
  ok 'installer + updater wired to guard'
else bad 'installer + updater wired to guard'; fi

rm -rf "$FG" "$EMPTY"
FORK_PATCH_DIR=''

printf '\n== result: %d passed, %d failed ==\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
