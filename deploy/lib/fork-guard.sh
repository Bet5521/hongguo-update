#!/usr/bin/env bash
# deploy/lib/fork-guard.sh
#
# 保护 Bet5521/hongguo-web fork 的「播放器全局设置」（默认清晰度 / 播放倍速）
# 不被上游官方发行包覆盖。
#
# 背景：sunnysky123/hongguo-web 的 Releases 发行包里 web/ 三文件是上游原版，
# 不含 fork 新增的播放器设置。本仓库的安装器 / 更新器采用「版本化目录 + 软链」，
# 每次都会全新复制发行包，若不处理，设置功能会被直接抹掉。
#
# 做法：在切换线上入口之前，把 fork 版本的三份前端文件注入新版本目录，并校验
# 关键标记；切换后再校验一次。任何一步失败都中止（strict 模式，默认开启）——
# 宁可不更新，也绝不丢设置。
#
# 被 source 的位置：
#   deploy/install-sunnysky-web.sh       仓库内相对路径
#   deploy/sunnysky-web-update.sh        安装后的 /usr/local/lib/hongguo-fork-guard.sh
#
# 可覆盖变量（写进 /etc/hongguo-sunnysky-update.conf 或用环境变量）：
#   FORK_REPO            fork 仓库          默认 Bet5521/hongguo-web
#   FORK_REF             fork tag / 分支    默认 v1.4.7
#   FORK_PATCH_DIR       补丁缓存目录       默认 $DATA_DIR/fork-patch
#   FORK_PATCH_OFFLINE   1 = 禁止联网       默认 0
#   FORK_PATCH_STRICT    1 = 失败即中止     默认 1（强烈建议保持 1）
#   FORK_PATCH_REFRESH   1 = 强制联网刷新   默认 0
#
# 对外函数：
#   hg_fork_guard_apply <target_dir> [current_dir]   注入补丁，成功返回 0
#   hg_fork_guard_verify <dir>                       校验设置标记，成功返回 0
#   hg_fork_guard_info                               打印当前配置
#
# 本文件只定义变量与函数，不执行任何 IO；可安全被 source。

FORK_REPO="${FORK_REPO:-Bet5521/hongguo-web}"
FORK_REF="${FORK_REF:-v1.4.7}"
FORK_PATCH_DIR="${FORK_PATCH_DIR:-${DATA_DIR:-/var/lib/hongguo-web-sunnysky}/fork-patch}"
FORK_PATCH_OFFLINE="${FORK_PATCH_OFFLINE:-0}"
FORK_PATCH_STRICT="${FORK_PATCH_STRICT:-1}"
FORK_PATCH_REFRESH="${FORK_PATCH_REFRESH:-0}"

# 与上游同名、但含 fork 播放器设置的三份前端文件
FORK_WEB_FILES=(web/index.html web/styles.css web/app.js)

hg_fork_log()  { printf '[fork-guard] %s\n' "$*"; }
hg_fork_warn() { printf '[fork-guard] WARN: %s\n' "$*" >&2; }

hg_fork_guard_info() {
  printf 'repo=%s ref=%s patch_dir=%s offline=%s strict=%s refresh=%s' \
    "$FORK_REPO" "$FORK_REF" "$FORK_PATCH_DIR" \
    "$FORK_PATCH_OFFLINE" "$FORK_PATCH_STRICT" "$FORK_PATCH_REFRESH"
}

# 校验一个安装根目录里的播放器设置是否完好。
# 必需标记覆盖：清晰度/倍速逻辑、设置面板 DOM、设置面板样式；
# 同时禁止字幕代码残留（v1.4.7 起已移除字幕设置）。
hg_fork_guard_verify() {
  local root=$1 rel m
  local -a need
  [ -d "$root/web" ] || return 1
  for rel in "${FORK_WEB_FILES[@]}"; do
    [ -f "$root/$rel" ] || return 1
  done

  need=(streamQualityParam applyVideoPrefs hg_player_pref)
  for m in "${need[@]}"; do
    grep -qF -- "$m" "$root/web/app.js" || return 1
  done
  need=('id="setQuality"' 'id="setSpeed"' 'id="settingsBtn"')
  for m in "${need[@]}"; do
    grep -qF -- "$m" "$root/web/index.html" || return 1
  done
  need=('.set-group {' '.set-control {')
  for m in "${need[@]}"; do
    grep -qF -- "$m" "$root/web/styles.css" || return 1
  done

  # 字幕功能已移除；出现字幕代码说明拿错了版本
  if grep -qE 'parseSubtitles|subtitleOverlay|setSub' "$root/web/app.js" 2>/dev/null; then
    return 1
  fi
  return 0
}

# 从 fork 仓库下载源码 tarball，提取三份前端文件到持久缓存。
# 缓存放在版本目录之外，更新时不会被清理；一次拉取后后续更新可完全离线。
hg_fork_patch_fetch() {
  local tmp ref_path url ok=0 rel
  command -v curl >/dev/null 2>&1 || { hg_fork_warn '缺少 curl，无法拉取补丁'; return 1; }
  command -v tar >/dev/null 2>&1 || { hg_fork_warn '缺少 tar，无法解包补丁'; return 1; }
  [ "$FORK_PATCH_OFFLINE" = 1 ] && { hg_fork_warn '离线模式，跳过联网'; return 1; }

  if [[ "$FORK_REF" == v* ]]; then
    ref_path="refs/tags/$FORK_REF"
  else
    ref_path="refs/heads/$FORK_REF"
  fi
  tmp=$(mktemp -d /tmp/hg-fork-patch.XXXXXX) || return 1

  local url1="https://codeload.github.com/$FORK_REPO/tar.gz/$ref_path"
  local url2="https://github.com/$FORK_REPO/archive/$ref_path.tar.gz"
  for url in "$url1" "$url2"; do
    hg_fork_log "下载 fork 补丁: $url"
    if curl -fsSL --connect-timeout 15 --max-time 180 --retry 2 --retry-delay 3 \
         -o "$tmp/fork.tar.gz" "$url" 2>/dev/null \
       && [ -s "$tmp/fork.tar.gz" ] \
       && tar xzf "$tmp/fork.tar.gz" -C "$tmp" --strip-components=1 2>/dev/null \
       && [ -f "$tmp/web/app.js" ]; then
      ok=1
      break
    fi
    hg_fork_warn "下载失败，尝试下一个源"
  done

  if [ "$ok" -ne 1 ]; then
    rm -rf "$tmp"
    return 1
  fi

  mkdir -p "$FORK_PATCH_DIR/web"
  ok=1
  for rel in "${FORK_WEB_FILES[@]}"; do
    if [ ! -f "$tmp/$rel" ]; then ok=0; break; fi
    cp -a "$tmp/$rel" "$FORK_PATCH_DIR/$rel" || { ok=0; break; }
  done
  if [ "$ok" -eq 1 ] && hg_fork_guard_verify "$FORK_PATCH_DIR"; then
    printf 'repo=%s\nref=%s\nfetched=%s\n' \
      "$FORK_REPO" "$FORK_REF" "$(date -Iseconds)" > "$FORK_PATCH_DIR/PATCH_INFO"
    hg_fork_log "补丁缓存就绪: $FORK_PATCH_DIR ($FORK_REPO@$FORK_REF)"
  else
    ok=0
    hg_fork_warn '下载到的前端文件未通过校验，缓存不更新'
  fi
  rm -rf "$tmp"
  [ "$ok" -eq 1 ]
}

# 把 fork 播放器设置注入目标版本目录。
#   优先级：持久缓存 -> 当前线上版本（离线延续）-> 联网拉取 fork 补丁
#   全部失败且 strict=1 时返回 1，调用方应中止切换（线上代码保持不变）。
hg_fork_guard_apply() {
  local target=$1 current=${2:-} src='' rel
  [ -d "$target/web" ] || { hg_fork_warn "目标目录缺少 web/: $target"; return 1; }

  if [ "$FORK_PATCH_REFRESH" != 1 ] && hg_fork_guard_verify "$FORK_PATCH_DIR" 2>/dev/null; then
    src="$FORK_PATCH_DIR"
  fi

  if [ -z "$src" ] && [ -n "$current" ] && [ -d "$current" ] \
     && hg_fork_guard_verify "$current" 2>/dev/null; then
    src="$current"
    hg_fork_log "从当前线上版本延续播放器设置: $current"
  fi

  if [ -z "$src" ] && hg_fork_patch_fetch; then
    src="$FORK_PATCH_DIR"
  fi

  if [ -z "$src" ]; then
    if [ "$FORK_PATCH_STRICT" = 1 ]; then
      hg_fork_warn '无法获得 fork 播放器设置补丁；严格模式中止，线上代码保持不变'
      return 1
    fi
    hg_fork_warn '非严格模式：保留上游原版 web/（播放器设置会丢失，不建议）'
    return 0
  fi

  mkdir -p "$target/web"
  for rel in "${FORK_WEB_FILES[@]}"; do
    [ -f "$src/$rel" ] || { hg_fork_warn "补丁缺少 $rel"; return 1; }
    cp -a "$src/$rel" "$target/$rel" || { hg_fork_warn "写入失败: $rel"; return 1; }
  done

  # 来源是线上版本时，同步回缓存，保证后续更新离线也能用
  if [ "$src" != "$FORK_PATCH_DIR" ]; then
    mkdir -p "$FORK_PATCH_DIR/web"
    for rel in "${FORK_WEB_FILES[@]}"; do
      cp -a "$src/$rel" "$FORK_PATCH_DIR/$rel" 2>/dev/null || true
    done
  fi

  hg_fork_guard_verify "$target" || { hg_fork_warn '注入后校验失败'; return 1; }
  hg_fork_log "播放器设置已注入: $target（来源 $src）"
  return 0
}
