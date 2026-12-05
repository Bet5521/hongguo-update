#!/usr/bin/env bash
# install.sh — one entry point for the three supported upstream projects.
#
#   sudo bash install.sh <module> [module-specific options]
#   sudo bash install.sh all
#   bash install.sh --list
#
# Modules:
#   sunnysky-web   sunnysky123/hongguo-web (platform bundle, bundled Node)
#   kid-web        kid941005/hongguo-web   (source + Node, bare-metal systemd)
#   shortdramabox  kiroswu/hongguo-shortdramabox (ShortDramaCat headless binary)
#   all            install the three modules in order with default options
#
# Every module installs its own updater with a rolling 2-hour timer and a
# memory profile derived from the host's total RAM.
set -Eeuo pipefail

SELF_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
usage() { sed -n '2,17p' "$0"; }

MODULE=${1:-}
if [ -z "$MODULE" ] || [ "$MODULE" = '-h' ] || [ "$MODULE" = '--help' ]; then
  usage; exit 0
fi
if [ "$MODULE" = '--list' ]; then
  printf 'sunnysky-web\nkid-web\nshortdramabox\nall\n'; exit 0
fi
shift

case "$MODULE" in
  sunnysky-web)
    exec bash "$SELF_DIR/install-sunnysky-web.sh" "$@" ;;
  kid-web)
    exec bash "$SELF_DIR/install-kid-web.sh" "$@" ;;
  shortdramabox)
    exec bash "$SELF_DIR/install-shortdramabox.sh" "$@" ;;
  all)
    [ $# -eq 0 ] || { printf 'all 不接受模块专属参数，请逐个安装\n' >&2; exit 2; }
    for m in sunnysky-web kid-web shortdramabox; do
      printf '\n########## %s ##########\n' "$m"
      bash "$SELF_DIR/install-$m.sh"
    done
    printf '\n三个模块已全部安装。\n'
    ;;
  *)
    printf '未知模块: %s（用 --list 查看）\n' "$MODULE" >&2; exit 2 ;;
esac
