#!/usr/bin/env bash
# deploy/lib/common.sh — shared helpers for the installers in this repository.
#
# This file is SOURCED by install-*.sh (never executed on its own). Callers are
# expected to run `set -Eeuo pipefail` and as root before sourcing it.
#
# It provides:
#   * Linux / CPU architecture / glibc / memory detection
#   * a machine-sized memory profile (cgroup limits + app-level cache limits)
#   * download / archive helpers
#   * systemd unit, oneshot service and rolling 2-hour timer generators

# ---------------------------------------------------------------- logging ---
hlog()  { printf '[%s] %s\n' "$(date '+%F %T')" "$*"; }
hwarn() { printf '[%s] WARN: %s\n' "$(date '+%F %T')" "$*" >&2; }
hdie()  { printf '[%s] ERROR: %s\n' "$(date '+%F %T')" "$*" >&2; exit 1; }
hneed() { command -v "$1" >/dev/null 2>&1 || hdie "缺少命令: $1"; }

hroot() { [ "$(id -u)" -eq 0 ] || hdie '安装必须以 root 运行（sudo bash ...）'; }

# ------------------------------------------------------ platform detection --
# Results: HG_KERNEL HG_OS_ID HG_OS_VER HG_ARCH HG_BITS HG_GLIBC HG_GLIBC_OLD
detect_platform() {
  HG_KERNEL=$(uname -s)
  [ "$HG_KERNEL" = "Linux" ] || hdie "只支持 Linux 主机（当前: $HG_KERNEL）"

  HG_OS_ID=unknown
  HG_OS_VER=unknown
  if [ -r /etc/os-release ]; then
    # shellcheck disable=SC1091
    . /etc/os-release 2>/dev/null || true
    HG_OS_ID=${ID:-unknown}
    HG_OS_VER=${VERSION_ID:-unknown}
  fi

  local m
  m=$(uname -m | tr '[:upper:]' '[:lower:]')
  case "$m" in
    x86_64|amd64)              HG_ARCH=x86_64; HG_BITS=64 ;;
    aarch64|arm64)             HG_ARCH=aarch64; HG_BITS=64 ;;
    armv7l|armv6l|armhf|arm)   HG_ARCH=armv7l;  HG_BITS=32 ;;
    *) hdie "不支持的 CPU 架构: $m（支持 x86_64 / aarch64 / armv7l）" ;;
  esac

  HG_GLIBC=0
  HG_GLIBC_OLD=0
  if command -v ldd >/dev/null 2>&1; then
    HG_GLIBC=$(ldd --version 2>&1 | head -1 | grep -oE '[0-9]+\.[0-9]+' | tail -1 || true)
    [ -n "$HG_GLIBC" ] || HG_GLIBC=0
  fi
  # Node 26 official linux binaries need glibc >= 2.28; older distro => -node24 asset.
  if [ "$HG_GLIBC" != 0 ]; then
    local maj min
    maj=${HG_GLIBC%%.*}
    min=${HG_GLIBC#*.}
    if [ "$maj" -lt 2 ] || { [ "$maj" -eq 2 ] && [ "$min" -lt 28 ]; }; then
      HG_GLIBC_OLD=1
    fi
  fi

  hlog "主机: $HG_OS_ID $HG_OS_VER / $HG_ARCH / ${HG_BITS}bit / glibc=${HG_GLIBC}"
  if [ "$HG_OS_ID" = alpine ]; then
    hwarn 'musl 系统无法直接运行官方 glibc Node 二进制；请安装 gcompat/libc6-compat，或改用 kid-web 源码版'
  fi
}

# ------------------------------------------------------------ memory plan --
# Four profiles sized from MemTotal. Values are deliberately conservative: a
# cgroup cap only ever kills the single service, never sshd / the whole box.
#
#   profile  MemTotal     MemoryHigh  MemoryMax  node heap  cache/img  SDC soft/hard
#   tiny     < 1GiB       448M        560M       192M       32/16M     350/560M
#   small    1-2GiB       768M        960M       384M       64/32M     560/700M
#   medium   2-4GiB       1280M       1600M      768M       128/64M    900/1100M
#   normal   >= 4GiB      2048M       2560M      1536M      192/96M    1400/1800M
#
# Results: HG_MEM_TOTAL_KB HG_PROFILE HG_APP_HIGH HG_APP_MAX HG_NODE_HEAP_MB
#          HG_CACHE_MB HG_IMG_CACHE_MB HG_CACHE_FILES HG_DOWNLOAD_CONCURRENCY
#          HG_SDC_SOFT_KB HG_SDC_HARD_KB
detect_memory() {
  local total
  total=$(awk '/^MemTotal:/{print $2; exit}' /proc/meminfo 2>/dev/null || echo 0)
  [[ "$total" =~ ^[0-9]+$ ]] && [ "$total" -gt 0 ] \
    || hdie '无法读取 /proc/meminfo 的 MemTotal'
  HG_MEM_TOTAL_KB=$total

  local high max heap cache img files conc soft hard
  if [ "$total" -lt 1048576 ]; then
    HG_PROFILE=tiny;    high=448;  max=560;  heap=192;  cache=32;  img=16; files=10; conc=1; soft=350;  hard=560
  elif [ "$total" -lt 2097152 ]; then
    HG_PROFILE=small;   high=768;  max=960;  heap=384;  cache=64;  img=32; files=20; conc=1; soft=560;  hard=700
  elif [ "$total" -lt 4194304 ]; then
    HG_PROFILE=medium;  high=1280; max=1600; heap=768;  cache=128; img=64; files=30; conc=2; soft=900;  hard=1100
  else
    HG_PROFILE=normal;  high=2048; max=2560; heap=1536; cache=192; img=96; files=40; conc=2; soft=1400; hard=1800
  fi

  # Never let one app eat the whole machine: keep 256 MiB (small devices) or
  # 512 MiB (medium+) for the kernel, sshd and the updater itself.
  local reserve=262144
  [ "$total" -ge 4194304 ] && reserve=524288
  local cap_mb=$(( (total - reserve) / 1024 ))
  [ "$cap_mb" -lt 192 ] && cap_mb=192
  [ "$max" -gt "$cap_mb" ] && max=$cap_mb
  local high_cap=$(( max * 4 / 5 ))
  [ "$high" -gt "$high_cap" ] && high=$high_cap
  [ "$high" -lt 128 ] && high=128
  # Heap must stay below the cgroup ceiling, leaving room for buffers/threads.
  local heap_cap=$(( max * 3 / 5 ))
  [ "$heap" -gt "$heap_cap" ] && heap=$heap_cap
  [ "$heap" -lt 96 ] && heap=96

  HG_APP_HIGH="${high}M"
  HG_APP_MAX="${max}M"
  HG_NODE_HEAP_MB=$heap
  HG_CACHE_MB=$cache
  HG_IMG_CACHE_MB=$img
  HG_CACHE_FILES=$files
  HG_DOWNLOAD_CONCURRENCY=$conc
  HG_SDC_SOFT_KB=$(( soft * 1024 ))
  HG_SDC_HARD_KB=$(( hard * 1024 ))

  hlog "内存档位: $HG_PROFILE / $((total / 1024))MiB total -> MemoryHigh=$HG_APP_HIGH MemoryMax=$HG_APP_MAX node-heap=${heap}M"
}

# ------------------------------------------------------------- archive I/O --
hdownload() {
  local url=$1 out=$2 timeout=${3:-900}
  hneed curl
  hlog "下载: $url"
  curl -fL --connect-timeout 20 --max-time "$timeout" --retry 3 --retry-delay 5 \
    -o "$out" "$url" || hdie "下载失败: $url"
  [ -s "$out" ] || hdie "下载结果为空: $url"
}

hzip_list() { hneed unzip; unzip -Z1 "$1"; }

hzip_extract() {
  hneed unzip
  hlog "解压: $(basename "$1") -> $2"
  unzip -q -o "$1" -d "$2" || hdie "解压失败: $1"
}

# Semver-ish comparison, independent of dpkg (works on RHEL/Alpine too).
hver_gt() {
  python3 - "$1" "$2" <<'PY'
import re, sys
def parts(s):
    v = [int(x) for x in re.findall(r'\d+', s)[:3]]
    return tuple((v + [0, 0, 0])[:3])
sys.exit(0 if parts(sys.argv[1]) > parts(sys.argv[2]) else 1)
PY
}

# ---------------------------------------------------------- systemd helpers --
# A rolling timer: fires 10 min after boot, then 2 h after every previous run.
# Persistent oneshot + flock in each updater means a missed slot is harmless.
hinstall_timer() {
  local name=$1 service=$2 interval=${3:-2h}
  cat > "/etc/systemd/system/$name.timer" <<EOF
[Unit]
Description=Auto update for $name (every $interval)

[Timer]
OnBootSec=10min
OnUnitActiveSec=$interval
AccuracySec=1min
RandomizedDelaySec=5min
Unit=$service

[Install]
WantedBy=timers.target
EOF
  chmod 0644 "/etc/systemd/system/$name.timer"
}

hinstall_oneshot() {
  local name=$1 exec=$2 timeout=${3:-1800}
  cat > "/etc/systemd/system/$name.service" <<EOF
[Unit]
Description=$name update check
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=$exec
TimeoutStartSec=$timeout
Nice=10
StandardOutput=journal
StandardError=journal
SyslogIdentifier=$name
EOF
  chmod 0644 "/etc/systemd/system/$name.service"
}

# kind: node | sdc | plain
hmemory_dropin() {
  local unit=$1 kind=$2 extra_env=${3:-}
  local d="/etc/systemd/system/$unit.d"
  mkdir -p "$d"
  {
    printf '[Service]\n'
    printf '# Managed by hongguo-update/deploy — memory guard for %s\n' "$unit"
    printf 'MemoryHigh=%s\n' "$HG_APP_HIGH"
    printf 'MemoryMax=%s\n' "$HG_APP_MAX"
    printf 'OOMPolicy=stop\n'
    printf 'Restart=on-failure\n'
    printf 'RestartSec=5s\n'
    printf 'Environment=MALLOC_ARENA_MAX=2\n'
    printf 'Environment=MALLOC_TRIM_THRESHOLD_=131072\n'
    case "$kind" in
      node) printf 'Environment=NODE_OPTIONS=--max-old-space-size=%s\n' "$HG_NODE_HEAP_MB" ;;
      sdc)  printf '# ShortDramaCat guard thresholds live in /etc/shortdramacat-update.conf\n' ;;
    esac
    [ -n "$extra_env" ] && printf '%s\n' "$extra_env"
  } > "$d/10-memory.conf"
  chmod 0644 "$d/10-memory.conf"
}

hsysctl_oom() {
  cat > /etc/sysctl.d/99-hongguo-deploy-oom.conf <<'EOF'
# Earlier swap/reclaim so a memory spike never turns into a host-wide OOM.
vm.swappiness=100
vm.page-cluster=0
vm.watermark_scale_factor=100
EOF
  sysctl -p /etc/sysctl.d/99-hongguo-deploy-oom.conf >/dev/null 2>&1 \
    || hwarn 'sysctl 应用失败（不影响 cgroup 保护）'
}

hhealthy() {
  local url=$1 tries=${2:-20}
  local i
  for ((i = 1; i <= tries; i++)); do
    curl -fsS --max-time 3 "$url" >/dev/null 2>&1 && return 0
    sleep 1
  done
  return 1
}

hsummary() {
  printf '\n===== 安装完成 =====\n'
  printf '%s\n' "$@"
  printf '\n'
}
