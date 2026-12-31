#!/bin/bash
#
# What only the real VM has, as root in the guest: the Mac on the other side of
# the virtio ports, VirGL on the Mac's GPU, and the shared folder.
#
#   vm-checks.sh USER MAC_TIME_ZONE [SHARE_TOKEN] [VIDEO_ACCEL] [VULKAN_ACCEL]
#
# SHARE_TOKEN: the content of e2e-from-mac.txt in the shared folder; the
# guest writes e2e-from-guest.txt back. VIDEO_ACCEL: 1 when
# OMARCHY_QEMU_GPU_VIDEO=1 is enabled. VULKAN_ACCEL: 1 when
# OMARCHY_QEMU_GPU_VULKAN=1 is enabled. Prints "ok", "FAIL" or "note" lines.

set -uo pipefail
user=$1
mac_zone=$2
share_token=${3:-}
video_accel=${4:-0}
vulkan_accel=${5:-0}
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
else
  note "hardware video acceleration is off (OMARCHY_QEMU_GPU_VIDEO=0)"
fi

# --- Vulkan GPU acceleration (Venus) ---------------------------------------------------
if [[ $vulkan_accel == 1 ]]; then
  cat >/tmp/venus-smoke.c <<'EOF'
#include <dlfcn.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

typedef uint32_t VkFlags;
typedef int32_t VkResult;
typedef void *VkInstance;
typedef void *VkPhysicalDevice;
typedef void *VkDevice;
typedef void (*PFN_vkVoidFunction)(void);
typedef PFN_vkVoidFunction (*PFN_vkGetInstanceProcAddr)(VkInstance, const char *);

typedef struct {
  uint32_t sType; const void *pNext; const char *pApplicationName; uint32_t applicationVersion;
  const char *pEngineName; uint32_t engineVersion; uint32_t apiVersion;
} VkApplicationInfo;
typedef struct {
  uint32_t sType; const void *pNext; VkFlags flags; const VkApplicationInfo *pApplicationInfo;
  uint32_t enabledLayerCount; const char *const *ppEnabledLayerNames;
  uint32_t enabledExtensionCount; const char *const *ppEnabledExtensionNames;
} VkInstanceCreateInfo;
typedef struct {
  uint32_t apiVersion; uint32_t driverVersion; uint32_t vendorID; uint32_t deviceID;
  uint32_t deviceType; char deviceName[256]; uint8_t pipelineCacheUUID[16]; uint8_t rest[4096];
} VkPhysicalDeviceProperties;
typedef struct {
  uint32_t sType; const void *pNext; VkFlags flags; uint32_t queueFamilyIndex;
  uint32_t queueCount; const float *pQueuePriorities;
} VkDeviceQueueCreateInfo;
typedef struct {
  uint32_t sType; const void *pNext; VkFlags flags;
  uint32_t queueCreateInfoCount; const VkDeviceQueueCreateInfo *pQueueCreateInfos;
  uint32_t enabledLayerCount; const char *const *ppEnabledLayerNames;
  uint32_t enabledExtensionCount; const char *const *ppEnabledExtensionNames;
  const void *pEnabledFeatures;
} VkDeviceCreateInfo;

int main(void) {
  void *h = dlopen("libvulkan.so.1", RTLD_NOW | RTLD_LOCAL);
  if (!h) { fprintf(stderr, "dlopen libvulkan.so.1: %s\n", dlerror()); return 1; }
  PFN_vkGetInstanceProcAddr gipa = dlsym(h, "vkGetInstanceProcAddr");
  if (!gipa) { fprintf(stderr, "missing vkGetInstanceProcAddr\n"); return 1; }
  VkResult (*ci)(const VkInstanceCreateInfo *, const void *, VkInstance *) = (void *)gipa(NULL, "vkCreateInstance");
  VkApplicationInfo app = { .sType = 0, .apiVersion = (1u << 22) | (3u << 12) };
  VkInstanceCreateInfo ici = { .sType = 1, .pApplicationInfo = &app };
  VkInstance inst = NULL;
  VkResult r = ci(&ici, NULL, &inst);
  if (r != 0 || !inst) { fprintf(stderr, "vkCreateInstance failed: %d\n", r); return 1; }
  VkResult (*epd)(VkInstance, uint32_t *, VkPhysicalDevice *) = (void *)gipa(inst, "vkEnumeratePhysicalDevices");
  void (*gpdp)(VkPhysicalDevice, VkPhysicalDeviceProperties *) = (void *)gipa(inst, "vkGetPhysicalDeviceProperties");
  VkResult (*cd)(VkPhysicalDevice, const VkDeviceCreateInfo *, const void *, VkDevice *) = (void *)gipa(inst, "vkCreateDevice");
  void (*dd)(VkDevice, const void *) = (void *)gipa(inst, "vkDestroyDevice");
  void (*di)(VkInstance, const void *) = (void *)gipa(inst, "vkDestroyInstance");
  uint32_t count = 8;
  VkPhysicalDevice devs[8];
  r = epd(inst, &count, devs);
  if (r != 0 || count == 0) { fprintf(stderr, "no Vulkan devices (%d)\n", r); di(inst, NULL); return 1; }
  int found = 0;
  char found_name[256] = {0};
  uint32_t found_api = 0;
  for (uint32_t i = 0; i < count; i++) {
    VkPhysicalDeviceProperties props;
    memset(&props, 0, sizeof(props));
    gpdp(devs[i], &props);
    if (strstr(props.deviceName, "Venus") != NULL) {
      float prio = 1.0f;
      VkDeviceQueueCreateInfo qci = { .sType = 2, .queueFamilyIndex = 0, .queueCount = 1, .pQueuePriorities = &prio };
      VkDeviceCreateInfo dci = { .sType = 3, .queueCreateInfoCount = 1, .pQueueCreateInfos = &qci };
      VkDevice dev = NULL;
      r = cd(devs[i], &dci, NULL, &dev);
      if (r != 0 || !dev) { fprintf(stderr, "vkCreateDevice failed on %s: %d\n", props.deviceName, r); di(inst, NULL); dlclose(h); return 1; }
      snprintf(found_name, sizeof(found_name), "%s", props.deviceName);
      found_api = props.apiVersion;
      dd(dev, NULL);
      found = 1;
      break;
    }
  }
  di(inst, NULL);
  dlclose(h);
  if (!found) { fprintf(stderr, "no Virtio-GPU Venus device found among %u devices\n", count); return 1; }
  printf("PASS %s (%u.%u.%u)\n", found_name,
         found_api >> 22, (found_api >> 12) & 0x3ff, found_api & 0xfff);
  return 0;
}
EOF
  if as_user cc -O2 -o /tmp/venus-smoke /tmp/venus-smoke.c -ldl 2>/tmp/venus-smoke.log; then
    if venus_out=$(as_user /tmp/venus-smoke 2>&1) && [[ $venus_out == PASS\ * ]]; then
      ok "Vulkan Venus enumerates and creates a device: ${venus_out#PASS }"
    else
      bad "Vulkan Venus smoke test failed"
      sed 's/^/     /' <<<"$venus_out"
    fi
  else
    bad "Vulkan Venus smoke test did not compile"
    tail -5 /tmp/venus-smoke.log | sed 's/^/     /'
  fi
  rm -f /tmp/venus-smoke /tmp/venus-smoke.c /tmp/venus-smoke.log
else
  note "Vulkan GPU acceleration is off (OMARCHY_QEMU_GPU_VULKAN=0)"
fi

# --- shared folder ---------------------------------------------------------------------
if [[ -n $share_token ]]; then
  pkg_ver=$(pacman -Q try-omarchy 2>/dev/null | awk '{print $2}')
  expect_virtiofs=1
  if [[ -n $pkg_ver ]] && command -v vercmp >/dev/null 2>&1 && [[ $(vercmp "$pkg_ver" 0.1.0-62) -lt 0 ]]; then
    expect_virtiofs=0
  fi
  share_fs=$(findmnt -n -o FSTYPE /mnt/mac 2>/dev/null || true)
  if [[ $expect_virtiofs -eq 1 ]]; then
    if [[ $share_fs == virtiofs ]]; then ok "the shared folder mounts over virtiofs"
    else bad "expected /mnt/mac to mount as virtiofs, got '${share_fs:-unmounted}'"; fi
  else
    share_opts=$(findmnt -n -o OPTIONS /mnt/mac 2>/dev/null || true)
    if [[ $share_fs == 9p && (,$share_opts, == *,cache=readahead,* || ,$share_opts, == *,cache=0x1,*) ]]; then
      ok "the pre-60 shared folder mounts over 9p cache=readahead"
    else
      bad "expected /mnt/mac on pre-60 package to mount as 9p cache=readahead, got '${share_fs:-unmounted}' (${share_opts:-none})"
    fi
  fi
  if [[ $(cat /mnt/mac/e2e-from-mac.txt 2>/dev/null) == "$share_token" ]]; then ok "the guest reads the Mac's shared folder"
  else bad "the guest cannot read the Mac's file in /mnt/mac"; fi
  if as_user sh -c "printf '%s' '$share_token' >/mnt/mac/e2e-from-guest.txt"; then ok "the user writes to the shared folder"
  else bad "the user cannot write to /mnt/mac"; fi
  if [[ $(stat -c '%u:%g' /mnt/mac/e2e-from-guest.txt 2>/dev/null) == "1000:1000" ]]; then ok "shared folder files report guest owner 1000:1000"
  else bad "unexpected shared folder ownership: $(stat -c '%u:%g' /mnt/mac/e2e-from-guest.txt 2>/dev/null || true)"; fi
  if [[ $expect_virtiofs -eq 1 ]]; then
    if as_user python3 - <<'PY'
import mmap, os, sqlite3, tempfile
with tempfile.TemporaryDirectory(dir="/mnt/mac") as d:
    p = os.path.join(d, "map.bin")
    with open(p, "w+b") as f:
        f.write(b"a" * 4096)
        f.flush()
        with mmap.mmap(f.fileno(), 4096, mmap.MAP_SHARED, mmap.PROT_READ | mmap.PROT_WRITE) as m:
            m[0:4] = b"virt"
            m.flush()
    assert open(p, "rb").read(4) == b"virt"
    db = sqlite3.connect(os.path.join(d, "test.db"))
    mode = db.execute("PRAGMA journal_mode=WAL").fetchone()[0]
    assert mode.lower() == "wal", f"expected wal journal mode, got {mode!r}"
    db.execute("CREATE TABLE t(x INT)")
    db.execute("INSERT INTO t VALUES (42)")
    db.commit()
    assert db.execute("SELECT x FROM t").fetchone() == (42,)
    db.close()
PY
    then ok "shared folder supports writable MAP_SHARED and SQLite WAL"
    else bad "shared folder MAP_SHARED or SQLite WAL check failed"; fi
  fi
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
