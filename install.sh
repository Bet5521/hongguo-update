#!/bin/bash
# Install (or uninstall) the hongguo-web auto updater on a systemd host.
#
#   sudo bash install.sh
#   sudo bash install.sh --uninstall
#
# Override destination directories for testing with BIN_DIR / UNIT_DIR / CONF_PATH.
set -Eeuo pipefail

SELF_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
BIN_DIR=${BIN_DIR:-/usr/local/sbin}
UNIT_DIR=${UNIT_DIR:-/etc/systemd/system}
CONF_PATH=${CONF_PATH:-/etc/hongguo-web-update.conf}
UPDATER="$BIN_DIR/hongguo-auto-update.sh"
SERVICE="$UNIT_DIR/hongguo-web-update.service"
TIMER="$UNIT_DIR/hongguo-web-update.timer"

ACTION=install
case "${1:-}" in
  "") ;;
  --uninstall) ACTION=uninstall ;;
  -h|--help) sed -n '2,12p' "$0"; exit 0 ;;
  *) echo "unknown option: $1" >&2; exit 2 ;;
esac

if [ "$(id -u)" -ne 0 ]; then
  echo "please run as root (sudo bash install.sh)" >&2
  exit 1
fi

if [ "$ACTION" = "uninstall" ]; then
  echo "=== uninstall ==="
  systemctl disable --now hongguo-web-update.timer 2>/dev/null || true
  rm -f "$UPDATER" "$SERVICE" "$TIMER"
  systemctl daemon-reload
  echo "removed binaries and units; kept $CONF_PATH, /var/lib/hongguo-web and /var/backups/hongguo-web"
  echo "=== uninstall done ==="
  exit 0
fi

echo "=== preflight ==="
for c in systemctl flock dpkg python3 node npm curl tar; do
  command -v "$c" >/dev/null || { echo "missing command: $c" >&2; exit 1; }
done
systemctl is-active hongguo-web.service >/dev/null \
  || { echo "WARNING: hongguo-web.service is not active; install anyway but check HEALTH_URL" >&2; }
test -f /opt/hongguo-web/server/package.json \
  || { echo "WARNING: /opt/hongguo-web/server/package.json not found; set APP_DIR in $CONF_PATH" >&2; }
for f in hongguo-auto-update.sh hongguo-web-update.service hongguo-web-update.timer hongguo-web-update.conf; do
  test -f "$SELF_DIR/$f" || { echo "missing bundled file: $f" >&2; exit 1; }
done

echo "=== install files ==="
install -d -m 755 "$BIN_DIR" "$UNIT_DIR"
install -m 755 "$SELF_DIR/hongguo-auto-update.sh" "$UPDATER"
install -m 644 "$SELF_DIR/hongguo-web-update.service" "$SERVICE"
install -m 644 "$SELF_DIR/hongguo-web-update.timer" "$TIMER"
if [ -f "$CONF_PATH" ]; then
  echo "keeping existing config: $CONF_PATH"
else
  install -m 644 "$SELF_DIR/hongguo-web-update.conf" "$CONF_PATH"
fi

echo "=== syntax check ==="
bash -n "$UPDATER"
echo "bash -n OK"

echo "=== enable timer ==="
systemctl daemon-reload
systemctl enable --now hongguo-web-update.timer
systemctl is-enabled hongguo-web-update.timer
systemctl list-timers hongguo-web-update.timer --no-pager

echo "=== first check (initializes state, no changes) ==="
"$UPDATER" --check-only

echo "=== install done ==="
