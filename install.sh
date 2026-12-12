#!/bin/bash
# plex-rockchip-vpu installer
#
# Sets up Rockchip VPU (MPP/RGA) video transcoding for Plex in Docker (linuxserver/plex or plexinc/pms-docker):
#   1. copies jellyfin-ffmpeg (with rkmpp/rkrga support) out of the official Jellyfin image
#   2. installs the init script that puts a stub in place of "Plex Transcoder" at every start
#   3. installs the transcoder wrapper
# For Plex installed natively (.deb / systemd), use install-native.sh instead.
# It does NOT edit your compose file. See docker-compose.example.yml for the lines to add,
# then recreate the container.
#
# Run as root on the Docker host, from a checkout of this repository:
#   sudo PLEX_CONFIG=/path/to/plex/config ./install.sh
#
# Settings (environment variables):
#   PLEX_CONFIG     host folder mounted at /config in the Plex container   (required)
#   JELLYFIN_IMAGE  image to take ffmpeg from        (default: jellyfin/jellyfin:latest)
#   SKIP_FFMPEG=1   keep an existing $PLEX_CONFIG/jellyfin-ffmpeg instead of refreshing it

set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CFG="${PLEX_CONFIG:-}"
JF_IMAGE="${JELLYFIN_IMAGE:-jellyfin/jellyfin:latest}"

die()  { echo "[plex-vpu] ERROR: $*" >&2; exit 1; }
info() { echo "[plex-vpu] $*"; }

[ "$(id -u)" -eq 0 ] || die "run as root (sudo)"
[ -n "$CFG" ] || die "set PLEX_CONFIG to the host folder mounted at /config in your Plex container"
[ -d "$CFG" ] || die "PLEX_CONFIG=$CFG does not exist"
command -v docker >/dev/null || die "docker not found"
. "$HERE/lib/copy-ffmpeg.sh"
check_rockchip_devices

# ---- 1. jellyfin-ffmpeg ------------------------------------------------------------------
FF="$CFG/jellyfin-ffmpeg"
if [ -n "${SKIP_FFMPEG:-}" ] && [ -x "$FF/ffmpeg" ]; then
  info "keeping existing $FF"
else
  copy_jellyfin_ffmpeg "$FF" "$JF_IMAGE"
fi

# ---- 2 + 3. init script and wrapper ------------------------------------------------------
install -d -m 755 "$CFG/custom-cont-init.d" "$CFG/plex-vpu"
chmod 777 "$CFG/plex-vpu"
install -m 755 -o root -g root "$HERE/custom-cont-init.d/50-plex-vpu.sh" "$CFG/custom-cont-init.d/50-plex-vpu.sh"
install -m 755 "$HERE/plex-vpu/transcoder-wrapper.sh" "$CFG/plex-vpu/transcoder-wrapper.sh"
touch "$CFG/plex-vpu/plex-vpu.log"; chmod 666 "$CFG/plex-vpu/plex-vpu.log"
info "init script: $CFG/custom-cont-init.d/50-plex-vpu.sh"
info "wrapper:     $CFG/plex-vpu/transcoder-wrapper.sh"

VG=$(getent group video | cut -d: -f3 || true)
RG=$(getent group render | cut -d: -f3 || true)
cat <<EOF

[plex-vpu] Files are in place. Now add these to your Plex service in docker-compose
(see docker-compose.example.yml), then recreate the container.
Official plexinc/pms-docker image: mount the init script as
"$CFG/custom-cont-init.d/50-plex-vpu.sh:/etc/cont-init.d/50-plex-vpu.sh:ro" instead of the
custom-cont-init.d folder line.

    volumes:
      - "$CFG/custom-cont-init.d:/custom-cont-init.d:ro"
      - "$CFG/jellyfin-ffmpeg:/opt/jellyfin-ffmpeg:ro"
    devices:
      - /dev/dri:/dev/dri
      - /dev/dma_heap:/dev/dma_heap
      - /dev/rga:/dev/rga
      - /dev/mpp_service:/dev/mpp_service
    group_add:
      - "${VG:-<video gid>}"     # video
      - "${RG:-<render gid>}"     # render
    security_opt:
      - systempaths=unconfined
      - apparmor=unconfined

    docker compose up -d --force-recreate
    docker logs plex 2>&1 | grep plex-vpu     # expect: [plex-vpu] stub installed

Test the VPU from inside the container (use a real file from your library):

    docker exec plex /opt/jellyfin-ffmpeg/syslib/ld.so --library-path /opt/jellyfin-ffmpeg/lib:/opt/jellyfin-ffmpeg/syslib /opt/jellyfin-ffmpeg/ffmpeg -hide_banner -encoders | grep rkmpp
EOF
