# shellcheck shell=bash
# copy_jellyfin_ffmpeg DEST IMAGE
# Copies jellyfin-ffmpeg out of the official Jellyfin image into DEST, plus the shared libraries it
# needs from the image's Debian base (into DEST/syslib), so it runs on other distros/containers.
# Core glibc libraries are left out: the host's or Plex container's own glibc is used.
copy_jellyfin_ffmpeg() {
  local dest="$1" image="$2"
  echo "[plex-vpu] pulling $image (only used to copy ffmpeg out of it)"
  docker pull "$image"
  rm -rf "$dest.new"; mkdir -p "$dest.new"
  docker run --rm --entrypoint /bin/sh -v "$dest.new:/out" "$image" -c '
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
    echo "[plex-vpu] copied $(ls /out/syslib | wc -l) support libraries"'
  rm -rf "$dest"; mv "$dest.new" "$dest"
  echo "[plex-vpu] jellyfin-ffmpeg installed at $dest"
}

# check_rockchip_devices: exit with a message unless the VPU/RGA devices exist
check_rockchip_devices() {
  local d missing=""
  [ "$(uname -m)" = "aarch64" ] || { echo "[plex-vpu] ERROR: this is for arm64 Rockchip hosts (uname -m says $(uname -m))" >&2; exit 1; }
  for d in /dev/mpp_service /dev/rga /dev/dma_heap /dev/dri; do
    [ -e "$d" ] || missing="$missing $d"
  done
  if [ -n "$missing" ]; then
    echo "[plex-vpu] ERROR: missing device(s):$missing" >&2
    echo "[plex-vpu] A Rockchip vendor (BSP) kernel with MPP and RGA is required; mainline kernels don't have these." >&2
    exit 1
  fi
  echo "[plex-vpu] devices OK: /dev/mpp_service /dev/rga /dev/dma_heap /dev/dri"
}
