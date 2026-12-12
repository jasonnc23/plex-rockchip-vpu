#!/bin/bash
# plex-rockchip-vpu installer
#
# Sets up Rockchip VPU (MPP/RGA) video transcoding for a linuxserver/plex container:
#   1. copies jellyfin-ffmpeg (with rkmpp/rkrga support) out of the official Jellyfin image
#   2. installs the init script that puts a stub in place of "Plex Transcoder" at every start
#   3. installs the transcoder wrapper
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
[ "$(uname -m)" = "aarch64" ] || die "this is for arm64 Rockchip hosts (uname -m says $(uname -m))"

# ---- host checks -------------------------------------------------------------------------
missing=""
for d in /dev/mpp_service /dev/rga /dev/dma_heap /dev/dri; do
  [ -e "$d" ] || missing="$missing $d"
done
[ -z "$missing" ] || die "missing device(s):$missing. A Rockchip BSP kernel with MPP and RGA is required."
info "devices OK: /dev/mpp_service /dev/rga /dev/dma_heap /dev/dri"

# ---- 1. jellyfin-ffmpeg ------------------------------------------------------------------
FF="$CFG/jellyfin-ffmpeg"
if [ -n "${SKIP_FFMPEG:-}" ] && [ -x "$FF/ffmpeg" ]; then
  info "keeping existing $FF"
else
  info "pulling $JF_IMAGE (only used to copy ffmpeg out of it)"
  docker pull "$JF_IMAGE"
  rm -rf "$FF.new"; mkdir -p "$FF.new"
  # Copy jellyfin-ffmpeg, plus the shared libraries it needs from the Jellyfin image's Debian base
  # (into syslib/), so it runs inside the Ubuntu-based Plex container. Core glibc libraries are left
  # out: the Plex container's own glibc is used.
  docker run --rm --entrypoint /bin/sh -v "$FF.new:/out" "$JF_IMAGE" -c '
    set -e
    cp -a /usr/lib/jellyfin-ffmpeg/. /out/
    mkdir -p /out/syslib
    for b in /usr/lib/jellyfin-ffmpeg/ffmpeg /usr/lib/jellyfin-ffmpeg/ffprobe; do ldd "$b"; done \
      | awk "/=> \\//{print \$3}" | sort -u | while read -r l; do
        case "$l" in
          /usr/lib/jellyfin-ffmpeg/*) ;;
          */libc.so.*|*/libm.so.*|*/libpthread.so.*|*/libdl.so.*|*/librt.so.*|*/ld-linux*) ;;
          *) cp -L "$l" /out/syslib/ ;;
        esac
      done
    echo "copied $(ls /out/syslib | wc -l) support libraries"'
  rm -rf "$FF"; mv "$FF.new" "$FF"
  info "jellyfin-ffmpeg installed at $FF"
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
(see docker-compose.example.yml), then recreate the container:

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

    docker exec -e LD_LIBRARY_PATH=/opt/jellyfin-ffmpeg/lib:/opt/jellyfin-ffmpeg/syslib plex \
      /opt/jellyfin-ffmpeg/ffmpeg -hide_banner -encoders | grep rkmpp
EOF
