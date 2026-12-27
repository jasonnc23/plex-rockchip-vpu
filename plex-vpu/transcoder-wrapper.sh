#!/bin/bash
# plex-vpu transcoder wrapper v13
# Lives in the plex-vpu folder (/config/plex-vpu in Docker); the stub installed as "Plex Transcoder" execs it.
#
# For plain software video transcodes (libx264 + scale/format only), it splits the job in two:
#   stage 1: jellyfin-ffmpeg decodes, scales (RGA) and encodes (h264_rkmpp) the video, copies every
#            other stream unchanged, and writes Matroska into a FIFO in the session directory.
#   stage 2: Plex's own transcoder reads the FIFO with video set to "copy" and does everything else
#            (EAE audio, segmenting, manifest, progress callbacks) exactly as PMS asked.
# Anything else (burned-in subs, tone mapping, deinterlace, audio-only, thumbnails, detection...) is
# passed to the original binary untouched.
#
# Kill switch: touch <plex-vpu folder>/disable  (every transcode goes to the original binary)
# Debug:       touch <plex-vpu folder>/debug (stage 2 errors go to plex-vpu.log)
# Dry run:     PLEX_VPU_DRYRUN=1 prints the two commands instead of running them.

ORIG="${PLEX_VPU_ORIG:-/usr/lib/plexmediaserver/Plex Transcoder.orig}"
JF="${PLEX_VPU_FFMPEG:-/opt/jellyfin-ffmpeg/ffmpeg}"
JFLIB="${JF%/*}/lib:${JF%/*}/syslib"
# A copy taken from the Jellyfin image bundles its own glibc and loader (syslib/ld.so): start ffmpeg
# through that loader so it never mixes with an older system glibc (e.g. plexinc/pms-docker).
# Older copies and distro packages have no ld.so and use LD_LIBRARY_PATH as before.
if [ -x "${JF%/*}/syslib/ld.so" ]; then
  JFRUN=("${JF%/*}/syslib/ld.so" --library-path "$JFLIB")
else
  JFRUN=(env "LD_LIBRARY_PATH=$JFLIB")
fi
DIR="${PLEX_VPU_DIR:-/config/plex-vpu}"
LOG="$DIR/plex-vpu.log"

args=("$@")
orig_args=("$@")

# keep the log small: rotate at 5 MB (one old copy)
if [ -z "$PLEX_VPU_DRYRUN" ] && [ -f "$LOG" ] && [ "$(stat -c %s "$LOG" 2>/dev/null || echo 0)" -gt 5242880 ]; then
  mv -f "$LOG" "$LOG.old" 2>/dev/null
fi

log() { [ -n "$PLEX_VPU_DRYRUN" ] && { echo "LOG: $*" >&2; return; }; echo "$(date '+%F %T') [$$] $*" >> "$LOG" 2>/dev/null; }

passthrough() {
  log "passthrough: $1"
  [ -n "$PLEX_VPU_DRYRUN" ] && { echo "PASSTHROUGH: $1"; exit 0; }
  exec "$ORIG" "${orig_args[@]}"
}

[ -e "$DIR/disable" ] && passthrough "disabled"

# ---- parse -------------------------------------------------------------------------------
n=${#args[@]}
in_idx=-1; in_count=0
for ((i=0; i<n; i++)); do
  if [ "${args[i]}" = "-i" ]; then in_idx=$i; in_count=$((in_count+1)); fi
done
[ "$in_count" -eq 1 ] || passthrough "inputs=$in_count"
INPUT="${args[in_idx+1]}"
# Live TV: Plex's second transcode reads its own live HLS session over HTTP (library files are paths).
LIVE=""; case "$INPUT" in http://*|https://*) LIVE=1 ;; esac

# Probe the input's streams once: index, container ID, type, codec.
declare -A IDMAP=() NEWIDX=() SCODEC=() SLANG=() STITLE=() SEEN=() PCOD=() PLANG=() PTITLE=()
KEEP=(); CAND=(); nkeep=0; SRCDUR=""; STRDUR=""
while IFS= read -r line; do
  sidx=""; sid=""; stype=""; scod=""; slang=""; stitle=""; sdur=""
  IFS=$'\x1f' read -r -a kv <<< "$line"
  for f in "${kv[@]}"; do
    case "$f" in index=*) sidx="${f#index=}";; id=*) sid="${f#id=}";; codec_type=*) stype="${f#codec_type=}";; codec_name=*) scod="${f#codec_name=}";; tag:language=*) slang="${f#tag:language=}";; tag:title=*) stitle="${f#tag:title=}";; duration=[0-9]*) sdur="${f#duration=}";; tag:DURATION=[0-9]*:*) sdur="${f#tag:DURATION=}";; esac
  done
  if [ -z "$sidx" ]; then   # the format line: total duration in seconds
    for f in "${kv[@]}"; do case "$f" in duration=[0-9]*) SRCDUR="${f#duration=}";; esac; done
    continue
  fi
  # longest stream length, for files whose container doesn't state one
  [ -n "$sdur" ] && STRDUR=$(awk -v a="${STRDUR:-0}" -v b="$sdur" 'BEGIN{n=split(b,t,":"); if(n==3)b=t[1]*3600+t[2]*60+t[3]; printf "%.6f", (b+0>a+0)?b:a}')
  # MPEG-TS and HLS inputs list every stream twice (once more under its program): count it once
  [ -n "${SEEN[$sidx]}" ] && continue; SEEN[$sidx]=1
  [[ "$sid" =~ ^0x[0-9A-Fa-f]+$|^[0-9]+$ ]] && IDMAP[$((sid))]="$sidx"
  # Matroska (the pipe) can't carry data streams or unknown codecs: leave those out
  case "$stype:$scod" in data:*|attachment:*|*:unknown|*:bin_data) continue ;; esac
  CAND+=("$sidx"); PCOD[$sidx]="$scod"; PLANG[$sidx]="$slang"; PTITLE[$sidx]="$stitle"
done < <([ -z "$LIVE" ] && timeout 20 "${JFRUN[@]}" "${JF%/*}/ffprobe" -v error -show_entries stream=index,id,codec_type,codec_name,duration:stream_tags=language,title,DURATION:format=duration -of "compact=p=0:e=none:s=$(printf '\037')" "$INPUT" 2>/dev/null)

# No length in the container header: use the longest stream, then the last packet's timestamp.
# Without one, Plex shows the transcode as 2:00:00 long.
if [ -z "$LIVE" ] && [ -z "$SRCDUR" ]; then
  SRCDUR="$STRDUR"
  [ -n "$SRCDUR" ] || SRCDUR=$(timeout 20 "${JFRUN[@]}" "${JF%/*}/ffprobe" -v error -read_intervals '999999%' -show_entries packet=pts_time -of csv=p=0 "$INPUT" 2>/dev/null | awk -F, '$1+0>m{m=$1+0} END{if(m>0)printf "%.6f", m}')
  log "container has no readable length; using ${SRCDUR:-none (Plex will show 2:00:00)}"
fi

# Plex sometimes names streams by container ID ("0:#0x01", "-codec:#0x02") instead of index:
# translate every #0xNN to the stream's index.
if printf '%s\n' "${args[@]}" | grep -q '#0x'; then
  for k in "${!args[@]}"; do
    a="${args[k]}"
    while [[ "$a" =~ \#(0x[0-9A-Fa-f]+) ]]; do
      hex="${BASH_REMATCH[1]}"; sidx="${IDMAP[$((hex))]}"
      [ -n "$sidx" ] || passthrough "unknown stream id #$hex"
      a="${a//"#$hex"/$sidx}"
    done
    args[k]="$a"
  done
fi

# Streams to carry through the pipe: only the ones Plex uses. A live source can hold streams that never
# get packets, and unused PGS subtitles in a file make stage 2 read up to 20 s of video before it opens
# the pipe (it waits for a first subtitle), so Plex learns the length late and playback starts late.
declare -A USED=(); usedok=1
for ((i=in_idx+2; i<n; i++)); do
  if [ "${args[i]}" = "-map" ]; then
    if [[ "${args[i+1]}" =~ ^0:([0-9]+)\??$ ]]; then USED[${BASH_REMATCH[1]}]=1
    elif [[ "${args[i+1]}" != \[*\] ]]; then usedok=""; fi   # a map we can't read: keep every stream
  fi
  rest="${args[i]}"
  while [[ "$rest" =~ \[0:([0-9]+)\](.*)$ ]]; do USED[${BASH_REMATCH[1]}]=1; rest="${BASH_REMATCH[2]}"; done
  # filter inputs we can't read as [0:N], such as [0:s:0]
  [ "${args[i]}" = "-filter_complex" ] && [[ "$(sed -E 's/\[0:[0-9]+\]//g' <<< "${args[i+1]}")" == *"[0:"* ]] && usedok=""
done
if [ -n "$LIVE" ]; then
  # (Live input isn't probed: opening a live stream twice costs seconds Plex doesn't wait for.)
  CAND=($(printf '%s\n' "${!USED[@]}" | sort -n))
elif [ -n "$usedok" ] && [ "${#USED[@]}" -gt 0 ]; then
  all=("${CAND[@]}"); CAND=()
  for sidx in "${all[@]}"; do [ -n "${USED[$sidx]}" ] && CAND+=("$sidx"); done
else
  usedok=""
fi
for sidx in "${CAND[@]}"; do
  KEEP+=("$sidx"); NEWIDX[$sidx]=$nkeep; SCODEC[$nkeep]="${PCOD[$sidx]}"; SLANG[$nkeep]="${PLANG[$sidx]}"; STITLE[$nkeep]="${PTITLE[$sidx]}"; nkeep=$((nkeep+1))
done

# Output video encoder must be libx264 on output stream 0
venc_idx=-1
for ((i=in_idx+2; i<n; i++)); do
  case "${args[i]}" in
    -codec:0|-c:0|-c:v|-codec:v) [ "${args[i+1]}" = "libx264" ] && venc_idx=$i ;;
  esac
done
[ "$venc_idx" -ge 0 ] || passthrough "no libx264 video encode"

# Find the video filter_complex (the one that feeds output stream 0) and its -map.
# Accept graphs made only of scale/format/tone-mapping style filters; anything else
# (subtitle overlay, deinterlace, crop, pad...) goes to Plex's own path.
vfc_idx=-1; vmap_idx=-1; VSTREAM=""; W=""; H=""
ok_filters=' scale format zscale tonemap tonemapx setparams setsar colorspace null fps '
for ((i=in_idx+2; i<n; i++)); do
  [ "${args[i]}" = "-filter_complex" ] || continue
  fc="${args[i+1]}"
  case "$fc" in *aresample*|*\[0:*\]\ a*) continue ;; esac   # audio graph
  [[ "$fc" =~ ^\[0:([0-9]+)\] ]] || passthrough "video filter without [0:N] input: $fc"
  VSTREAM="${BASH_REMATCH[1]}"
  [[ "$fc" =~ \[([A-Za-z0-9_]+)\]$ ]] || passthrough "video filter without output label: $fc"
  out_label="${BASH_REMATCH[1]}"
  stripped=$(printf '%s' "$fc" | sed -E 's/\[[^]]*\]//g')
  IFS=$'\n' read -r -d '' -a pieces < <(printf '%s' "$stripped" | tr ',;' '\n\n'; printf '\0')
  for pc in "${pieces[@]}"; do
    nm="${pc%%=*}"; [ -z "$nm" ] && continue
    case "$ok_filters" in *" $nm "*) ;; *) passthrough "unsupported video filter '$nm': $fc" ;; esac
  done
  if [[ "$fc" =~ scale=w=([0-9]+):h=([0-9]+) ]] || [[ "$fc" =~ scale=([0-9]+):([0-9]+) ]]; then
    W="${BASH_REMATCH[1]}"; H="${BASH_REMATCH[2]}"
  fi
  vfc_idx=$i
  [ "${args[i+2]}" = "-map" ] && [ "${args[i+3]}" = "[$out_label]" ] && vmap_idx=$((i+2))
  break
done
[ "$vfc_idx" -ge 0 ] || passthrough "no video filter_complex"
[ "$vmap_idx" -ge 0 ] || passthrough "video map not found after filter"

# Encoder settings PMS asked for (stream 0)
MAXRATE=""; BUFSIZE=""; KF=""; SEGTIME=""; FPS=""; SS=""
for ((i=0; i<n; i++)); do
  case "${args[i]}" in
    -maxrate:0) MAXRATE="${args[i+1]}" ;;
    -bufsize:0) BUFSIZE="${args[i+1]}" ;;
    -r:0) FPS="${args[i+1]}" ;;
    -force_key_frames:0) KFEXPR="${args[i+1]}"; [[ "${args[i+1]}" =~ n_forced\*([0-9.]+) ]] && KF="${BASH_REMATCH[1]}" ;;
    -segment_time) SEGTIME="${args[i+1]}" ;;
    -ss) [ "$i" -lt "$in_idx" ] && SS="${args[i+1]}" ;;
  esac
done
[ -n "$MAXRATE" ] || passthrough "no maxrate"
KF="${KF:-${SEGTIME:-8}}"
FPS="${FPS:-24}"
GOP=$(awk -v f="$FPS" -v k="$KF" 'BEGIN{g=int(f*k+0.5); if(g<1)g=48; print g}')
# target average a bit under the cap, like Plex's CRF+maxrate
to_k() { local v="$1"; case "$v" in *k|*K) echo "${v%[kK]}";; *M|*m) awk -v x="${v%[mM]}" 'BEGIN{print int(x*1000)}';; *) awk -v x="$v" 'BEGIN{print int(x/1000)}';; esac; }
MAXK=$(to_k "$MAXRATE")
AVGK=$(( MAXK * 85 / 100 ))
BUFSIZE="${BUFSIZE:-$((MAXK*2))k}"

# HDR / HLG: RK3576's RGA can't output 10-bit, so tone-map on the CPU after RGA has shrunk the
# picture to 8-bit at the target size (fast at 720p/1080p; slight banding possible).
# Dolby Vision profile 5 (no HDR10/SDR base layer) can't be tone-mapped this way: leave it to Plex.
HDR=""
JFPROBE="${JF%/*}/ffprobe"
if [ -x "$JFPROBE" ] && [ -z "$PLEX_VPU_DRYRUN" ] && [ -z "$LIVE" ]; then
  PROBE=$(timeout 10 "${JFRUN[@]}" "$JFPROBE" -v error -select_streams "$VSTREAM" \
    -show_entries stream=color_transfer:stream_side_data=dv_profile,dv_bl_signal_compatibility_id \
    -of default=nw=1 "$INPUT" 2>/dev/null)
  case "$PROBE" in *smpte2084*|*arib-std-b67*) HDR=1 ;; esac
  if [[ "$PROBE" == *dv_profile=* ]] && [[ "$PROBE" == *dv_bl_signal_compatibility_id=0* ]]; then
    passthrough "Dolby Vision without HDR10 base layer"
  fi
fi
[ -n "$PLEX_VPU_HDR_TEST" ] && HDR=1

# ---- stage 1: hardware video, copy everything else, Matroska into a FIFO ----------------
# Live TV uses MPEG-TS instead: Matroska must know the AAC setup before the first packet, which a
# live ADTS stream can't give it on a pipe ("Error parsing AAC extradata").
FIFO="$PWD/plex-vpu-$$.mkv"; PIPEFMT=matroska
[ -n "$LIVE" ] && { FIFO="$PWD/plex-vpu-$$.ts"; PIPEFMT=mpegts; }
VF="scale_rkrga=format=nv12"
[ -n "$W" ] && VF="scale_rkrga=w=$W:h=$H:format=nv12"
if [ -n "$HDR" ]; then
  VF="$VF,hwdownload,format=nv12,format=p010le,tonemapx=tonemap=bt2390:desat=0:peak=100:t=bt709:m=bt709:p=bt709:format=nv12"
fi

s1=("${JFRUN[@]}" "$JF" -hide_banner -nostdin -loglevel error
    -hwaccel rkmpp -hwaccel_output_format drm_prime)
[ -n "$SS" ] && s1+=(-ss "$SS")
for a in -noaccurate_seek; do printf '%s\n' "${args[@]:0:in_idx}" | grep -qx -- "$a" && s1+=("$a"); done
# HLS reader options belong to the live input, which stage 1 now reads
for ((i=0; i<in_idx; i++)); do [ "${args[i]}" = "-live_start_index" ] && s1+=(-live_start_index "${args[i+1]}"); done
# input stream -> pipe stream index (identity if the probe failed)
newi() { if [ "$nkeep" -gt 0 ]; then echo "${NEWIDX[$1]}"; else echo "$1"; fi; }
NV=$(newi "$VSTREAM"); [ -n "$NV" ] || passthrough "video stream not kept"
if [ -n "$LIVE" ]; then
  s1+=(-analyzeduration 1000000 -fflags nobuffer -i "$INPUT" -copyts -start_at_zero)
else
  s1+=(-analyzeduration 20000000 -probesize 20000000 -i "$INPUT" -copyts -start_at_zero)
fi
if [ "$nkeep" -gt 0 ]; then
  for k in "${KEEP[@]}"; do s1+=(-map "0:$k"); done
else
  s1+=(-map 0)
fi
# Don't copy the source's metadata: mkvmerge's per-track statistics tags (BPS, NUMBER_OF_BYTES,
# DURATION...) describe the original video, and Plex estimates the length of the tag-carrying,
# duration-less pipe from them (e.g. 5.6 GB at 6 Mbps = "2 hours" for a 31-minute episode).
# Keep only each stream's language and title.
s1+=(-c copy -map_metadata -1)
for ((k=0; k<nkeep; k++)); do
  [ -n "${SLANG[$k]}" ] && s1+=("-metadata:s:$k" "language=${SLANG[$k]}")
  [ -n "${STITLE[$k]}" ] && s1+=("-metadata:s:$k" "title=${STITLE[$k]}")
done
# A pipe has no duration, and Plex then reports every transcode as 2:00:00 long. A DURATION tag
# makes the Matroska muxer write the real duration into the header, even when writing to a FIFO.
if [ -n "$SRCDUR" ]; then
  s1+=(-metadata:s:0 "DURATION=$(awk -v d="$SRCDUR" 'BEGIN{h=int(d/3600); m=int((d-h*3600)/60); printf "%02d:%02d:%012.9f", h, m, d-h*3600-m*60}')")
fi
[ -z "$LIVE" ] && for ((k=0; k<nkeep; k++)); do [ "${SCODEC[$k]}" = "mov_text" ] && s1+=("-c:$k" srt); done
s1+=("-filter:$NV" "$VF"
     "-c:$NV" h264_rkmpp "-b:$NV" "${AVGK}k" "-maxrate:$NV" "${MAXK}k" "-bufsize:$NV" "$BUFSIZE"
     "-g:$NV" "$GOP")
# Keyframes on the same absolute grid Plex would use (DASH needs segment boundaries at n*seg_duration)
[ -n "$KFEXPR" ] && s1+=("-force_key_frames:$NV" "$KFEXPR")
s1+=(
     -max_muxing_queue_size 4096 -avoid_negative_ts disabled -f "$PIPEFMT" -y "$FIFO")

# ---- stage 2: Plex's transcoder, input = FIFO, video = copy -------------------------------
s2=()
skip_next=0
BMPSUB=""; [ -z "$LIVE" ] && case " ${SCODEC[*]} " in *" hdmv_pgs_subtitle "*|*" dvd_subtitle "*|*" dvb_subtitle "*) BMPSUB=1 ;; esac
MP4OUT=""
for ((i=in_idx+2; i<n; i++)); do
  case "${args[i]}:${args[i+1]}" in -f:dash|-f:mp4|-f:mov|-segment_format:mp4|-hls_segment_type:fmp4) MP4OUT=1 ;; esac
done
drop_v0='^-(crf|maxrate|bufsize|r|preset|x264opts|x264-params|force_key_frames|profile|level|tune|g|pix_fmt|b):0$'
for ((i=0; i<n; i++)); do
  a="${args[i]}"
  if [ "$i" -lt "$in_idx" ]; then
    # input-side per-stream options (-codec:N ...) refer to input stream N
    if [[ "$a" =~ ^(-[a-z_]+):([0-9]+)$ ]] && [ "$nkeep" -gt 0 ] && [ "${BASH_REMATCH[2]}" != "$VSTREAM" ]; then
      ni="${NEWIDX[${BASH_REMATCH[2]}]}"
      if [ -z "$ni" ]; then [ -n "$LIVE$usedok" ] && { i=$((i+1)); continue; }; passthrough "input option for dropped stream: $a"; fi
      s2+=("${BASH_REMATCH[1]}:$ni" "${args[i+1]}"); i=$((i+1)); continue
    fi
    case "$a" in
      -ss) i=$((i+1)); continue ;;          # seek already done in stage 1
      "-codec:$VSTREAM"|"-c:$VSTREAM"|-codec:v|-c:v) i=$((i+1)); continue ;;  # video is now H.264, not the source codec
      -noaccurate_seek|-accurate_seek) continue ;;
      # a carried bitmap subtitle can take minutes to show its first picture: don't wait 20 s for it
      -analyzeduration) [ -n "$BMPSUB" ] && { s2+=(-analyzeduration 3000000); i=$((i+1)); continue; } ;;
      -live_start_index) i=$((i+1)); continue ;;   # stage 1 reads the HLS now, stage 2 reads the pipe
    esac
    s2+=("$a"); continue
  fi
  if [ "$i" -eq "$in_idx" ]; then s2+=(-i "$FIFO"); i=$((i+1)); continue; fi
  if [ "$i" -eq "$vfc_idx" ]; then i=$((i+1)); continue; fi       # drop video filter graph
  if [ "$i" -eq "$vmap_idx" ]; then s2+=(-map "0:$NV"); i=$((i+1)); continue; fi
  # -map 0:N and [0:N] in filter graphs refer to input streams: point them at the pipe's indices
  if [ "$nkeep" -gt 0 ] && [ "$a" = "-map" ] && [[ "${args[i+1]}" =~ ^0:([0-9]+)(.*)$ ]]; then
    ni="${NEWIDX[${BASH_REMATCH[1]}]}"; [ -n "$ni" ] || passthrough "map of dropped stream ${args[i+1]}"
    s2+=(-map "0:$ni${BASH_REMATCH[2]}"); i=$((i+1)); continue
  fi
  if [ "$nkeep" -gt 0 ] && [ "$a" = "-filter_complex" ]; then
    fcv="${args[i+1]}"; out=""
    while [[ "$fcv" =~ ^([^[]*)\[0:([0-9]+)\](.*)$ ]]; do
      ni="${NEWIDX[${BASH_REMATCH[2]}]}"; [ -n "$ni" ] || passthrough "filter uses dropped stream"
      out+="${BASH_REMATCH[1]}[0:$ni]"; fcv="${BASH_REMATCH[3]}"
    done
    s2+=(-filter_complex "$out$fcv"); i=$((i+1)); continue
  fi
  if [ "$i" -eq "$venc_idx" ]; then
    s2+=(-codec:0 copy)
    # H.264 copied out of MPEG-TS keeps the TS stream type as its tag, which MP4/DASH refuses
    [ -n "$LIVE" ] && [ -n "$MP4OUT" ] && s2+=(-tag:0 avc1)
    i=$((i+1)); continue
  fi
  # Stage 1 already rebased to the file start (-copyts -start_at_zero), so the pipe carries the source
  # timeline. Plex's own -start_at_zero would rebase to the pipe's first packet (the seek point) and
  # break DASH, whose segments must sit at seek-time on the timeline.
  if [ "$a" = "-start_at_zero" ]; then continue; fi
  if [[ "$a" =~ $drop_v0 ]]; then i=$((i+1)); continue; fi
  s2+=("$a")
done

if [ -n "$PLEX_VPU_DRYRUN" ]; then
  echo "STAGE1:"; printf '%q ' "${s1[@]}"; echo
  echo "STAGE2:"; printf '%q ' "$ORIG" "${s2[@]}"; echo
  exit 0
fi

log "hw${HDR:+ (HDR tone-mapped)}: ${W:-src}x${H:-src} ${AVGK}k/${MAXK}k gop=$GOP ss=${SS:-0} in=$INPUT"
log "s1: $(printf '%q ' "${s1[@]}")"
log "s2: $(printf '%q ' "${s2[@]}")"
rm -f "$FIFO"; mkfifo "$FIFO" || passthrough "mkfifo failed"
"${s1[@]}" </dev/null >/dev/null 2> >(grep -v -e "Broken pipe" -e "Error muxing a packet" -e "Last message repeated" >> "$LOG") &
S1PID=$!
# If stage 1 dies straight away (device busy, unsupported input...), use the original transcoder instead.
if [ -n "$LIVE" ]; then sleep 0.3; else sleep 1; fi
if ! kill -0 "$S1PID" 2>/dev/null; then rm -f "$FIFO"; passthrough "stage 1 exited early (see errors above)"; fi
# When stage 1 ends, make sure stage 2 sees EOF even if stage 1 never opened the FIFO, then remove it.
( while kill -0 "$S1PID" 2>/dev/null; do sleep 2; done
  timeout 5 sh -c ': > "$1"' _ "$FIFO" 2>/dev/null; rm -f "$FIFO" ) </dev/null >/dev/null 2>&1 &
# Debug: touch <plex-vpu folder>/debug to log stage 2's own errors here too
if [ -e "$DIR/debug" ]; then
  for k in "${!s2[@]}"; do [ "${s2[k]}" = "-loglevel" ] && [ "${s2[k+1]}" = "quiet" ] && s2[k+1]=error; done
  exec "$ORIG" "${s2[@]}" 2> >(sed "s/^/[$$] s2: /" >> "$LOG")
fi
exec "$ORIG" "${s2[@]}"
