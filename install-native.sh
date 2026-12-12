#!/bin/bash
# plex-rockchip-vpu installer for Plex installed natively (the plexmediaserver .deb, run by systemd),
# e.g. on Armbian / Ubuntu / Debian for RK3588 and RK3576 boards.
#
#   sudo ./install-native.sh
#
# What it does:
#   - finds a jellyfin-ffmpeg with rkmpp support: an existing /usr/lib/jellyfin-ffmpeg (Jellyfin's apt
#     package), or copies one out of the official Jellyfin Docker image into /opt/jellyfin-ffmpeg
#   - installs the wrapper in /var/lib/plex-vpu and the stub installer in /usr/local/lib/plex-vpu
#   - adds a systemd drop-in so the stub is re-applied before every Plex start (Plex package updates
#     replace the transcoder and restart the service, so they are covered)
#   - gives the Plex service the video/render groups, and adds a udev rule only if the Plex user
#     still can't open the VPU devices
#   - restarts Plex
#
# Settings (environment variables):
#   PLEX_VPU_FFMPEG  path to a jellyfin-ffmpeg binary to use instead of searching
#   JELLYFIN_IMAGE   image to copy ffmpeg from if needed  (default: jellyfin/jellyfin:latest)
#   PLEX_SERVICE     systemd unit                          (default: plexmediaserver.service)
#   PLEX_DIR         Plex install folder                   (default: /usr/lib/plexmediaserver)

set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
. "$HERE/lib/copy-ffmpeg.sh"

SERVICE="${PLEX_SERVICE:-plexmediaserver.service}"
PLEX_DIR="${PLEX_DIR:-/usr/lib/plexmediaserver}"
JF_IMAGE="${JELLYFIN_IMAGE:-jellyfin/jellyfin:latest}"
VPU_DIR=/var/lib/plex-vpu
LIB_DIR=/usr/local/lib/plex-vpu
DROPIN_DIR="/etc/systemd/system/$SERVICE.d"
UDEV_RULE=/etc/udev/rules.d/99-plex-vpu.rules

die()  { echo "[plex-vpu] ERROR: $*" >&2; exit 1; }
info() { echo "[plex-vpu] $*"; }

[ "$(id -u)" -eq 0 ] || die "run as root (sudo)"
[ -e "$PLEX_DIR/Plex Transcoder" ] || die "$PLEX_DIR/Plex Transcoder not found (is Plex installed natively? set PLEX_DIR)"
systemctl cat "$SERVICE" >/dev/null 2>&1 || die "systemd unit $SERVICE not found (set PLEX_SERVICE)"
check_rockchip_devices

PLEX_USER=$(systemctl show -p User --value "$SERVICE"); PLEX_USER="${PLEX_USER:-plex}"
id "$PLEX_USER" >/dev/null 2>&1 || die "Plex user '$PLEX_USER' not found"

# ---- jellyfin-ffmpeg -----------------------------------------------------------------------
FFMPEG="${PLEX_VPU_FFMPEG:-}"
if [ -z "$FFMPEG" ]; then
  if [ -x /usr/lib/jellyfin-ffmpeg/ffmpeg ]; then
    FFMPEG=/usr/lib/jellyfin-ffmpeg/ffmpeg
    info "using installed $FFMPEG"
  elif command -v docker >/dev/null; then
    copy_jellyfin_ffmpeg /opt/jellyfin-ffmpeg "$JF_IMAGE"
    touch /opt/jellyfin-ffmpeg/.installed-by-plex-vpu
    FFMPEG=/opt/jellyfin-ffmpeg/ffmpeg
  else
    die "no jellyfin-ffmpeg found and no Docker to copy it from. Install Jellyfin's jellyfin-ffmpeg7
package from repo.jellyfin.org (see https://jellyfin.org/docs/general/installation/linux), then re-run.
Or set PLEX_VPU_FFMPEG=/path/to/ffmpeg."
  fi
fi
FFDIR="${FFMPEG%/*}"
if [ -x "$FFDIR/syslib/ld.so" ]; then
  FFRUN=("$FFDIR/syslib/ld.so" --library-path "$FFDIR/lib:$FFDIR/syslib")
else
  FFRUN=(env "LD_LIBRARY_PATH=$FFDIR/lib:$FFDIR/syslib")
fi
"${FFRUN[@]}" "$FFMPEG" -hide_banner -encoders 2>/dev/null | grep -q h264_rkmpp \
  || die "$FFMPEG does not list the h264_rkmpp encoder (missing libraries, or not a Rockchip build)"
info "h264_rkmpp encoder OK"

# ---- files -----------------------------------------------------------------------------------
install -d -m 755 "$LIB_DIR"
install -m 755 "$HERE/custom-cont-init.d/50-plex-vpu.sh" "$LIB_DIR/50-plex-vpu.sh"
install -d -m 777 "$VPU_DIR"
install -m 755 "$HERE/plex-vpu/transcoder-wrapper.sh" "$VPU_DIR/transcoder-wrapper.sh"
touch "$VPU_DIR/plex-vpu.log"; chmod 666 "$VPU_DIR/plex-vpu.log"

# ---- systemd drop-in ---------------------------------------------------------------------------
GROUPS_OK=""
for g in video render; do getent group "$g" >/dev/null && GROUPS_OK="$GROUPS_OK $g"; done
install -d -m 755 "$DROPIN_DIR"
cat > "$DROPIN_DIR/plex-vpu.conf" <<CONF
# plex-rockchip-vpu: re-apply the transcoder stub before every start (as root, via "+")
[Service]
ExecStartPre=+/usr/bin/env PLEX_DIR=$PLEX_DIR PLEX_VPU_DIR=$VPU_DIR PLEX_VPU_FFMPEG=$FFMPEG $LIB_DIR/50-plex-vpu.sh
SupplementaryGroups=${GROUPS_OK# }
CONF
info "systemd drop-in: $DROPIN_DIR/plex-vpu.conf"

# ---- device permissions ------------------------------------------------------------------------
can_open() { setpriv --reuid="$PLEX_USER" --regid="$(id -g "$PLEX_USER")" --groups="$(id -G "$PLEX_USER" | tr ' ' ','),$(for g in $GROUPS_OK; do getent group "$g" | cut -d: -f3; done | paste -sd,)" \
  sh -c 'for d in /dev/mpp_service /dev/rga /dev/dma_heap/*; do [ -r "$d" ] && [ -w "$d" ] || exit 1; done'; }
if can_open; then
  info "Plex user can open the VPU devices"
else
  mkdir -p "${UDEV_RULE%/*}"
  cat > "$UDEV_RULE" <<'RULE'
# plex-rockchip-vpu: let the video group use the Rockchip VPU, RGA and DMA heaps
KERNEL=="mpp_service", MODE="0660", GROUP="video"
KERNEL=="rga", MODE="0660", GROUP="video"
SUBSYSTEM=="dma_heap", MODE="0660", GROUP="video"
RULE
  udevadm control --reload-rules && udevadm trigger
  sleep 1
  if can_open; then info "added $UDEV_RULE"; else info "WARNING: Plex user still can't open /dev/mpp_service, /dev/rga or /dev/dma_heap; check their permissions"; fi
fi

# ---- restart -----------------------------------------------------------------------------------
systemctl daemon-reload
systemctl restart "$SERVICE"
sleep 3
if grep -q PLEX_VPU_WRAPPER "$PLEX_DIR/Plex Transcoder"; then
  info "done: stub installed, Plex restarted"
else
  die "Plex restarted but the stub is not in place; see: journalctl -u $SERVICE"
fi
cat <<EOF

Log:          $VPU_DIR/plex-vpu.log   (a line starting "hw:" means the VPU took a transcode)
Kill switch:  touch $VPU_DIR/disable  (no restart needed)
Uninstall:    sudo bash ./uninstall-native.sh
EOF
