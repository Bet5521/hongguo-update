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

printf '\n== result: %d passed, %d failed ==\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
