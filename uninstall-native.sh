#!/bin/bash
# Removes plex-rockchip-vpu from a native (systemd) Plex install and restores the original transcoder.
#   sudo ./uninstall-native.sh
set -euo pipefail
SERVICE="${PLEX_SERVICE:-plexmediaserver.service}"
PLEX_DIR="${PLEX_DIR:-/usr/lib/plexmediaserver}"
T="$PLEX_DIR/Plex Transcoder"
[ "$(id -u)" -eq 0 ] || { echo "run as root (sudo)" >&2; exit 1; }

rm -f "/etc/systemd/system/$SERVICE.d/plex-vpu.conf"
rmdir "/etc/systemd/system/$SERVICE.d" 2>/dev/null || true
if [ -f /etc/udev/rules.d/99-plex-vpu.rules ]; then
  rm -f /etc/udev/rules.d/99-plex-vpu.rules
  udevadm control --reload-rules && udevadm trigger
fi
systemctl daemon-reload
systemctl stop "$SERVICE"
if grep -q PLEX_VPU_WRAPPER "$T" 2>/dev/null && [ -e "$T.orig" ]; then mv -f "$T.orig" "$T"; fi
rm -rf /usr/local/lib/plex-vpu /var/lib/plex-vpu
[ -e /opt/jellyfin-ffmpeg/.installed-by-plex-vpu ] && rm -rf /opt/jellyfin-ffmpeg
systemctl start "$SERVICE"
echo "[plex-vpu] removed; original Plex Transcoder restored and Plex restarted"
