#!/bin/bash
# plex-vpu: install a stub as "Plex Transcoder" that runs the plex-vpu wrapper
# (or the original binary if the wrapper is missing).
# Runs as root before Plex starts: at every container start (linuxserver/plex custom-cont-init.d,
# plexinc/pms-docker /etc/cont-init.d), or from a systemd ExecStartPre for native installs.
# Idempotent. After a Plex update replaces the transcoder, the next run moves the new binary to .orig.
#
# Settings (environment), defaults suit the Docker images:
#   PLEX_DIR          Plex install folder                (/usr/lib/plexmediaserver)
#   PLEX_VPU_DIR      folder holding the wrapper and log  (/config/plex-vpu)
#   PLEX_VPU_FFMPEG   jellyfin-ffmpeg binary              (/opt/jellyfin-ffmpeg/ffmpeg)
PLEX_DIR="${PLEX_DIR:-/usr/lib/plexmediaserver}"
VPU_DIR="${PLEX_VPU_DIR:-/config/plex-vpu}"
FFMPEG="${PLEX_VPU_FFMPEG:-/opt/jellyfin-ffmpeg/ffmpeg}"
T="$PLEX_DIR/Plex Transcoder"

[ -e "$T" ] || { echo "[plex-vpu] $T not found, nothing done"; exit 0; }
if ! grep -q PLEX_VPU_WRAPPER "$T" 2>/dev/null; then mv -f "$T" "$T.orig"; fi
q() { printf '%q' "$1"; }
cat > "$T" <<WRAP
#!/bin/bash
# PLEX_VPU_WRAPPER stub (written by 50-plex-vpu.sh; do not edit, it is rewritten at every start)
export PLEX_VPU_DIR=$(q "$VPU_DIR") PLEX_VPU_FFMPEG=$(q "$FFMPEG") PLEX_VPU_ORIG=$(q "$T.orig")
# argument capture only when \$PLEX_VPU_DIR/capture exists (for debugging)
if [ -e "\$PLEX_VPU_DIR/capture" ]; then
  { echo "=== \$(date -Is) pid=\$\$ cwd=\$(pwd)"; printf '%q ' "\$@"; echo; } >> "\$PLEX_VPU_DIR/transcoder-capture.log" 2>/dev/null
fi
W="\$PLEX_VPU_DIR/transcoder-wrapper.sh"
[ -x "\$W" ] && exec "\$W" "\$@"
exec "\$PLEX_VPU_ORIG" "\$@"
WRAP
chmod 755 "$T"
mkdir -p "$VPU_DIR" && chmod 777 "$VPU_DIR"
echo "[plex-vpu] stub installed"
