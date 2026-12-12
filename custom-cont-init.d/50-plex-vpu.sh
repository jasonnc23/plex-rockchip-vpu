#!/bin/bash
# plex-vpu: install a stub as "Plex Transcoder" that logs the call and runs
# /config/plex-vpu/transcoder-wrapper.sh (or the original binary if the wrapper is missing).
# Runs as root at every container start. Idempotent.
T="/usr/lib/plexmediaserver/Plex Transcoder"
if ! grep -q PLEX_VPU_WRAPPER "$T" 2>/dev/null; then mv -f "$T" "$T.orig"; fi
cat > "$T" <<'WRAP'
#!/bin/bash
# PLEX_VPU_WRAPPER stub
# argument capture only when /config/plex-vpu/capture exists (for debugging)
if [ -e /config/plex-vpu/capture ]; then
  { echo "=== $(date -Is) pid=$$ cwd=$(pwd)"; printf '%q ' "$@"; echo; } >> /config/transcoder-capture.log 2>/dev/null
fi
W=/config/plex-vpu/transcoder-wrapper.sh
[ -x "$W" ] && exec "$W" "$@"
exec "/usr/lib/plexmediaserver/Plex Transcoder.orig" "$@"
WRAP
chmod 755 "$T"
mkdir -p /config/plex-vpu && chmod 777 /config/plex-vpu
echo "[plex-vpu] stub installed"
