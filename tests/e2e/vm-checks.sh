#!/bin/bash
#
# What only the real VM has, as root in the guest: the Mac on the other side of
# the virtio ports, VirGL on the Mac's GPU, and the shared folder.
#
#   vm-checks.sh USER MAC_TIME_ZONE [SHARE_TOKEN] [VIDEO_ACCEL] [EXPECT_AV1]
#
# SHARE_TOKEN: the content of e2e-from-mac.txt in the shared folder; the
# guest writes e2e-from-guest.txt back. VIDEO_ACCEL: 1 when
# OMARCHY_QEMU_GPU_VIDEO=1 is enabled. EXPECT_AV1: 1 when the Mac host
# supports hardware AV1 decode. Prints "ok", "FAIL" or "note" lines.

set -uo pipefail
user=$1
mac_zone=$2
share_token=${3:-}
video_accel=${4:-0}
expect_av1=${5:-0}
ok() { echo "ok   $*"; }
bad() { echo "FAIL $*"; }
note() { echo "note $*"; }
uid=$(id -u "$user")
as_user() { runuser -u "$user" -- env XDG_RUNTIME_DIR="/run/user/$uid" DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/$uid/bus" "$@"; }

# --- the Mac's ports ---------------------------------------------------------------------
for port in audio clipboard camera battery timezone settings authentication guest awake; do
  [[ -e /dev/virtio-ports/dev.tryomarchy.$port ]] && ok "port dev.tryomarchy.$port" || bad "no port dev.tryomarchy.$port"
done
[[ -s /run/try-omarchy/cmdline ]] && ok "host settings credential published: $(tr '\n' ' ' </run/try-omarchy/cmdline | cut -c1-120)" ||
  bad "no host settings at /run/try-omarchy/cmdline"

for unit in try-omarchy-timezone.service try-omarchy-guest-status.service omarchy-native-battery-bridge.service; do
  [[ $(systemctl is-active "$unit") == active ]] && ok "$unit is active" || bad "$unit is $(systemctl is-active "$unit")"
done
for unit in omarchy-native-audio-bridge.service omarchy-native-camera-bridge.service omarchy-native-clipboard-bridge.service try-omarchy-stay-awake.service; do
  active=$(as_user systemctl --user show "$unit" -p ActiveState | sed 's/^ActiveState=//')
  restarts=$(as_user systemctl --user show "$unit" -p NRestarts | sed 's/^NRestarts=//')
  if [[ $active == active && ${restarts:-0} == 0 ]]; then ok "$unit is active"; else bad "$unit: $active, $restarts restarts"; fi
done

# --- boot -------------------------------------------------------------------------------
# Limine boots the installed kernel, not one the factory image was built with.
owner=$(pacman -Qqo "/usr/lib/modules/$(uname -r)/vmlinuz" 2>/dev/null)
[[ $owner == linux-omarchy ]] && ok "the running kernel $(uname -r) is the installed linux-omarchy $(pacman -Q linux-omarchy | cut -d' ' -f2)" ||
  bad "the running kernel $(uname -r) is not the installed linux-omarchy $(pacman -Q linux-omarchy 2>/dev/null | cut -d' ' -f2)"

# --- integrations ----------------------------------------------------------------------
zone=$(timedatectl show -p Timezone --value)
[[ $zone == "$mac_zone" ]] && ok "the time zone follows the Mac ($zone)" || bad "time zone $zone, the Mac's is $mac_zone"
battery=$(upower -e 2>/dev/null | grep -m1 battery)
if [[ -n $battery ]]; then
  ok "the Mac's battery: $(upower -i "$battery" | awk '/percentage|state:/ { printf "%s %s ", $1, $2 }')"
else
  note "no battery in the guest (a Mac without one, or the bridge is missing)"
fi
if grep -qx 'Mac Camera' /sys/class/video4linux/*/name 2>/dev/null; then ok "the Mac camera is a V4L2 device"
else bad "no Mac Camera V4L2 device"; fi
sink=$(as_user wpctl inspect @DEFAULT_AUDIO_SINK@ 2>/dev/null | awk -F'"' '/node.description/ { print $2; exit }')
[[ -n $sink ]] && ok "PipeWire's default output: $sink" || bad "PipeWire has no default output"
source=$(as_user wpctl inspect @DEFAULT_AUDIO_SOURCE@ 2>/dev/null | awk -F'"' '/node.description/ { print $2; exit }')
[[ -n $source ]] && ok "PipeWire's default input: $source" || bad "PipeWire has no default input"

# --- graphics ------------------------------------------------------------------------------
if as_user cc -O2 -o /tmp/virgl-smoke /ci/virgl-smoke.c -lEGL -lGLESv2 2>/tmp/virgl-smoke.log; then
  output=$(as_user /tmp/virgl-smoke 2>&1)
  if grep -q '^PASS' <<<"$output"; then ok "VirGL renders on the Mac's GPU: $(grep -m1 '^renderer' <<<"$output")"
  else bad "the rendering smoke test failed"; sed 's/^/     /' <<<"$output"; fi
else
  bad "the rendering smoke test does not compile"; tail -5 /tmp/virgl-smoke.log | sed 's/^/     /'
fi

# --- video acceleration ----------------------------------------------------------------
if [[ $video_accel == 1 ]]; then
  vaapi_clip=/tmp/e2e-vaapi-h264.mp4
  rm -f "$vaapi_clip"
  if as_user ffmpeg -hide_banner -loglevel error -y \
    -vaapi_device /dev/dri/renderD128 \
    -f lavfi -i testsrc2=size=320x240:rate=30:duration=1 \
    -vf 'format=nv12,hwupload' -c:v h264_vaapi "$vaapi_clip" && [[ -s $vaapi_clip ]]; then
    ok "VA-API encodes H.264 through /dev/dri/renderD128"
    decode_out=$(as_user ffmpeg -hide_banner -loglevel info \
      -hwaccel vaapi -hwaccel_device /dev/dri/renderD128 \
      -hwaccel_output_format vaapi \
      -i "$vaapi_clip" -vf 'hwdownload,format=yuv420p,showinfo' -f null - 2>&1)
    decode_status=$?
    means=$(grep -oE 'mean:\[[0-9 ]+\]' <<<"$decode_out" || true)
    if ((decode_status == 0)) && [[ -n $means ]] && grep -qv '^mean:\[0 0 0\]$' <<<"$means"; then
      ok "VA-API decodes H.264 with non-zero frames"
    else
      bad "VA-API H.264 decode failed or produced blank frames"
      tail -5 <<<"$decode_out" | sed 's/^/     /'
    fi
    convert_out=$(as_user ffmpeg -hide_banner -loglevel info \
      -hwaccel vaapi -hwaccel_device /dev/dri/renderD128 \
      -hwaccel_output_format vaapi \
      -i "$vaapi_clip" -vf 'hwdownload,format=nv12,showinfo' -f null - 2>&1)
    convert_status=$?
    means=$(grep -oE 'mean:\[[0-9 ]+\]' <<<"$convert_out" || true)
    if ((convert_status == 0)) && [[ -n $means ]] && grep -qvE '^mean:\[0( [0-9]+)*\]$' <<<"$means"; then
      ok "VA-API converts decoded frames to NV12 with non-zero pixels"
    else
      bad "VA-API NV12 conversion failed or produced blank frames"
      tail -5 <<<"$convert_out" | sed 's/^/     /'
    fi
  else
    bad "VA-API H.264 encode failed on /dev/dri/renderD128"
  fi
  rm -f "$vaapi_clip"

  av1_probe_status=2
  if as_user sh -c 'command -v vainfo >/dev/null 2>&1'; then
    vainfo_out=$(as_user vainfo --display drm --device /dev/dri/renderD128 2>&1 || true)
    if grep -qE 'VAProfileAV1Profile0[[:space:]]*:[[:space:]]*VAEntrypointVLD' <<<"$vainfo_out"; then
      av1_probe_status=0
    else
      av1_probe_status=1
    fi
  else
    as_user python3 -c '
import ctypes, os, sys
try:
    va = ctypes.CDLL("libva.so.2")
    va_drm = ctypes.CDLL("libva-drm.so.2")
    va_drm.vaGetDisplayDRM.restype = ctypes.c_void_p
    va.vaInitialize.argtypes = [ctypes.c_void_p, ctypes.POINTER(ctypes.c_int), ctypes.POINTER(ctypes.c_int)]
    va.vaMaxNumEntrypoints.argtypes = [ctypes.c_void_p]
    va.vaQueryConfigEntrypoints.argtypes = [ctypes.c_void_p, ctypes.c_int, ctypes.POINTER(ctypes.c_int), ctypes.POINTER(ctypes.c_int)]
    va.vaTerminate.argtypes = [ctypes.c_void_p]
    fd = os.open("/dev/dri/renderD128", os.O_RDWR)
except OSError:
    sys.exit(2)
try:
    dpy = va_drm.vaGetDisplayDRM(fd)
    if not dpy:
        sys.exit(2)
    maj, min_v = ctypes.c_int(), ctypes.c_int()
    if va.vaInitialize(dpy, ctypes.byref(maj), ctypes.byref(min_v)) != 0:
        sys.exit(2)
    try:
        max_ep = va.vaMaxNumEntrypoints(dpy)
        if max_ep <= 0:
            sys.exit(1)
        eps = (ctypes.c_int * max_ep)()
        num = ctypes.c_int(0)
        rc = va.vaQueryConfigEntrypoints(dpy, 32, eps, ctypes.byref(num))
        sys.exit(0 if rc == 0 and any(eps[i] == 1 for i in range(num.value)) else 1)
    finally:
        va.vaTerminate(dpy)
finally:
    os.close(fd)
' >/dev/null 2>&1
    av1_probe_status=$?
  fi
  if ((av1_probe_status == 0)); then
    encoders_out=$(as_user ffmpeg -hide_banner -encoders 2>/dev/null || true)
    av1_enc=""
    av1_enc_opts=()
    if grep -q ' libsvtav1 ' <<<"$encoders_out"; then
      av1_enc=libsvtav1
      av1_enc_opts=(-preset 10)
    elif grep -q ' libaom-av1 ' <<<"$encoders_out"; then
      av1_enc=libaom-av1
      av1_enc_opts=(-cpu-used 8)
    fi
    if [[ -n $av1_enc ]]; then
      for av1_case in "8-bit:yuv420p:yuv420p" "10-bit:yuv420p10le:p010le"; do
        IFS=: read -r av1_label av1_in_fmt av1_out_fmt <<<"$av1_case"
        av1_clip="/tmp/e2e-vaapi-av1-${av1_label}.ivf"
        av1_sw="/tmp/e2e-vaapi-av1-${av1_label}-sw.yuv"
        av1_hw="/tmp/e2e-vaapi-av1-${av1_label}-hw.yuv"
        rm -f "$av1_clip" "$av1_sw" "$av1_hw"
        if as_user env SVT_LOG=1 ffmpeg -nostdin -hide_banner -loglevel error -y \
          -f lavfi -i testsrc2=size=320x240:rate=30:duration=0.5 \
          -pix_fmt "$av1_in_fmt" -c:v "$av1_enc" "${av1_enc_opts[@]}" "$av1_clip" && [[ -s $av1_clip ]]; then
          av1_out=$(as_user ffmpeg -nostdin -hide_banner -loglevel info -y \
            -hwaccel vaapi -hwaccel_device /dev/dri/renderD128 \
            -hwaccel_output_format vaapi \
            -i "$av1_clip" -vf "hwdownload,format=${av1_out_fmt},showinfo" -f rawvideo "$av1_hw" 2>&1)
          av1_status=$?
          means=$(grep -oE 'mean:\[[0-9 ]+\]' <<<"$av1_out" || true)
          frame_count=$(grep -c '^mean:\[' <<<"$means" || true)
          blank_count=$(grep -cE '^mean:\[0( [0-9]+)*\]$' <<<"$means" || true)
          distinct_checksums=$(grep -oE 'checksum:[0-9A-Fa-f]+' <<<"$av1_out" | sort -u | wc -l | tr -d ' ')
          psnr_ok=0
          psnr_note="software reference decode failed"
          if ((av1_status == 0 && frame_count >= 15 && blank_count == 0 && distinct_checksums >= 10)); then
            if as_user ffmpeg -nostdin -hide_banner -loglevel error -y \
              -i "$av1_clip" -pix_fmt "$av1_out_fmt" -f rawvideo "$av1_sw" && [[ -s $av1_sw && -s $av1_hw ]]; then
              sw_sz=$(stat -c%s "$av1_sw")
              hw_sz=$(stat -c%s "$av1_hw")
              if [[ $sw_sz != "$hw_sz" ]]; then
                psnr_note="size mismatch sw=${sw_sz} hw=${hw_sz}"
              else
                psnr_val=$(as_user ffmpeg -nostdin -hide_banner -loglevel info \
                  -f rawvideo -pix_fmt "$av1_out_fmt" -s 320x240 -r 30 -i "$av1_sw" \
                  -f rawvideo -pix_fmt "$av1_out_fmt" -s 320x240 -r 30 -i "$av1_hw" \
                  -lavfi psnr -f null - 2>&1 | grep -oE 'average:[^ ]+' | tail -1 | cut -d: -f2)
                if python3 -c 'import sys; v=sys.argv[1]; sys.exit(0 if (v=="inf" or (v and float(v)>=40.0)) else 1)' "${psnr_val:-}"; then
                  psnr_ok=1
                  psnr_note="PSNR ${psnr_val} dB"
                else
                  psnr_note="PSNR ${psnr_val:-missing} dB < 40.0 dB"
                fi
              fi
            fi
          fi
          if ((av1_status == 0 && frame_count >= 15 && blank_count == 0 && distinct_checksums >= 10 && psnr_ok == 1)); then
            ok "VA-API decodes ${av1_label} AV1 (${av1_out_fmt}, ${frame_count} frames, ${distinct_checksums} unique, ${psnr_note})"
          else
            bad "VA-API ${av1_label} AV1 decode failed (status=${av1_status}, frames=${frame_count}, blank=${blank_count}, unique=${distinct_checksums}, ${psnr_note})"
            tail -5 <<<"$av1_out" | sed 's/^/     /'
          fi
        else
          bad "failed to generate ${av1_label} AV1 clip with ${av1_enc}"
        fi
        rm -f "$av1_clip" "$av1_sw" "$av1_hw"
      done
    else
      note "no AV1 software encoder in ffmpeg; skipping VA-API AV1 decode check"
    fi
  elif [[ $expect_av1 == 1 ]]; then
    bad "Mac supports hardware AV1 decode, but guest VA-API does not advertise VAProfileAV1Profile0"
  elif ((av1_probe_status == 2)); then
    note "could not query VA-API profiles; skipping VA-API AV1 decode check"
  else
    note "Mac does not support hardware AV1 decode; skipping VA-API AV1 decode check"
  fi
else
  note "hardware video acceleration is off (OMARCHY_QEMU_GPU_VIDEO=0)"
fi

# --- shared folder ---------------------------------------------------------------------
if [[ -n $share_token ]]; then
  if [[ $(cat /mnt/mac/e2e-from-mac.txt 2>/dev/null) == "$share_token" ]]; then ok "the guest reads the Mac's shared folder"
  else bad "the guest cannot read the Mac's file in /mnt/mac"; fi
  if as_user sh -c "printf '%s' '$share_token' >/mnt/mac/e2e-from-guest.txt"; then ok "the user writes to the shared folder"
  else bad "the user cannot write to /mnt/mac"; fi
  link=$(find "/home/$user" -maxdepth 1 -type l -lname '/mnt/mac*' 2>/dev/null | head -1)
  [[ -n $link ]] && ok "the home folder links the share (${link##*/})" || bad "no link to /mnt/mac in the home folder"
fi

# --- guest disk tuning -----------------------------------------------------------------
active_state=""
sub_state=""
tune_result=""
exit_ts=0
for _ in $(seq 1 60); do
  active_state="" sub_state="" tune_result="" exit_ts=0
  while IFS='=' read -r prop val; do
    case "$prop" in
      ActiveState) active_state=$val ;;
      SubState) sub_state=$val ;;
      Result) tune_result=$val ;;
      ExecMainExitTimestampMonotonic) exit_ts=$val ;;
    esac
  done < <(systemctl show -p ActiveState -p SubState -p Result -p ExecMainExitTimestampMonotonic try-omarchy-disk-tuning.service 2>/dev/null || true)
  if [[ $active_state == failed ]] ||
     { [[ $active_state == inactive && $sub_state == dead && $tune_result == success && $exit_ts =~ ^[1-9][0-9]*$ ]]; }; then
    break
  fi
  sleep 0.5
done
if [[ $active_state == inactive && $sub_state == dead && $tune_result == success && $exit_ts =~ ^[1-9][0-9]*$ ]] && [[ -e /var/lib/try-omarchy/btrfs-metadata-single-applied ]]; then
  ok "try-omarchy-disk-tuning.service completed cleanly"
else
  bad "try-omarchy-disk-tuning.service did not complete cleanly ($active_state/$sub_state/$tune_result/$exit_ts)"
fi
if [[ $(cat /proc/sys/vm/dirty_background_bytes 2>/dev/null) == 8388608 ]]; then
  ok "guest disk writeback threshold is set to 8 MiB"
else
  bad "guest disk writeback threshold is $(cat /proc/sys/vm/dirty_background_bytes 2>/dev/null || echo missing)"
fi
btrfs_df=$(btrfs filesystem df / 2>/dev/null || true)
if grep -Eq '^Metadata,[[:space:]]+single:' <<<"$btrfs_df" &&
   grep -Eq '^System,[[:space:]]+single:' <<<"$btrfs_df" &&
   ! grep -Eq '^(Metadata|System),[[:space:]]+DUP:' <<<"$btrfs_df"; then
  ok "root btrfs metadata and system chunks use single profile only"
else
  bad "root btrfs metadata or system chunks still include DUP or lack single"
fi
root_opts=$(findmnt -no OPTIONS / 2>/dev/null || true)
if [[ ,$root_opts, == *,compress=zstd:1,* ]]; then
  ok "root btrfs uses compress=zstd:1"
else
  bad "root btrfs mount options lack compress=zstd:1 ($root_opts)"
fi
if [[ $(findmnt -no FSTYPE -T "/home/$user" 2>/dev/null) == btrfs ]] && as_user python3 -c '
import os, sqlite3
p = os.path.expanduser("~/.e2e-sqlite.db")
for ext in ("", "-wal", "-shm"):
    if os.path.exists(p + ext):
        os.unlink(p + ext)
con = sqlite3.connect(p)
mode = con.execute("PRAGMA journal_mode=WAL").fetchone()[0]
assert mode.lower() == "wal", mode
con.execute("PRAGMA synchronous=FULL")
con.execute("CREATE TABLE t(id INTEGER PRIMARY KEY, v INT)")
con.executemany("INSERT INTO t VALUES (?, ?)", [(i, i * 3) for i in range(200)])
con.commit()
con.close()
con2 = sqlite3.connect(p)
assert con2.execute("PRAGMA integrity_check").fetchone()[0] == "ok"
assert con2.execute("SELECT sum(v) FROM t").fetchone()[0] == 200 * 199 // 2 * 3
con2.close()
'; then
  ok "SQLite WAL commits pass reopen integrity check on btrfs home"
else
  bad "SQLite WAL commit check failed on btrfs home"
fi
