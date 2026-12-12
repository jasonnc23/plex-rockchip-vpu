#!/bin/bash
# plex-rockchip-vpu uninstaller: removes the init script, wrapper and copied ffmpeg.
#   sudo PLEX_CONFIG=/path/to/plex/config ./uninstall.sh
# Then remove the extra volumes/devices/group_add/security_opt lines from your compose file and
# recreate the container: a fresh container has Plex's original transcoder back.
# (For a quick off switch without uninstalling: touch $PLEX_CONFIG/plex-vpu/disable)
set -euo pipefail
CFG="${PLEX_CONFIG:-}"
[ "$(id -u)" -eq 0 ] || { echo "run as root (sudo)" >&2; exit 1; }
[ -n "$CFG" ] && [ -d "$CFG" ] || { echo "set PLEX_CONFIG to your Plex /config host folder" >&2; exit 1; }
rm -f  "$CFG/custom-cont-init.d/50-plex-vpu.sh"
rm -rf "$CFG/plex-vpu" "$CFG/jellyfin-ffmpeg"
rm -f  "$CFG/transcoder-capture.log"
echo "[plex-vpu] removed. Now edit your compose file and run: docker compose up -d --force-recreate"
