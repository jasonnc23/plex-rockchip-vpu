# plex-rockchip-vpu

Hardware video transcoding for **Plex Media Server on Rockchip SoCs** (RK3576, probably RK3588), using the VPU (MPP) and RGA scaler through [jellyfin-ffmpeg](https://github.com/jellyfin/jellyfin-ffmpeg).

Plex has no Rockchip hardware transcoding. This project puts a small shell wrapper in front of Plex's own transcoder: the video part of a transcode runs on the VPU, and Plex's transcoder still does everything else (audio, segmenting, DASH/HLS, progress reporting). Anything the wrapper doesn't recognise goes to Plex's original transcoder unchanged.

> Unofficial and unsupported by Plex. It works by replacing a file inside the Plex container at every start. Keep the kill switch in mind (see below).

## Tested on

| | |
|---|---|
| Hardware | UGREEN NASync DH2300 (RK3576, 4 GB) |
| OS / kernel | UGOS Pro, Rockchip BSP kernel 6.1 |
| Container | `lscr.io/linuxserver/plex` (arm64), run with `PUID=0`/`PGID=0` |
| Clients | Plex Android, LG webOS TV app, Plex Web (DASH) |

Results on that box: 1080p H.264 → 720p and 4K HEVC → 1080p/720p at real time or faster, seeking works, two 4K transcodes at once. HDR10, HLG and Dolby Vision with an HDR10 base layer are tone-mapped to SDR.

**Not tested:** RK3588/RK3568 boards, the native and official-image installs (checked only against a simulated Plex install), other NAS brands, non-BSP (mainline) kernels, other Plex images, running with a non-root `PUID`. Reports welcome.

## How it works

For a plain software video transcode (Plex asks for `libx264` with only scale/format/tone-map filters):

1. **Stage 1** (jellyfin-ffmpeg): VPU decode → RGA scale → `h264_rkmpp` encode at Plex's bitrate, keyframe grid and seek point. Every other stream is copied. Output is Matroska into a FIFO (MPEG-TS for Live TV, see below).
2. **Stage 2** (Plex's original transcoder): reads the FIFO with video set to `copy` and runs the rest of Plex's command exactly as asked.

Passed to Plex's original transcoder untouched: burned-in subtitles, deinterlacing, crop/pad and other filters, audio-only jobs, thumbnails, intro/credit detection, Dolby Vision profile 5, and anything that fails to parse. If stage 1 dies at start-up, the job falls back to stock too.

**Live TV** (Plex DVR with an HDHomeRun, or Threadfin/xTeVe emulating one) works the same way: stage 1 reads Plex's live session, carries only the streams Plex uses, and pipes MPEG-TS instead of Matroska.

No binaries are shipped here. The installer copies jellyfin-ffmpeg out of the official `jellyfin/jellyfin` image on your machine.

## Requirements

- arm64 Rockchip host with the BSP kernel: `/dev/mpp_service`, `/dev/rga`, `/dev/dma_heap`, `/dev/dri` must exist
- Plex installed one of these ways:
  - **`linuxserver/plex` container**: tested. Follow [Install (Docker)](#install-docker).
  - **Official `plexinc/pms-docker` container**: same steps, one different mount (see step 4). Not yet tested on hardware.
  - **Native Plex package** (`plexmediaserver` .deb under systemd, e.g. Armbian, Ubuntu or Debian on an RK3588 board): see [Install (native Plex)](#install-native-plex-no-docker). Not yet tested on hardware.
- Plex Pass should not be needed for this: Plex's software transcoding is free, and the wrapper takes over those software transcodes rather than using Plex's hardware option. (Plex's own rules for remote streaming still apply.) Tested only on a server with Plex Pass so far.

## Install (Docker)

### 1. Get a root shell on the NAS

On UGREEN UGOS Pro: **Control Panel > Terminal**, tick **Enable SSH** (port 22). Other NAS systems have a similar switch.

From a computer on the same network:

```sh
ssh <admin-user>@<nas-ip>     # your NAS admin account; the username is case-sensitive
sudo -i                       # become root (asks for the same password again)
```

UGOS doesn't allow logging in as `root` directly. A `Could not chdir to home directory` warning on login is harmless. If you get `Permission denied`, check the account is an administrator and the username's capitalisation matches Control Panel > Users.

### 2. Find your Plex config folder and compose file

```sh
docker inspect plex --format '{{range .Mounts}}{{if eq .Destination "/config"}}{{.Source}}{{end}}{{end}}'
docker inspect plex --format '{{index .Config.Labels "com.docker.compose.project.working_dir"}}'
```

The first line is your config folder (use it as `PLEX_CONFIG` below), the second is the folder holding your `docker-compose.yaml`. Change `plex` if your container has another name.

### 3. Download and run the installer

`git` usually isn't installed on NAS systems, so download the archive:

```sh
cd /tmp
curl -L https://github.com/jasonnc23/plex-rockchip-vpu/archive/refs/heads/main.tar.gz | tar xz
cd plex-rockchip-vpu-main
PLEX_CONFIG=/path/to/plex/config bash ./install.sh
```

(`bash ./install.sh` rather than `./install.sh`: some NAS systems, UGOS included, mount `/tmp` so scripts there can't be run directly.)

The installer:

- checks the Rockchip devices exist
- pulls `jellyfin/jellyfin:latest` and copies its ffmpeg (plus the libraries it needs) to `$PLEX_CONFIG/jellyfin-ffmpeg`
- installs `$PLEX_CONFIG/custom-cont-init.d/50-plex-vpu.sh` and `$PLEX_CONFIG/plex-vpu/transcoder-wrapper.sh`
- prints the compose lines to add, with your host's `video`/`render` group IDs filled in

### 4. Add the compose lines and recreate the container

The installer does not touch your compose file. Open it in an editor (`nano` or `vi`, in the folder from step 2), add the lines it printed (compare with [`docker-compose.example.yml`](docker-compose.example.yml)), save, then:

```sh
cd /path/to/compose/folder
docker compose up -d --force-recreate
docker logs plex 2>&1 | grep plex-vpu      # expect: [plex-vpu] stub installed
```

**Official `plexinc/pms-docker` image:** it has no `/custom-cont-init.d` folder. Instead of the `custom-cont-init.d` volume line, mount the script into its start-up folder:

```yaml
      - "/path/to/plex/config/custom-cont-init.d/50-plex-vpu.sh:/etc/cont-init.d/50-plex-vpu.sh:ro"
```

On UGOS you can also paste the edited compose into Docker > Project in the web UI, if your version has an Edit button there.

### 5. Check it works

Play something with a low quality setting on a client (for example 720p 2 Mbps) and watch the log:

```sh
tail -f /path/to/plex/config/plex-vpu/plex-vpu.log
```

A line starting `hw:` means the VPU took the job. `passthrough:` lines say why a job went to Plex's own transcoder.

## Install (native Plex, no Docker)

For Plex installed from Plex's `.deb` package and run by systemd (`plexmediaserver.service`), typical on RK3588 boards running Armbian or the vendor's Ubuntu/Debian image. You need the board vendor's (BSP) kernel: check that `ls /dev/mpp_service /dev/rga` finds both.

You need jellyfin-ffmpeg one of two ways:
- **Jellyfin's apt package** (`jellyfin-ffmpeg7` from repo.jellyfin.org, see [Jellyfin's Linux install docs](https://jellyfin.org/docs/general/installation/linux)). It installs to `/usr/lib/jellyfin-ffmpeg`, and the installer finds it there.
- **Or Docker installed on the board**, and the installer copies it from the Jellyfin image to `/opt/jellyfin-ffmpeg`.

Then:

```sh
cd /tmp
curl -L https://github.com/jasonnc23/plex-rockchip-vpu/archive/refs/heads/main.tar.gz | tar xz
cd plex-rockchip-vpu-main
sudo bash ./install-native.sh
```

The installer:

- checks the devices and that the ffmpeg it found has the `h264_rkmpp` encoder
- puts the wrapper in `/var/lib/plex-vpu` and the stub installer in `/usr/local/lib/plex-vpu`
- adds `/etc/systemd/system/plexmediaserver.service.d/plex-vpu.conf`, which re-applies the stub before every Plex start. Plex package updates restart the service, so they're covered automatically.
- gives the Plex service the `video` and `render` groups, and adds a udev rule (`/etc/udev/rules.d/99-plex-vpu.rules`) only if Plex still can't open the VPU devices
- restarts Plex

Then play something at a low quality setting and check `/var/lib/plex-vpu/plex-vpu.log` for `hw:` lines.

## Day to day

The plex-vpu folder is `$PLEX_CONFIG/plex-vpu` for Docker installs and `/var/lib/plex-vpu` for native ones.

| What | How |
|---|---|
| Turn it off (all transcodes go stock) | `touch <plex-vpu folder>/disable` (no restart) |
| Turn it back on | `rm <plex-vpu folder>/disable` |
| Log every Plex transcoder call (debugging) | `touch <plex-vpu folder>/capture`, output in `<plex-vpu folder>/transcoder-capture.log` |
| Update the wrapper | re-run the installer (Docker: with `SKIP_FFMPEG=1`), or overwrite `transcoder-wrapper.sh` (no restart) |
| Refresh jellyfin-ffmpeg | Docker: re-run `install.sh`, then recreate the container. Native: update the apt package, or re-run `install-native.sh` |
| Log stage 2's own errors (debugging) | `touch <plex-vpu folder>/debug`, errors go to `plex-vpu.log` |
| Dry run (print both commands) | `PLEX_VPU_DRYRUN=1 transcoder-wrapper.sh <plex args>` |

The wrapper log rotates at 5 MB. Plex updates are covered: the stub is re-installed every time the container (or, natively, the Plex service) starts.

## Limits

- Output video is always H.264.
- HDR tone mapping runs on the CPU (RK3576's RGA can't output 10-bit), after the VPU/RGA have shrunk the picture. Fine for one or two 720p/1080p streams; slight banding is possible.
- Dolby Vision profile 5 is left to Plex (which may refuse it).
- Burned-in subtitles use Plex's software path.
- A Plex update that changes its transcoder arguments makes the wrapper fall back to stock for what it doesn't recognise. Worst case, use the kill switch.
- A kernel or firmware update that drops `/dev/mpp_service` or `/dev/rga` stops the container starting with those devices listed. Remove them from the compose to get stock Plex back.

### Live TV through Threadfin or xTeVe

If Live TV won't start in Plex at all (it spins, then says the session has ended), check this before blaming plex-vpu: stock Plex fails the same way. The cause is Threadfin's default FFmpeg buffer options: `-map 0:v` copies *every* quality variant of an HLS channel, so Plex gets several video tracks. In Threadfin go to Settings > FFmpeg options and change `-map 0:v` to `-map 0:v:0`. Real HDHomeRun tuners send a single video track and don't need this.

## Uninstall

```sh
sudo PLEX_CONFIG=/path/to/plex/config bash ./uninstall.sh
```

Then remove the plex-vpu lines from your compose file and `docker compose up -d --force-recreate`. A fresh container has Plex's original transcoder.

Native install: `sudo bash ./uninstall-native.sh` removes everything it added, puts the original `Plex Transcoder` back and restarts Plex.

## Files

- `install.sh` / `uninstall.sh`: setup and removal for Docker installs
- `install-native.sh` / `uninstall-native.sh`: setup and removal for native (systemd) installs
- `lib/copy-ffmpeg.sh`: shared helpers (copying jellyfin-ffmpeg out of the Jellyfin image, device checks)
- `custom-cont-init.d/50-plex-vpu.sh`: runs before Plex starts, moves `Plex Transcoder` to `Plex Transcoder.orig` and installs a stub that calls the wrapper
- `plex-vpu/transcoder-wrapper.sh`: the logic
- `docker-compose.example.yml`: compose additions

## Credits

- [jellyfin-ffmpeg](https://github.com/jellyfin/jellyfin-ffmpeg) and the nyanmisaka Rockchip MPP/RGA work that makes the hardware path possible
- The [Hunder guide](https://hunder.jp/posts/jellyfin-12-hardware-transcoding-docker-ugreen-dh2300) for the DH2300 container device setup
- Earlier Plex transcoder replacement projects (raspi-plex-transcode, Plex-Remote-Transcoder, UnicornTranscoder) for showing PMS accepts a substituted transcoder

## License

MIT. jellyfin-ffmpeg and Plex are under their own licenses and are not distributed here.
