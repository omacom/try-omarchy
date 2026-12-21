#!/bin/bash
#
# Contract test for run-qemu-gpu.sh: a fake app bundle with shimmed QEMU,
# helper and zstd, driven mostly through the dry-run path. Checks the UEFI
# boot, the host-settings credential, the integration package offer, storage
# layout, resets, disposable VMs, input validation and the progress lines the
# app reads. Runs no VM.

set -euo pipefail
# An unexpected failure (such as a launch whose error output is captured)
# would otherwise end the test without a word.
trap 'printf "run-qemu-gpu.test: unexpected failure at line %s\n" "$LINENO" >&2' ERR

test_dir=$(cd "$(dirname "$0")" && pwd -P)
macos_dir=$(cd "$test_dir/.." && pwd -P)

fail() {
  printf 'run-qemu-gpu.test: %s\n' "$*" >&2
  exit 1
}

assert_contains() {
  [[ $1 == *"$2"* ]] || fail "expected output to contain [$2], got [$1]"
}

assert_not_contains() {
  [[ $1 != *"$2"* ]] || fail "expected output not to contain [$2]"
}

test_root=$(mktemp -d '/private/tmp/omarchy-qemu-test.XXXXXX')
stale_runs=()
trap '/bin/rm -rf "$test_root" ${stale_runs[@]+"${stale_runs[@]}"}' EXIT HUP INT TERM

app="$test_root/Try Omarchy.app"
resources="$app/Contents/Resources"
shims="$test_root/bin"
mkdir -p "$app/Contents/MacOS" "$resources/guest" "$resources/guest-packages" "$resources/firmware" \
  "$resources/runtime/bin" "$resources/scripts" "$shims"
cp "$macos_dir/run-qemu-gpu.sh" "$macos_dir/qemu-port-forwarding.sh" "$macos_dir/qemu-networking.sh" \
  "$macos_dir/network-identity.py" "$resources/scripts/"
chmod 755 "$resources/scripts/run-qemu-gpu.sh"

cat >"$app/Contents/MacOS/omarchy-vm-helper" <<'SH'
#!/bin/bash
case $1 in
  --host-keyboard-geometry) echo "${FAKE_KEYBOARD-jis}" ;;
  --host-caps-lock-input) printf '%s\n' "${FAKE_CAPS_LOCK_INPUT-}" ;;
  --host-display-cutouts) printf '%s\n' "${FAKE_DISPLAY_CUTOUTS-3024x1964:64,2048x1330:44}" ;;
  --host-display-layout) printf '%s\n' "${FAKE_DISPLAY_LAYOUT-Virtual-1:0x0}" ;;
  --host-display-panel) printf '%s\n' "${FAKE_DISPLAY_PANEL-Virtual-1}" ;;
  --host-display-pixels) printf '%s\n' "${FAKE_DISPLAY_PIXELS-3024x1964}" ;;
  --host-max-ipa-bits) printf '%s\n' "${FAKE_MAX_IPA_BITS-40}" ;;
  --host-timezone) echo America/Sao_Paulo ;;
  --sparsify) exit 0 ;;
  *) exit 1 ;;
esac
SH
# The fake QEMU carries the project's patch markers, answers -device help and
# records every other invocation. It never starts: a real launch fails with
# "QEMU exited before it was ready" after the storage work is done.
write_qemu() { # extra-markers...
  cat >"$resources/runtime/bin/Try Omarchy" <<SH
#!/bin/bash
# TryOmarchy.icns OMARCHY_SDL_AUDIO_CONTROL_DIRECTORY guest_owner_uid $*
if [[ "\$*" == "-device help" ]]; then
  for device in hda-micro intel-hda virtconsole virtserialport virtio-balloon-pci virtio-9p-pci \\
    virtio-fs-pci virtio-blk-pci virtio-gpu-gl-pci virtio-keyboard-pci virtio-net-pci virtio-rng-pci \\
    virtio-serial-pci virtio-tablet-pci virtio-pinch-pci qemu-xhci usb-kbd usb-host; do
    printf 'name "%s", bus PCI\n' "\$device"
  done
  exit 0
fi
# The nested-virtualization probe fails, as on M1/M2 Macs.
[[ "\$*" == *"-qmp stdio"* ]] && exit 1
printf '%s\n' "\$*" "TRYOMARCHY_DISPLAY_LAYOUT=\${TRYOMARCHY_DISPLAY_LAYOUT-unset}" >>"$test_root/qemu-invocations"
printf '%s -> %s\n' "\$0" "\$(readlink "\$0")" >>"$test_root/qemu-executables"
info="\$(dirname "\$0")/../Info.plist"
if [[ -f \$info ]]; then
  for key in CFBundleExecutable CFBundleName CFBundleDisplayName CFBundlePackageType; do
    printf '%s=%s\n' "\$key" "\$(/usr/bin/plutil -extract "\$key" raw -o - "\$info")" >>"$test_root/qemu-executables"
  done
fi
exit 1
SH
  chmod 755 "$resources/runtime/bin/Try Omarchy"
}
write_qemu 'exact bus 0 matching' 'host-keys must be keycodes' 'media-keys=on|off' 'optional +ctrl, +opt, +shift or +cmd'
# The fake factory is stored uncompressed; "decompressing" copies it.
cat >"$resources/runtime/bin/zstd" <<'SH'
#!/bin/bash
while (($#)); do
  case $1 in
    -o) out=$2; shift 2 ;;
    -*) shift ;;
    *) in=$1; shift ;;
  esac
done
if [[ -n ${FAKE_ZSTD_FAIL:-} ]]; then
  printf 'partial' >"$out"
  exit 1
fi
if [[ -n ${FAKE_ZSTD_HALFWAY:-} ]]; then
  head -c $(($(/usr/bin/stat -f %z "$in") / 2)) "$in" >"$out"
  sleep 1
fi
cp "$in" "$out"
SH
printf '#!/bin/sh\nexit 0\n' >"$shims/codesign"
# Homebrew or Nix can put GNU coreutils first in PATH, where stat -f and cp -c fail.
cat >"$shims/stat" <<'SH'
#!/bin/bash
echo "run-qemu-gpu.test: the launcher ran stat from PATH: $*" >&2
exit 97
SH
cat >"$shims/cp" <<'SH'
#!/bin/bash
[[ $1 == -c ]] && { echo "run-qemu-gpu.test: the launcher ran cp -c from PATH" >&2; exit 97; }
exec /bin/cp "$@"
SH
# The launcher sizes the VM from the host. Report a 10-core, 16 GiB Mac, so
# the result does not depend on the machine running the test.
cat >"$shims/sysctl" <<'SH'
#!/bin/bash
case $* in
  "-n hw.logicalcpu") echo 10 ;;
  "-n hw.memsize") echo 17179869184 ;;
  *) exec /usr/sbin/sysctl "$@" ;;
esac
SH
chmod 755 "$app/Contents/MacOS/omarchy-vm-helper" "$resources/runtime/bin/zstd" "$shims/codesign" "$shims/sysctl" "$shims/stat" "$shims/cp"

dd if=/dev/zero of="$resources/guest/omarchy-aarch64-edge.img.zst" bs=1048576 count=4 2>/dev/null
sha=$(shasum -a 256 "$resources/guest/omarchy-aarch64-edge.img.zst" | cut -d' ' -f1)
cat >"$resources/guest/factory.json" <<JSON
{"format":1,"kind":"upstream-shell-factory","boot":"uefi-limine",
 "disk":{"path":"omarchy-aarch64-edge.img","bytes":4194304,"sha256":"$sha"},
 "compressed":{"path":"omarchy-aarch64-edge.img.zst","sha256":"$sha"}}
JSON
printf 'firmware' >"$resources/firmware/edk2-aarch64-code.fd"
printf 'package' >"$resources/guest-packages/try-omarchy-0.2.0-1-aarch64.pkg.tar.zst"

state="$test_root/state"
launch_env=()
launch() { # args...
  env PATH="$shims:$PATH" OMARCHY_QEMU_GPU_STATE_ROOT="$state" OMARCHY_QEMU_GPU_DRY_RUN=1 \
    OMARCHY_QEMU_GPU_CPUS=4 OMARCHY_QEMU_GPU_MEMORY_MIB=2048 ${launch_env[@]+"${launch_env[@]}"} \
    "$resources/scripts/run-qemu-gpu.sh" "$@" 2>&1 | LC_ALL=C sed 's/\\//g'
  return "${PIPESTATUS[0]}"
}
qemu_ran() {
  [[ -s $test_root/qemu-invocations ]]
}

# Inspect-only reports the factory identity and size for build-app.sh.
record=$(env OMARCHY_QEMU_GPU_INSPECT_ONLY=1 "$resources/scripts/run-qemu-gpu.sh")
[[ $record == "$sha"$'\t'4194304 ]] || fail "unexpected inspect record: $record"

# --- a first persistent launch creates the VM from the factory -----------------
launch_env=(OMARCHY_QEMU_GPU_PORT_FORWARDS=tcp:2222:22 OMARCHY_QEMU_GPU_LOCALE=ja_JP.UTF-8 OMARCHY_QEMU_GPU_DISK_GIB=1)
output=$(launch)
assert_contains "$output" "[qemu-gpu] Launch phase: checking"
assert_contains "$output" "[qemu-gpu] Launch phase: verifying"
assert_contains "$output" "[qemu-gpu] Launch phase: preparing"
assert_contains "$output" "[qemu-gpu] Launch phase: finishing"
assert_contains "$output" "if=pflash,format=raw,readonly=on,file=$resources/firmware/edk2-aarch64-code.fd"
assert_contains "$output" "if=pflash,format=raw,file=$state/shell/efi-vars.fd"
assert_contains "$output" "-boot menu=on,splash-time=0"
assert_not_contains "$output" " -kernel "
assert_not_contains "$output" " -append "
assert_not_contains "$output" "dev.tryomarchy.fido.v2"
host_settings='omarchy.qemu_virgl=1 omarchy.virgl_dual_source=1 tryomarchy.ssh_access=1 tryomarchy.keyboard=jis tryomarchy.display_cutouts=3024x1964:64,2048x1330:44 tryomarchy.locale=ja_JP.UTF-8 tryomarchy.timezone=America/Sao_Paulo'
assert_contains "$output" "host settings: $host_settings"
assert_contains "$output" "io.systemd.credential.binary:tryomarchy.host=$(printf '%s' "$host_settings" | base64 | tr -d '\n')"
package=$(printf '%s' try-omarchy-0.2.0-1-aarch64.pkg.tar.zst | base64 | tr -d '\n')
assert_contains "$output" "io.systemd.credential.binary:tryomarchy.package=$package"
assert_contains "$output" "mount_tag=tryomarchy-packages"
assert_contains "$output" "hostfwd=tcp:127.0.0.1:2222-:22"
assert_contains "$output" "Nested virtualization is off"
assert_not_contains "$output" "virtualization=on"
assert_contains "$output" "-add-fd fd=9,set=77,opaque=omarchy-persistent-lock"
# The app accepts only this QMP path shape (QEMUGPULauncher.qmpSocketPath).
[[ $output =~ unix:/tmp/omarchy-qemu-gpu\.[A-Za-z0-9]{6}/qmp\.sock, ]] || fail "the QMP socket path is not one the app accepts"
for port in 'nr=0,chardev=omarchy-hvc0' 'nr=1,chardev=omarchy-audio-bridge,name=dev.tryomarchy.audio' \
  'nr=2,chardev=omarchy-clipboard-bridge,name=dev.tryomarchy.clipboard' \
  'nr=3,chardev=omarchy-authentication-bridge,name=dev.tryomarchy.authentication' \
  'nr=4,chardev=omarchy-camera-bridge,name=dev.tryomarchy.camera' 'nr=5,chardev=omarchy-guest-status,name=dev.tryomarchy.guest' \
  'nr=6,chardev=omarchy-settings-bridge,name=dev.tryomarchy.settings' 'nr=7,chardev=omarchy-battery-bridge,name=dev.tryomarchy.battery' \
  'nr=8,chardev=omarchy-timezone-bridge,name=dev.tryomarchy.timezone' \
  'nr=9,chardev=omarchy-display-layout,name=dev.tryomarchy.display' \
  'nr=10,chardev=omarchy-stay-awake,name=dev.tryomarchy.awake'; do
  assert_contains "$output" "$port"
done
[[ -f $state/shell/disk.img && -f $state/shell/efi-vars.fd && -f $state/shell/vm.json && -f $state/shell-factory/$sha.img ]] ||
  fail "the persistent VM was not created"
# A dry run never grows the disk.
[[ $(/usr/bin/stat -f %z "$state/shell/disk.img") == 4194304 ]] || fail "a dry run grew the disk"
[[ $(/usr/bin/stat -f %z "$state/shell/efi-vars.fd") == 67108864 ]] || fail "the variable store is not 64 MiB"
[[ $(/usr/bin/stat -f %Lp "$state/shell/disk.img") == 600 && $(/usr/bin/stat -f %Lp "$state") == 700 ]] || fail "the VM is not private"
[[ $(<"$state/.omarchy-qemu-storage") == omarchy-qemu-storage-root-v1 ]] || fail "no storage-root marker"
qemu_ran && fail "a dry run started QEMU"

# Opting in probes EL2 on macOS 26 or newer and falls back when the probe fails.
cat >"$shims/sw_vers" <<'SH'
#!/bin/bash
echo 26.6.2
SH
chmod 755 "$shims/sw_vers"
launch_env=(OMARCHY_QEMU_GPU_NESTED_VIRT=1)
output=$(launch)
assert_contains "$output" "Nested virtualization is unavailable"
assert_not_contains "$output" "virtualization=on"
rm "$shims/sw_vers"
launch_env=()

# QEMU's reboot, shutdown and monitor policy: one QMP controller, no debugger.
[[ $(grep -o -- "-action reboot=reset,shutdown=poweroff" <<<"$output" | wc -l | tr -d ' ') == 1 ]] ||
  fail "QEMU must reset on reboot and power off on shutdown"
[[ $(grep -o -- " -qmp " <<<"$output" | wc -l | tr -d ' ') == 1 ]] || fail "QEMU must expose exactly one QMP socket"
assert_contains "$output" "-monitor none"
for forbidden in -no-reboot -no-shutdown ' -gdb ' ' -s '; do
  assert_not_contains "$output" "$forbidden"
done
assert_contains "$output" "-device qemu-xhci,id=omarchy-usb,streams=off"
assert_contains "$output" "-device usb-kbd,bus=omarchy-usb.0,id=omarchy-boot-keyboard"
assert_not_contains "$output" "usb-host"
# Unset keeps the app's defaults: brightness, Mission Control, Spotlight,
# Dictation, Do Not Disturb.
assert_contains "$output" "swap-opt-cmd=off,host-keys=131:144:145:160:176:177:178 "
assert_not_contains "$output" "media-keys="

# --- Caps Lock follows the Mac input source only on a non-JIS Mac with an input method --
assert_contains "$output" "Caps Lock input: caps-lock"
output=$(FAKE_KEYBOARD=ansi FAKE_CAPS_LOCK_INPUT=hangul launch)
assert_contains "$output" "Caps Lock input: hangul"
output=$(FAKE_KEYBOARD=ansi FAKE_CAPS_LOCK_INPUT=input-method launch)
assert_contains "$output" "Caps Lock input: input-method"
output=$(FAKE_CAPS_LOCK_INPUT=input-method launch)
assert_contains "$output" "Caps Lock input: caps-lock"
output=$(FAKE_KEYBOARD=iso FAKE_CAPS_LOCK_INPUT=hangul launch)
assert_contains "$output" "Caps Lock input: hangul"
output=$(FAKE_CAPS_LOCK_INPUT=hangul launch)
assert_contains "$output" "Caps Lock input: caps-lock"
output=$(FAKE_KEYBOARD=ansi FAKE_CAPS_LOCK_INPUT=other TRYOMARCHY_CAPS_LOCK=hangul launch)
assert_contains "$output" "Caps Lock input: caps-lock"

# --- the camera housing reaches the guest only from a notched Mac --------------------
output=$(FAKE_DISPLAY_CUTOUTS= launch)
assert_contains "$output" "host settings: omarchy.qemu_virgl=1"
assert_not_contains "$output" "tryomarchy.display_cutouts"
output=$(TRYOMARCHY_NOTCH=0 launch)
assert_not_contains "$output" "tryomarchy.display_cutouts"
# The launcher's Camera notch setting, off.
output=$(OMARCHY_QEMU_GPU_NOTCH=0 launch)
assert_not_contains "$output" "tryomarchy.display_cutouts"
output=$(OMARCHY_QEMU_GPU_NOTCH=1 launch)
assert_contains "$output" "tryomarchy.display_cutouts=3024x1964:64,2048x1330:44"
output=$(OMARCHY_QEMU_GPU_NOTCH=yes launch) && fail "an invalid notch setting launched"
assert_contains "$output" "OMARCHY_QEMU_GPU_NOTCH must be 0 or 1"
output=$(FAKE_DISPLAY_CUTOUTS='3024x1964:64 tryomarchy.ssh_from=any' launch)
assert_contains "$output" "ignoring unexpected display cutouts"
assert_not_contains "$(grep "host settings:" <<<"$output")" "tryomarchy.display_cutouts"
assert_not_contains "$(grep "host settings:" <<<"$output")" "ssh_from"

# --- the window, the Dock and the menus follow the product -----------------------------
assert_contains "$output" " -name guest=Try Omarchy "
assert_contains "$output" "Product icon: none"
printf 'icon' >"$resources/TryOmarchy.icns"
printf 'icon' >"$test_root/Installer.icns"
output=$(launch)
assert_contains "$output" "Product icon: $resources/TryOmarchy.icns"
output=$(OMARCHY_PRODUCT_NAME='Omarchy, Installer' OMARCHY_PRODUCT_ICON="$test_root/Installer.icns" launch)
assert_contains "$output" "/product/Omarchy, Installer.app/Contents/MacOS/Omarchy, Installer -name guest=Omarchy,, Installer "
assert_contains "$output" "Product icon: $test_root/Installer.icns"
output=$(OMARCHY_PRODUCT_NAME='Omarchy/Installer' launch)
assert_contains "$output" "$resources/runtime/bin/Try Omarchy -name guest=Omarchy/Installer "
# 64 flags are 512 bytes, over the 255-byte limit for a file name.
flags=$(printf '\xf0\x9f\x87\xa7\xf0\x9f\x87\xb7%.0s' {1..64})
output=$(OMARCHY_PRODUCT_NAME=$flags launch)
assert_contains "$output" "$resources/runtime/bin/Try Omarchy -name "
assert_not_contains "$output" "/product/"
# The bundle adds .app, so 252 bytes no longer fit.
long_name=$(printf 'x%.0s' {1..252})
output=$(OMARCHY_PRODUCT_NAME=$long_name launch)
assert_contains "$output" "$resources/runtime/bin/Try Omarchy -name guest=$long_name "
output=$(OMARCHY_PRODUCT_NAME='Omarchy & <Co>' launch)
assert_contains "$output" "/product/Omarchy & <Co>.app/Contents/MacOS/Omarchy & <Co> -name "
for icon in Installer.icns "$test_root/missing.icns" "$test_root"; do
  output=$(OMARCHY_PRODUCT_ICON=$icon launch) && fail "the product icon $icon was accepted"
  assert_contains "$output" "OMARCHY_PRODUCT_ICON must be the absolute path of an icon file"
done
for name in ' Omarchy' 'Omarchy ' $'Omarchy\nInstaller'; do
  output=$(OMARCHY_PRODUCT_NAME=$name launch) && fail "the product name [$name] was accepted"
  assert_contains "$output" "OMARCHY_PRODUCT_NAME must be a single-line name"
done
rm "$resources/TryOmarchy.icns"

# --- an app without settings or Stay Awake leaves their ports out ---------------------
output=$(OMARCHY_QEMU_GPU_BRIDGES='clipboard authentication camera battery timezone' launch)
assert_not_contains "$output" "dev.tryomarchy.settings"
assert_not_contains "$output" "dev.tryomarchy.awake"
assert_contains "$output" "name=dev.tryomarchy.clipboard"
output=$(OMARCHY_QEMU_GPU_BRIDGES='stay-awake' launch)
assert_contains "$output" "name=dev.tryomarchy.awake"
output=$(OMARCHY_QEMU_GPU_BRIDGES='clipboard network' launch) && fail "an unknown bridge launched"
assert_contains "$output" "OMARCHY_QEMU_GPU_BRIDGES names an unknown bridge: network"

# --- a storage layout from a newer core is refused, not migrated --------------------
cp "$state/shell/vm.json" "$test_root/vm.json"
printf '{"format":2,"kind":"upstream-shell-vm"}\n' >"$state/shell/vm.json"
output=$(launch) && fail "an unknown storage layout launched"
assert_contains "$output" "this VM uses a storage layout this version does not know"
mv "$test_root/vm.json" "$state/shell/vm.json"

# --- immersive mode gets one virtio-gpu head per Mac display ------------------------
output=$(launch)
assert_contains "$output" "virtio-gpu-gl-pci,id=omarchy-gpu,max_outputs=1,xres=3024,yres=1964,romfile="
assert_not_contains "$output" "video=on"
# A window keeps the first mode of old; a bad answer or none does too.
output=$(OMARCHY_QEMU_GPU_IMMERSIVE=0 launch)
assert_contains "$output" "max_outputs=1,xres=1920,yres=1080,"
for pixels in '' '3024x1964;reboot' '99999x1964' '30x20'; do
  output=$(FAKE_DISPLAY_PIXELS=$pixels launch)
  assert_contains "$output" "xres=1920,yres=1080,"
done
assert_contains "$(FAKE_DISPLAY_PIXELS=99999x1964 launch)" "ignoring unexpected display size"
output=$(launch)
assert_not_contains "$output" "tryomarchy.display_layout"
output=$(OMARCHY_QEMU_GPU_DISPLAYS=1 FAKE_DISPLAY_LAYOUT=Virtual-1:0x458,Virtual-2:1512x0 launch)
assert_contains "$output" "virtio-gpu-gl-pci,id=omarchy-gpu,max_outputs=2,"
assert_contains "$output" "tryomarchy.display_layout=Virtual-1:0x458,Virtual-2:1512x0 tryomarchy.display_panel=Virtual-1"
# The panel is whichever output the helper names, as long as the layout has it.
output=$(OMARCHY_QEMU_GPU_DISPLAYS=1 FAKE_DISPLAY_LAYOUT=Virtual-1:0x0,Virtual-2:248x1440 FAKE_DISPLAY_PANEL=Virtual-2 launch)
assert_contains "$output" "tryomarchy.display_panel=Virtual-2"
for panel in Virtual-3 HDMI-A-1 'Virtual-2 tryomarchy.ssh_from=any'; do
  output=$(OMARCHY_QEMU_GPU_DISPLAYS=1 FAKE_DISPLAY_LAYOUT=Virtual-1:0x0,Virtual-2:248x1440 FAKE_DISPLAY_PANEL=$panel launch)
  assert_contains "$output" "ignoring unexpected display panel"
  assert_not_contains "$output" "display_panel"
done
output=$(OMARCHY_QEMU_GPU_DISPLAYS=1 FAKE_DISPLAY_LAYOUT=Virtual-1:0x0,Virtual-2:248x1440 FAKE_DISPLAY_PANEL= launch)
assert_contains "$output" "tryomarchy.display_layout="
assert_not_contains "$output" "display_panel"
# A window, or the launcher's All Displays setting off or unset, keeps one head.
output=$(OMARCHY_QEMU_GPU_DISPLAYS=1 FAKE_DISPLAY_LAYOUT=Virtual-1:0x458,Virtual-2:1512x0 OMARCHY_QEMU_GPU_IMMERSIVE=0 launch)
assert_contains "$output" "max_outputs=1,"
assert_not_contains "$output" "tryomarchy.display_layout"
assert_not_contains "$output" "tryomarchy.display_panel"
output=$(FAKE_DISPLAY_LAYOUT=Virtual-1:0x458,Virtual-2:1512x0 OMARCHY_QEMU_GPU_DISPLAYS=0 launch)
assert_contains "$output" "max_outputs=1,"
assert_not_contains "$output" "tryomarchy.display_layout"
assert_not_contains "$output" "tryomarchy.display_panel"
output=$(OMARCHY_QEMU_GPU_DISPLAYS=all launch) && fail "an invalid displays setting launched"
assert_contains "$output" "OMARCHY_QEMU_GPU_DISPLAYS must be 0 or 1"
output=$(FAKE_DISPLAY_LAYOUT=Virtual-1:0x458,Virtual-2:1512x0 launch)
assert_contains "$output" "max_outputs=1,"
assert_not_contains "$output" "tryomarchy.display_layout"
# Anything but Virtual-1..4 placements, or more than four, is left out.
for layout in 'Virtual-1:0x0,HDMI-A-1:1512x0' 'Virtual-1:0x0,Virtual-2:1512x0 tryomarchy.ssh_from=any' \
  'Virtual-1:0x0,Virtual-2:1x0,Virtual-3:2x0,Virtual-4:3x0,Virtual-5:4x0'; do
  output=$(OMARCHY_QEMU_GPU_DISPLAYS=1 FAKE_DISPLAY_LAYOUT=$layout launch)
  assert_contains "$output" "ignoring unexpected display layout"
  assert_contains "$output" "max_outputs=1,"
  assert_not_contains "$(grep "host settings:" <<<"$output")" "display_layout"
done
output=$(OMARCHY_QEMU_GPU_DISPLAYS=1 FAKE_DISPLAY_LAYOUT= launch)
assert_contains "$output" "max_outputs=1,"
assert_not_contains "$output" "ignoring unexpected display layout"

# --- the VM persists; the package offer can be turned off --------------------------
printf 'guest data' | dd of="$state/shell/disk.img" conv=notrunc 2>/dev/null
launch_env=(OMARCHY_SHELL_INSTALL_PACKAGE=)
output=$(launch)
[[ $(head -c 10 "$state/shell/disk.img") == 'guest data' ]] || fail "the persistent disk was replaced"
assert_not_contains "$output" "tryomarchy.package"
assert_not_contains "$output" "tryomarchy.ssh_access"
assert_not_contains "$output" "Launch phase: preparing"
assert_contains "$output" "-object iothread,id=omarchy-blk-io,poll-max-ns=32768"
assert_contains "$output" "virtio-blk-pci,drive=omarchy-root,serial=omarchy-root,bootindex=0,iothread=omarchy-blk-io,num-queues=4"
launch_env=(OMARCHY_QEMU_GPU_CPUS=6)
output=$(launch)
assert_contains "$output" "virtio-blk-pci,drive=omarchy-root,serial=omarchy-root,bootindex=0,iothread=omarchy-blk-io,num-queues=4"
launch_env=()

# --- a VM from an earlier direct-boot version is attached read-only ----------------
assert_not_contains "$output" "omarchy-previous"
mkdir -p "$state/disks/current"
printf 'old vm' >"$state/disks/current/rootfs.ext4"
launch_env=()
output=$(launch)
assert_contains "$output" "id=omarchy-previous,file=$state/disks/current/rootfs.ext4,format=raw,media=disk,readonly=on"
assert_contains "$output" "virtio-blk-pci,drive=omarchy-previous,serial=omarchy-previous"
[[ $(<"$state/disks/current/rootfs.ext4") == 'old vm' ]] || fail "the previous VM's disk changed"
assert_not_contains "$(launch --ephemeral)" "omarchy-previous"
rm -rf "$state/disks"

# --- a real launch grows the disk, keeps the lock and cleans up --------------------
# One run directory belongs to a launcher that is gone, the other to this shell.
dead=$(mktemp -d '/private/tmp/omarchy-qemu-gpu.XXXXXX')
alive=$(mktemp -d '/private/tmp/omarchy-qemu-gpu.XXXXXX')
stale_runs=("$dead" "$alive")
printf 'run-qemu-gpu:v2:999999\n' >"$dead/.run-qemu-gpu.owner"
printf 'run-qemu-gpu:v2:%s\n' "$$" >"$alive/.run-qemu-gpu.owner"
launch_env=(OMARCHY_QEMU_GPU_DRY_RUN=0 OMARCHY_QEMU_GPU_DISK_GIB=1)
output=$(launch) && fail "the fake QEMU launch succeeded"
assert_contains "$output" "run-qemu-gpu: QEMU exited before it was ready"
[[ $(/usr/bin/stat -f %z "$state/shell/disk.img") == 1073741824 ]] || fail "the disk was not grown to 1 GiB"
[[ ! -e $dead ]] || fail "a stale run directory was kept"
[[ -d $alive ]] || fail "a live run directory was removed"
work=$(sed -n 's/.*unix:\/tmp\/\(omarchy-qemu-gpu\.[A-Za-z0-9]*\)\/qmp.sock.*/\1/p' "$test_root/qemu-invocations" | head -1)
[[ -n $work && ! -e /private/tmp/$work ]] || fail "the run directory was not removed"
[[ $(<"$test_root/qemu-executables") == "$resources/runtime/bin/Try Omarchy -> " ]] ||
  fail "Try Omarchy did not start its QEMU directly"
# A smaller size never shrinks the disk. Another product starts QEMU from an
# app bundle with its name, which the Dock shows.
: >"$test_root/qemu-executables"
launch_env=(OMARCHY_QEMU_GPU_DRY_RUN=0 OMARCHY_QEMU_GPU_DISK_GIB=1 OMARCHY_PRODUCT_NAME='Omarchy Installer')
launch >/dev/null && fail "the fake QEMU launch succeeded"
[[ $(/usr/bin/stat -f %z "$state/shell/disk.img") == 1073741824 ]] || fail "the disk changed size"
product_start=$(head -1 "$test_root/qemu-executables")
[[ $product_start =~ ^/private/tmp/omarchy-qemu-gpu\.[A-Za-z0-9]{6}/product/Omarchy\ Installer\.app/Contents/MacOS/Omarchy\ Installer\ -\>\ (.*)$ &&
  ${BASH_REMATCH[1]} == "$resources/runtime/bin/Try Omarchy" ]] || fail "QEMU did not start under the product's name: $product_start"
[[ $(tail -n +2 "$test_root/qemu-executables") == $'CFBundleExecutable=Omarchy Installer\nCFBundleName=Omarchy Installer\nCFBundleDisplayName=Omarchy Installer\nCFBundlePackageType=APPL' ]] ||
  fail "the product's app bundle does not name the product"
assert_contains "$(<"$test_root/qemu-invocations")" "-name guest=Omarchy Installer "
# QEMU sees the layout the helper reports, never one inherited from the environment.
: >"$test_root/qemu-invocations"
launch_env=(OMARCHY_QEMU_GPU_DRY_RUN=0 OMARCHY_QEMU_GPU_DISK_GIB=1 TRYOMARCHY_DISPLAY_LAYOUT=Virtual-1:0x0,Virtual-2:9x9)
OMARCHY_QEMU_GPU_DISPLAYS=1 FAKE_DISPLAY_LAYOUT=Virtual-1:0x458,Virtual-2:1512x0 launch >/dev/null && fail "the fake QEMU launch succeeded"
assert_contains "$(<"$test_root/qemu-invocations")" "TRYOMARCHY_DISPLAY_LAYOUT=Virtual-1:0x458,Virtual-2:1512x0"
: >"$test_root/qemu-invocations"
launch_env=(OMARCHY_QEMU_GPU_DRY_RUN=0 OMARCHY_QEMU_GPU_DISK_GIB=1 OMARCHY_QEMU_GPU_IMMERSIVE=0 TRYOMARCHY_DISPLAY_LAYOUT=Virtual-1:0x0,Virtual-2:9x9)
launch >/dev/null && fail "the fake QEMU launch succeeded"
assert_contains "$(<"$test_root/qemu-invocations")" "TRYOMARCHY_DISPLAY_LAYOUT=unset"
: >"$test_root/qemu-invocations"

# The lock refuses a second launch of the same VM.
exec 8>>"$state/shell/lock"
/usr/bin/lockf -s -t 0 8 || fail "could not take the test lock"
launch_env=()
output=$(launch) && fail "a locked VM launched"
assert_contains "$output" "run-qemu-gpu: this VM is already open"
exec 8>&-

# --- disposable VMs -------------------------------------------------------------------
# A disposable VM clones the storage folder's factory and leaves the VM alone.
output=$(launch --ephemeral)
assert_not_contains "$output" "Launch phase: preparing"
assert_not_contains "$output" "-add-fd"
assert_contains "$output" "file=/private/tmp/omarchy-qemu-gpu."
[[ $(head -c 10 "$state/shell/disk.img") == 'guest data' ]] || fail "an ephemeral launch touched the persistent disk"
# A session-only storage folder clones from OMARCHY_QEMU_GPU_FACTORY_CACHE.
launch_env=(OMARCHY_QEMU_GPU_STATE_ROOT="$test_root/session" OMARCHY_QEMU_GPU_FACTORY_CACHE="$state/shell-factory")
output=$(launch)
assert_not_contains "$output" "Launch phase: preparing"
[[ -f $test_root/session/shell/disk.img ]] || fail "the session VM was not created"

# --- resets ------------------------------------------------------------------------------
launch_env=()
output=$(launch --reset-storage-only)
assert_contains "$output" "[qemu-gpu] Reset phase: checking"
assert_contains "$output" "[qemu-gpu] Reset phase: deleting"
assert_contains "$output" "[qemu-gpu] Reset phase: finishing"
assert_contains "$output" "Reset complete"
assert_not_contains "$output" "Launch phase"
[[ ! -e $state/shell/disk.img && ! -e $state/shell/efi-vars.fd ]] || fail "reset kept the VM"
[[ -f $state/shell-factory/$sha.img ]] || fail "reset removed the factory cache"
qemu_ran && fail "a reset started QEMU"
output=$(launch --reset-storage)
[[ -f $state/shell/disk.img ]] || fail "reset-and-launch did not create a new VM"

# --- USB passthrough ------------------------------------------------------------------
# The app's exact-port form (USBPassthrough.swift).
launch_env=(OMARCHY_QEMU_GPU_USB_HOST=vendorid=0x05ac,productid=0x12a8,hostbus=1,hostport=2.1)
output=$(launch)
assert_contains "$output" "-device qemu-xhci,id=omarchy-usb,streams=off"
assert_contains "$output" "-device usb-host,bus=omarchy-usb.0,id=omarchy-usb-host,vendorid=0x05ac,productid=0x12a8,hostbus=1,hostport=2.1"
write_qemu ''
output=$(launch) && fail "a QEMU without exact USB bus matching was accepted"
assert_contains "$output" "exact USB bus matching"
write_qemu 'exact bus 0 matching' 'host-keys must be keycodes' 'media-keys=on|off' 'optional +ctrl, +opt, +shift or +cmd'

# --- the Mac's dedicated keys ---------------------------------------------------------
launch_env=(OMARCHY_QEMU_GPU_HOST_KEYS=144,145)
output=$(launch)
assert_contains "$output" "swap-opt-cmd=off,host-keys=144:145 "
# Empty sends every dedicated key to Omarchy: no option at all, so a QEMU
# without the host-keys patch still launches.
write_qemu 'exact bus 0 matching'
launch_env=(OMARCHY_QEMU_GPU_HOST_KEYS=)
output=$(launch)
assert_contains "$output" "swap-opt-cmd=off "
assert_not_contains "$output" "host-keys="
launch_env=()
output=$(launch) && fail "a QEMU without the host-keys option was accepted"
assert_contains "$output" "cannot leave the Mac's dedicated keys with macOS"
write_qemu 'exact bus 0 matching' 'host-keys must be keycodes' 'media-keys=on|off' 'optional +ctrl, +opt, +shift or +cmd'
for host_keys in 256 abc 1,,2 ,144 144, 1:2 -1 1234 123+ 123+fn +ctrl 123ctrl 256+ctrl 123+ctrl+ 123+ctrl:124+ctrl; do
  launch_env=(OMARCHY_QEMU_GPU_HOST_KEYS="$host_keys" OMARCHY_QEMU_GPU_STATE_ROOT="$test_root/untouched")
  output=$(launch) && fail "host keys $host_keys were accepted"
  assert_contains "$output" "OMARCHY_QEMU_GPU_HOST_KEYS must be comma-separated keycodes from 0 to 255"
  [[ ! -e $test_root/untouched ]] || fail "host keys $host_keys touched storage"
done
# Shortcuts carry their modifiers and need a QEMU that reads them; a QEMU
# without them still takes bare keycodes.
launch_env=(OMARCHY_QEMU_GPU_HOST_KEYS=160,123+ctrl,124+ctrl,18+opt+shift+cmd)
output=$(launch)
assert_contains "$output" "swap-opt-cmd=off,host-keys=160:123+ctrl:124+ctrl:18+opt+shift+cmd "
write_qemu 'exact bus 0 matching' 'host-keys must be keycodes' 'media-keys=on|off'
output=$(launch) && fail "a QEMU without host shortcuts was accepted"
assert_contains "$output" "cannot leave shortcuts with macOS"
launch_env=(OMARCHY_QEMU_GPU_HOST_KEYS=144,145)
output=$(launch)
assert_contains "$output" "swap-opt-cmd=off,host-keys=144:145 "
write_qemu 'exact bus 0 matching' 'host-keys must be keycodes' 'media-keys=on|off' 'optional +ctrl, +opt, +shift or +cmd'
host_keys=144
for _ in $(seq 64); do host_keys+=,1+ctrl; done
launch_env=(OMARCHY_QEMU_GPU_HOST_KEYS="$host_keys")
output=$(launch)
assert_contains "$output" "host-keys=144:1+ctrl:"
launch_env=(OMARCHY_QEMU_GPU_HOST_KEYS="$host_keys,1+ctrl" OMARCHY_QEMU_GPU_STATE_ROOT="$test_root/untouched")
output=$(launch) && fail "65 host shortcuts were accepted"
assert_contains "$output" "at most 64 shortcuts"
[[ ! -e $test_root/untouched ]] || fail "too many host shortcuts touched storage"
# Media transport keys go to Omarchy only when enabled.
launch_env=(OMARCHY_QEMU_GPU_MEDIA_KEYS=1)
output=$(launch)
assert_contains "$output" "swap-opt-cmd=off,host-keys=131:144:145:160:176:177:178,media-keys=on "
write_qemu 'exact bus 0 matching' 'host-keys must be keycodes'
output=$(launch) && fail "a QEMU without the media-keys option was accepted"
assert_contains "$output" "cannot send the Mac's media keys to Omarchy"
write_qemu 'exact bus 0 matching' 'host-keys must be keycodes' 'media-keys=on|off' 'optional +ctrl, +opt, +shift or +cmd'
launch_env=(OMARCHY_QEMU_GPU_MEDIA_KEYS=2 OMARCHY_QEMU_GPU_STATE_ROOT="$test_root/untouched")
output=$(launch) && fail "media keys 2 were accepted"
assert_contains "$output" "OMARCHY_QEMU_GPU_MEDIA_KEYS must be 0 or 1"
[[ ! -e $test_root/untouched ]] || fail "invalid media keys touched storage"
# The release shortcut needs a QEMU that reads it. Unset keeps QEMU's own
# Control-Option-G.
launch_env=()
output=$(launch)
assert_contains "$output" "swap-opt-cmd=off,host-keys=131:144:145:160:176:177:178 "
assert_not_contains "$output" "release-key="
write_qemu 'exact bus 0 matching' 'host-keys must be keycodes' 'media-keys=on|off' 'optional +ctrl, +opt, +shift or +cmd' 'release-key must be one keycode'
launch_env=(OMARCHY_QEMU_GPU_RELEASE_KEY=5+ctrl+opt)
output=$(launch)
assert_contains "$output" "swap-opt-cmd=off,host-keys=131:144:145:160:176:177:178,release-key=5+ctrl+opt "
launch_env=(OMARCHY_QEMU_GPU_RELEASE_KEY=48+opt+shift+cmd OMARCHY_QEMU_GPU_HOST_KEYS=)
output=$(launch)
assert_contains "$output" "swap-opt-cmd=off,release-key=48+opt+shift+cmd "
for release_key in 5 5+ 256+ctrl 1234+ctrl 5+ctrl,6+ctrl 5+ctrl:6+ctrl +ctrl 5+fn 5ctrl abc; do
  launch_env=(OMARCHY_QEMU_GPU_RELEASE_KEY="$release_key" OMARCHY_QEMU_GPU_STATE_ROOT="$test_root/untouched")
  output=$(launch) && fail "release key $release_key was accepted"
  assert_contains "$output" "OMARCHY_QEMU_GPU_RELEASE_KEY must be one keycode from 0 to 255"
  [[ ! -e $test_root/untouched ]] || fail "release key $release_key touched storage"
done
write_qemu 'exact bus 0 matching' 'host-keys must be keycodes' 'media-keys=on|off' 'optional +ctrl, +opt, +shift or +cmd'
launch_env=(OMARCHY_QEMU_GPU_RELEASE_KEY=5+ctrl+opt)
output=$(launch) && fail "a QEMU without the release key was accepted"
assert_contains "$output" "cannot release the keyboard from a shortcut"
launch_env=(OMARCHY_QEMU_GPU_RELEASE_KEY=)
output=$(launch)
assert_not_contains "$output" "release-key="

mkdir -p "$resources/runtime/lib"
printf '/System/Library/Frameworks/VideoToolbox.framework/Versions/A/VideoToolbox\n' \
  >"$resources/runtime/lib/libvirglrenderer.1.dylib"
write_qemu 'exact bus 0 matching' 'host-keys must be keycodes' 'media-keys=on|off' 'optional +ctrl, +opt, +shift or +cmd' 'virgl video acceleration'
launch_env=(OMARCHY_QEMU_GPU_VIDEO=1)
output=$(launch)
assert_contains "$output" "virtio-gpu-gl-pci,id=omarchy-gpu,max_outputs=1,xres=3024,yres=1964,video=on,romfile="
launch_env=(OMARCHY_QEMU_GPU_VIDEO=0)
output=$(launch)
assert_contains "$output" "virtio-gpu-gl-pci,id=omarchy-gpu,max_outputs=1,xres=3024,yres=1964,romfile="
assert_not_contains "$output" "video=on"
printf 'no video backend\n' >"$resources/runtime/lib/libvirglrenderer.1.dylib"
launch_env=(OMARCHY_QEMU_GPU_VIDEO=1)
output=$(launch) && fail "a libvirglrenderer without VideoToolbox was accepted"
assert_contains "$output" "lacks hardware video acceleration"
rm -f "$resources/runtime/lib/libvirglrenderer.1.dylib"
launch_env=(OMARCHY_QEMU_GPU_VIDEO=1)
output=$(launch) && fail "a runtime missing libvirglrenderer was accepted"
assert_contains "$output" "lacks hardware video acceleration"
printf '/System/Library/Frameworks/VideoToolbox.framework/Versions/A/VideoToolbox\n' \
  >"$resources/runtime/lib/libvirglrenderer.1.dylib"
write_qemu 'exact bus 0 matching' 'host-keys must be keycodes' 'media-keys=on|off' 'optional +ctrl, +opt, +shift or +cmd'
launch_env=(OMARCHY_QEMU_GPU_VIDEO=1)
output=$(launch) && fail "a QEMU without hardware video acceleration was accepted"
assert_contains "$output" "lacks hardware video acceleration"
launch_env=(OMARCHY_QEMU_GPU_VIDEO=0)
output=$(launch)
assert_not_contains "$output" "video=on"
rm -f "$resources/runtime/lib/libvirglrenderer.1.dylib"
for video in 2 yes; do
  launch_env=(OMARCHY_QEMU_GPU_VIDEO="$video" OMARCHY_QEMU_GPU_STATE_ROOT="$test_root/untouched")
  output=$(launch) && fail "video acceleration $video was accepted"
  assert_contains "$output" "OMARCHY_QEMU_GPU_VIDEO must be 0 or 1"
  [[ ! -e $test_root/untouched ]] || fail "video acceleration $video touched storage"
done

# --- Vulkan / Venus GPU acceleration --------------------------------------------------
mkdir -p "$resources/runtime/lib" "$resources/runtime/share/vulkan/icd.d"
printf 'loader\n' >"$resources/runtime/lib/libvulkan.1.dylib"
printf 'kosmickrisp\n' >"$resources/runtime/lib/libvulkan_kosmickrisp.dylib"
printf '{"file_format_version":"1.0.0","ICD":{"library_path":"../../../lib/libvulkan_kosmickrisp.dylib","api_version":"1.4.363"}}\n' \
  >"$resources/runtime/share/vulkan/icd.d/kosmickrisp_mesa_icd.json"
printf '/System/Library/Frameworks/VideoToolbox.framework/Versions/A/VideoToolbox\nkosmickrisp_mesa_icd.json\n' \
  >"$resources/runtime/lib/libvirglrenderer.1.dylib"
write_qemu 'exact bus 0 matching' 'host-keys must be keycodes' 'media-keys=on|off' 'optional +ctrl, +opt, +shift or +cmd' \
  'virgl video acceleration' 'is not whole host pages' 'highmem-mmio-size cannot be smaller than 1 GiB'

# Default off leaves Venus out and strips inherited Vulkan env vars.
launch_env=(VK_DRIVER_FILES=/opt/homebrew/share/vulkan/icd.d/evil.json VK_ICD_FILENAMES=/tmp/evil.json)
output=$(launch)
assert_not_contains "$output" "venus=true"
assert_contains "$output" "Vulkan ICD: none"

# On macOS 15, Vulkan acceleration is refused before touching storage.
cat >"$shims/sw_vers" <<'SH'
#!/bin/bash
echo 15.5
SH
chmod 755 "$shims/sw_vers"
launch_env=(OMARCHY_QEMU_GPU_VULKAN=1 OMARCHY_QEMU_GPU_STATE_ROOT="$test_root/untouched")
output=$(launch) && fail "Vulkan acceleration launched on macOS 15"
assert_contains "$output" "Vulkan GPU acceleration requires macOS 26 or newer"
[[ ! -e $test_root/untouched ]] || fail "macOS 15 Vulkan refusal touched storage"

# On macOS 26+ with 40-bit IPA (M3/M4/M5), enables Venus + blob + hostmem and sets bundled ICD.
cat >"$shims/sw_vers" <<'SH'
#!/bin/bash
echo 26.2
SH
chmod 755 "$shims/sw_vers"
launch_env=(OMARCHY_QEMU_GPU_VULKAN=1 FAKE_MAX_IPA_BITS=40)
output=$(launch)
assert_contains "$output" "virtio-gpu-gl-pci,id=omarchy-gpu,max_outputs=1,xres=3024,yres=1964,venus=true,blob=true,hostmem=4096M,romfile="
assert_not_contains "$output" "highmem-mmio-size="
assert_contains "$output" "Vulkan ICD: $resources/runtime/share/vulkan/icd.d/kosmickrisp_mesa_icd.json"

# 8 GiB VM scales hostmem to 8192M; coexists cleanly with VideoToolbox.
launch_env=(OMARCHY_QEMU_GPU_VULKAN=1 OMARCHY_QEMU_GPU_VIDEO=1 OMARCHY_QEMU_GPU_MEMORY_MIB=8192 FAKE_MAX_IPA_BITS=40)
output=$(launch)
assert_contains "$output" "virtio-gpu-gl-pci,id=omarchy-gpu,max_outputs=1,xres=3024,yres=1964,video=on,venus=true,blob=true,hostmem=8192M,romfile="

# On 36-bit IPA Macs (M1/M2), shrinks the highmem PCIe MMIO window so hostmem fits.
launch_env=(OMARCHY_QEMU_GPU_VULKAN=1 OMARCHY_QEMU_GPU_MEMORY_MIB=8192 FAKE_MAX_IPA_BITS=36)
output=$(launch)
assert_contains "$output" "-machine virt,gic-version=3,highmem-mmio-size=16G "
assert_contains "$output" "venus=true,blob=true,hostmem=8192M,romfile="

# A failed or malformed IPA probe falls back conservatively to 36 bits.
launch_env=(OMARCHY_QEMU_GPU_VULKAN=1 OMARCHY_QEMU_GPU_MEMORY_MIB=8192 FAKE_MAX_IPA_BITS=invalid)
output=$(launch)
assert_contains "$output" "-machine virt,gic-version=3,highmem-mmio-size=16G "
assert_contains "$output" "venus=true,blob=true,hostmem=8192M,romfile="

# Missing KosmicKrisp driver or VirGL/QEMU Venus hooks are refused.
rm -f "$resources/runtime/lib/libvulkan_kosmickrisp.dylib"
launch_env=(OMARCHY_QEMU_GPU_VULKAN=1)
output=$(launch) && fail "Vulkan launched without KosmicKrisp"
assert_contains "$output" "does not include KosmicKrisp Vulkan acceleration"
printf 'kosmickrisp\n' >"$resources/runtime/lib/libvulkan_kosmickrisp.dylib"

printf 'no vulkan hook\n' >"$resources/runtime/lib/libvirglrenderer.1.dylib"
output=$(launch) && fail "Vulkan launched without VirGL loader hook"
assert_contains "$output" "bundled VirGL renderer lacks Vulkan acceleration"
printf 'kosmickrisp_mesa_icd.json\n' >"$resources/runtime/lib/libvirglrenderer.1.dylib"

write_qemu 'exact bus 0 matching' 'host-keys must be keycodes' 'media-keys=on|off' 'optional +ctrl, +opt, +shift or +cmd'
output=$(launch) && fail "Vulkan launched without QEMU Venus patches"
assert_contains "$output" "bundled QEMU lacks Venus Vulkan acceleration patches"

for vulkan in 2 yes; do
  launch_env=(OMARCHY_QEMU_GPU_VULKAN="$vulkan" OMARCHY_QEMU_GPU_STATE_ROOT="$test_root/untouched")
  output=$(launch) && fail "Vulkan acceleration $vulkan was accepted"
  assert_contains "$output" "OMARCHY_QEMU_GPU_VULKAN must be 0 or 1"
  [[ ! -e $test_root/untouched ]] || fail "Vulkan acceleration $vulkan touched storage"
done
rm -rf "$shims/sw_vers" "$resources/runtime/lib" "$resources/runtime/share"

launch_env=(OMARCHY_QEMU_GPU_FIDO_DEVICE=0x2a)
output=$(launch)
duplicate_ports=$(grep -oE 'bus=omarchy-serial[.]0,nr=[0-9]+' <<<"$output" | sort | uniq -d)
[[ -z $duplicate_ports ]] || fail "duplicate serial port assignment: $duplicate_ports"
assert_contains "$output" "nr=11,chardev=omarchy-fido-bridge,name=dev.tryomarchy.fido.v2"
assert_contains "$output" "socket,id=omarchy-fido-bridge,path="
assert_not_contains "$output" "usb-host"
launch_env=(OMARCHY_QEMU_GPU_FIDO_DEVICE=0x2a OMARCHY_QEMU_GPU_USB_HOST=vendorid=0x1050)
output=$(launch) && fail "FIDO and whole-device capture were enabled together"
assert_contains "$output" "choose FIDO forwarding"
for selection in 0x0 42 '0x2a --anything' 0x10000000000000000; do
  launch_env=("OMARCHY_QEMU_GPU_FIDO_DEVICE=$selection")
  output=$(launch) && fail "invalid FIDO selection was accepted"
  assert_contains "$output" "must be one ID"
done

# --- shared folder --------------------------------------------------------------------
mkdir -p "$test_root/My Work" "$test_root/Work, 2026"
launch_env=(OMARCHY_QEMU_GPU_SHARED_FOLDER="$test_root/My Work" OMARCHY_QEMU_GPU_CPUS=4)
output=$(launch)
assert_contains "$output" "virtio-fs-pci,tag=mac,path=$test_root/My Work,guest-owner-uid=1000,guest-owner-gid=1000,num-request-queues=4,romfile="
assert_contains "$output" "path=$test_root/My Work,security_model=none,multidevs=remap,guest_owner_uid=1000,guest_owner_gid=1000"
assert_contains "$output" "mount_tag=mac"
assert_contains "$output" "omarchy.shared_folder_name=TXkgV29yaw"
launch_env=(OMARCHY_QEMU_GPU_SHARED_FOLDER="$test_root/Work, 2026")
output=$(launch) && fail "sharing a path with a comma was accepted"
assert_contains "$output" "unsupported character"
for refused in "$HOME" "$HOME/Library" /Applications; do
  launch_env=(OMARCHY_QEMU_GPU_SHARED_FOLDER="$refused")
  output=$(launch) && fail "sharing $refused was accepted"
  [[ $output == *"run-qemu-gpu: refusing to share"* || $output == *"run-qemu-gpu: shared folder must be owned"* ]] ||
    fail "sharing $refused failed for another reason: $output"
done

# --- bridged networking ------------------------------------------------------------------
# A dry run never starts the network helper (this bundle has none) and the
# persistent VM gets its saved address.
launch_env=(OMARCHY_NETWORK_MODE=bridged OMARCHY_NETWORK_INTERFACE=en0 OMARCHY_NETWORK_BRIDGED_SSH=1
  OMARCHY_QEMU_GPU_PORT_FORWARDS=tcp:2222:22)
output=$(launch)
assert_contains "$output" "addr.path=/private/tmp/bridge-dry-run/network.sock"
assert_contains "$output" "tryomarchy.ssh_access=1 tryomarchy.ssh_from=any"
assert_not_contains "$output" "hostfwd="
mac=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["mac"])' "$state/network-identities/current.json")
assert_contains "$output" "mac=$mac,"
output=$(launch)
assert_contains "$output" "mac=$mac,"

# --- invalid inputs are refused before storage is touched ----------------------------------
untouched="$test_root/untouched"
for setting in OMARCHY_QEMU_GPU_CPUS=2 OMARCHY_QEMU_GPU_MEMORY_MIB=1024 OMARCHY_QEMU_GPU_MEMORY_MIB=lots \
  OMARCHY_QEMU_GPU_DISK_GIB=0 OMARCHY_QEMU_GPU_DISK_GIB=9000 OMARCHY_QEMU_GPU_LOCALE=xx_XX.UTF-8 \
  'OMARCHY_QEMU_GPU_USB_HOST=vendorid=0x05ac,romfile=/etc/hosts' 'OMARCHY_QEMU_GPU_USB_HOST=vendorid=0x05ac -s' \
  OMARCHY_QEMU_GPU_HVF_TRACE_LOG=relative.log OMARCHY_QEMU_GPU_IMMERSIVE=2 OMARCHY_QEMU_GPU_DRY_RUN=2 \
  OMARCHY_QEMU_GPU_NESTED_VIRT=yes \
  OMARCHY_QEMU_GPU_SHARED_FOLDER=/etc,x OMARCHY_SHELL_INSTALL_PACKAGE=/etc/hosts OMARCHY_NETWORK_MODE=vmnet \
  OMARCHY_QEMU_GPU_PORT_FORWARDS=tcp:22:22:22; do
  launch_env=("$setting" OMARCHY_QEMU_GPU_STATE_ROOT="$untouched")
  output=$(launch) && fail "$setting was accepted"
  [[ $output == *run-qemu-gpu:* || $output == *'Network mode'* || $output == *forward* ]] ||
    fail "$setting failed without a launcher error: $output"
  [[ ! -e $untouched ]] || fail "$setting touched storage"
done

# --- a release app's downloaded factory ---------------------------------------------------
# A release app carries no image. An existing VM still launches; a new one
# needs the app's verified download (FactoryImageDownload.swift).
downloaded="$test_root/downloaded.img.zst"
mv "$resources/guest/omarchy-aarch64-edge.img.zst" "$downloaded"
rm -f "$state/shell-factory/$sha.img"
launch_env=()
output=$(launch)
assert_not_contains "$output" "Launch phase: preparing"
fresh="$test_root/fresh"
launch_env=(OMARCHY_QEMU_GPU_STATE_ROOT="$fresh")
output=$(launch) && fail "a new VM was created without the factory image"
assert_contains "$output" "run-qemu-gpu: the Omarchy image has not been downloaded"
launch_env=(OMARCHY_QEMU_GPU_STATE_ROOT="$fresh" OMARCHY_QEMU_GPU_FACTORY_IMAGE=relative.img.zst)
output=$(launch) && fail "a relative factory image was accepted"
assert_contains "$output" "OMARCHY_QEMU_GPU_FACTORY_IMAGE must be an absolute path"
# A failed decompression (a full disk) leaves no partial disk behind.
launch_env=(OMARCHY_QEMU_GPU_STATE_ROOT="$fresh" OMARCHY_QEMU_GPU_FACTORY_IMAGE="$downloaded" FAKE_ZSTD_FAIL=1)
output=$(launch) && fail "a failed decompression was accepted"
assert_contains "$output" "run-qemu-gpu: could not decompress the factory disk"
[[ ! -e $fresh/shell-factory/$sha.img.partial && ! -e $fresh/shell/disk.img ]] ||
  fail "a failed decompression left files behind"
launch_env=(OMARCHY_QEMU_GPU_STATE_ROOT="$fresh" OMARCHY_QEMU_GPU_FACTORY_IMAGE="$downloaded" FAKE_ZSTD_HALFWAY=1)
output=$(launch)
assert_contains "$output" "Launch phase: preparing"
assert_contains "$output" "[qemu-gpu] Launch progress: 50"
assert_not_contains "$output" "Launch progress: 100"
[[ -f $fresh/shell/disk.img && -f $fresh/shell-factory/$sha.img ]] || fail "the downloaded factory did not create a VM"
printf 'damaged' >"$test_root/damaged.img.zst"
launch_env=(OMARCHY_QEMU_GPU_STATE_ROOT="$test_root/damaged" OMARCHY_QEMU_GPU_FACTORY_IMAGE="$test_root/damaged.img.zst")
output=$(launch) && fail "a damaged factory image was accepted"
assert_contains "$output" "run-qemu-gpu: the Omarchy factory image is damaged"
# The bundled image wins over a download.
launch_env=(OMARCHY_QEMU_GPU_STATE_ROOT="$test_root/bundled" OMARCHY_QEMU_GPU_FACTORY_IMAGE="$test_root/damaged.img.zst")
mv "$downloaded" "$resources/guest/omarchy-aarch64-edge.img.zst"
output=$(launch)
[[ -f $test_root/bundled/shell/disk.img ]] || fail "the bundled factory did not win over a download"

# --- storage location checks -------------------------------------------------------------
launch_env=(OMARCHY_QEMU_GPU_TEST_FS_TYPE=exfat)
output=$(launch) && fail "a non-APFS storage folder was accepted"
assert_contains "$output" "requires an APFS volume"
for broad in /tmp /Users relative/path; do
  launch_env=(OMARCHY_QEMU_GPU_STATE_ROOT="$broad")
  output=$(launch) && fail "storage folder $broad was accepted"
  assert_contains "$output" "run-qemu-gpu:"
done
rm -f "$state/shell-factory/$sha.img"
launch_env=(OMARCHY_QEMU_GPU_TEST_FREE_BYTES=1024 OMARCHY_QEMU_GPU_STATE_ROOT="$test_root/full")
output=$(launch) && fail "a launch without free space was accepted"
assert_contains "$output" "not enough free space"
[[ ! -e $test_root/full/shell/disk.img ]] || fail "a VM was created without free space"

# --- the app's error mapping and the Cocoa keyboard env -------------------------------------
grep -q '^export TRYOMARCHY_KEYBOARD=\$keyboard$' "$resources/scripts/run-qemu-gpu.sh" ||
  fail "the Cocoa display must get the same keyboard geometry as the guest"
grep -q '^  echo "run-qemu-gpu: \$\*" >&2$' "$resources/scripts/run-qemu-gpu.sh" ||
  fail "errors must keep the run-qemu-gpu: prefix the app maps"
qemu_ran && fail "QEMU was started outside the real-launch case"

# --- live session monitoring uses kqueue instead of polling ps ------------------------------
real_helper="$macos_dir/.build/debug/omarchy-vm-helper"
[[ -x $real_helper ]] || fail "native helper missing at $real_helper; build with swift build first"

live_root="$test_root/live-session"
live_app="$live_root/Try Omarchy.app"
live_res="$live_app/Contents/Resources"
live_shims="$live_root/bin"
live_state="$live_root/state"
live_pids="$live_root/pids"
mkdir -p "$live_app/Contents/MacOS" "$live_res/guest" "$live_res/guest-packages" "$live_res/firmware" \
  "$live_res/runtime/bin" "$live_res/scripts" "$live_shims" "$live_pids"
cp "$macos_dir/run-qemu-gpu.sh" "$macos_dir/qemu-port-forwarding.sh" "$macos_dir/qemu-networking.sh" \
  "$macos_dir/network-identity.py" "$live_res/scripts/"
chmod 755 "$live_res/scripts/run-qemu-gpu.sh"
cp "$resources/guest/factory.json" "$resources/guest/omarchy-aarch64-edge.img.zst" "$live_res/guest/"
cp "$resources/firmware/edk2-aarch64-code.fd" "$live_res/firmware/"
cp "$resources/guest-packages/try-omarchy-0.2.0-1-aarch64.pkg.tar.zst" "$live_res/guest-packages/"
cp "$resources/runtime/bin/zstd" "$live_res/runtime/bin/"
cp "$shims/codesign" "$shims/sysctl" "$shims/stat" "$shims/cp" "$live_shims/"

ps_count_file="$live_root/ps-calls"
cat >"$live_shims/ps" <<SH
#!/bin/bash
printf 'x\\n' >>"$ps_count_file"
if [[ -f "$live_root/ps-unavailable" ]]; then
  printf '%s\\n' "\$*" >>"$live_root/failed-ps-calls"
  exit 2
fi
if [[ -n \${FAKE_PS_FAIL_ONCE_FILE:-} && -f \$FAKE_PS_FAIL_ONCE_FILE ]]; then
  target_pid=\$(cat "\$FAKE_PS_FAIL_ONCE_FILE" 2>/dev/null || true)
  if [[ -z \$target_pid || \$* == *"-p \$target_pid "* ]]; then
    rm -f "\$FAKE_PS_FAIL_ONCE_FILE"
    exit 2
  fi
fi
exec /bin/ps "\$@"
SH
chmod 755 "$live_shims/ps"

cat >"$live_app/Contents/MacOS/omarchy-vm-helper" <<SH
#!/bin/bash
case \$1 in
  --host-keyboard-geometry) echo ansi ;;
  --host-caps-lock-input) echo '' ;;
  --host-display-cutouts) echo '' ;;
  --host-display-layout) echo Virtual-1:0x0 ;;
  --host-display-panel) echo Virtual-1 ;;
  --host-display-pixels) echo 1920x1080 ;;
  --host-timezone) echo UTC ;;
  --sparsify) exit 0 ;;
  --wait-for-qmp) exit 0 ;;
  --wait-for-session-event)
    if { : >&9; } 2>/dev/null; then
      echo "run-qemu-gpu.test: waiter inherited persistent lock fd 9" >&2
      exit 99
    fi
    printf '%s\\n' "\$\$" >>"$live_pids/waiter.pids"
    [[ -z \${FAKE_WAITER_FAIL:-} ]] || exit 1
    exec "$real_helper" "\$@"
    ;;
  --bridge-*)
    name=\${1#--bridge-}
    printf '%s\\n' "\$\$" >>"$live_pids/\$name.pids"
    if [[ \$name == native-audio && -n \${FAKE_AUDIO_DRAIN_FILE:-} ]]; then
      exec python3 -c '
import os, signal, sys, time
marker, qemu_pid = sys.argv[1], int(sys.argv[2])
while True:
    try:
        os.kill(qemu_pid, 0)
    except OSError:
        break
    time.sleep(0.02)
time.sleep(0.25)
open(marker, "w").write("drained\n")
' "\$FAKE_AUDIO_DRAIN_FILE" "\$2"
    fi
    exec /bin/sleep 30
    ;;
  *) exit 1 ;;
esac
SH
cat >"$live_res/runtime/bin/Try Omarchy" <<SH
#!/bin/bash
# TryOmarchy.icns OMARCHY_SDL_AUDIO_CONTROL_DIRECTORY guest_owner_uid exact bus 0 matching host-keys must be keycodes media-keys=on|off optional +ctrl, +opt, +shift or +cmd
if [[ "\$*" == "-device help" ]]; then
  for device in hda-micro intel-hda virtconsole virtserialport virtio-balloon-pci virtio-9p-pci \\
    virtio-fs-pci virtio-blk-pci virtio-gpu-gl-pci virtio-keyboard-pci virtio-net-pci virtio-rng-pci \\
    virtio-serial-pci virtio-tablet-pci virtio-pinch-pci qemu-xhci usb-kbd usb-host; do
    printf 'name "%s", bus PCI\\n' "\$device"
  done
  exit 0
fi
[[ "\$*" == *"-qmp stdio"* ]] && exit 1
printf '%s\\n' "\$\$" >"$live_pids/qemu.pid"
sock_dir=''
for arg in "\$@"; do
  if [[ \$arg == unix:/tmp/omarchy-qemu-gpu.*/qmp.sock,* ]]; then
    sock_dir=\${arg#unix:}
    sock_dir=\${sock_dir%/qmp.sock,*}
    break
  fi
done
exec python3 - "\$sock_dir" <<'PY'
import os, signal, socket, sys, time
sock_dir = sys.argv[1]
sockets = []
for name in ("qmp.sock", "guest.sock", "settings.sock"):
    s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    s.bind(os.path.join(sock_dir, name))
    s.listen(1)
    sockets.append(s)
signal.signal(signal.SIGUSR1, lambda *_: sys.exit(0))
signal.signal(signal.SIGTERM, lambda *_: sys.exit(0))
time.sleep(30)
PY
SH
chmod 755 "$live_app/Contents/MacOS/omarchy-vm-helper" "$live_res/runtime/bin/Try Omarchy"

now_ms() {
  python3 -c 'import time; print(int(time.monotonic() * 1000))'
}
wait_for_file_lines() { # file count
  local attempt
  for ((attempt = 0; attempt < 120; attempt++)); do
    if [[ -f $1 ]] && (($(wc -l <"$1" | tr -d ' ') >= $2)); then
      return 0
    fi
    sleep 0.05
  done
  return 1
}
wait_for_exit() { # pid max-attempts
  local attempt
  for ((attempt = 0; attempt < $2; attempt++)); do
    kill -0 "$1" 2>/dev/null || return 0
    sleep 0.05
  done
  return 1
}
assert_dead() { # pid label
  if [[ $1 =~ ^[0-9]+$ ]] && kill -0 "$1" 2>/dev/null; then
    kill -KILL "$1" 2>/dev/null || true
    fail "$2 (pid $1) survived launcher cleanup"
  fi
}

# 1) Zero idle ps polling, fd 9 closed, non-audio bridge restart, and immediate SIGTERM cleanup.
live_log="$live_root/session.log"
: >"$ps_count_file"
rm -f "$live_pids"/*.pids "$live_pids/qemu.pid"
ps_fail_once="$live_root/ps-fail-once"
rm -f "$ps_fail_once"
env PATH="$live_shims:$PATH" OMARCHY_QEMU_GPU_STATE_ROOT="$live_state" \
  OMARCHY_QEMU_GPU_CPUS=4 OMARCHY_QEMU_GPU_MEMORY_MIB=2048 OMARCHY_QEMU_GPU_DISK_GIB=1 \
  OMARCHY_QEMU_GPU_BRIDGES= FAKE_PS_FAIL_ONCE_FILE="$ps_fail_once" \
  "$live_res/scripts/run-qemu-gpu.sh" >"$live_log" 2>&1 &
live_launcher=$!
wait_for_file_lines "$live_pids/waiter.pids" 1 || { kill -KILL "$live_launcher" 2>/dev/null || true; fail "live session did not enter kqueue waiter: $(cat "$live_log")"; }
sleep 0.1
ps_before=$(wc -l <"$ps_count_file" | tr -d ' ')
sleep 0.6
ps_after=$(wc -l <"$ps_count_file" | tr -d ' ')
((ps_after == ps_before)) || { kill -TERM "$live_launcher" 2>/dev/null || true; wait "$live_launcher" 2>/dev/null || true; fail "launcher kept polling ps while idle ($ps_before -> $ps_after)"; }

guest_bridge_pid=$(head -n 1 "$live_pids/guest-status.pids")
kill -KILL "$guest_bridge_pid"
wait_for_file_lines "$live_pids/guest-status.pids" 2 || { kill -TERM "$live_launcher" 2>/dev/null || true; wait "$live_launcher" 2>/dev/null || true; fail "guest-status bridge did not restart: $(cat "$live_log")"; }
# Wait for the post-restart idle waiter (1: initial, 2: 2 s grace, 3: post-restart idle).
wait_for_file_lines "$live_pids/waiter.pids" 3 || { kill -TERM "$live_launcher" 2>/dev/null || true; wait "$live_launcher" 2>/dev/null || true; fail "post-restart waiter did not start"; }
sleep 0.1
assert_contains "$(cat "$live_log")" "guest-status bridge exited"
assert_contains "$(cat "$live_log")" "restarting (1/5)"

fake_qemu_pid=$(cat "$live_pids/qemu.pid")
audio_bridge_pid=$(head -n 1 "$live_pids/native-audio.pids")
restarted_guest_pid=$(tail -n 1 "$live_pids/guest-status.pids")
active_waiter_pid=$(tail -n 1 "$live_pids/waiter.pids")
kill -0 "$active_waiter_pid" 2>/dev/null || fail "post-restart waiter was not running before SIGTERM"

printf '%s\n' "$fake_qemu_pid" >"$ps_fail_once"
term_start=$(now_ms)
kill -TERM "$live_launcher"
if ! wait_for_exit "$live_launcher" 40; then
  kill -KILL "$live_launcher" 2>/dev/null || true
  wait "$live_launcher" 2>/dev/null || true
  fail "SIGTERM did not interrupt the kqueue session waiter promptly"
fi
live_rc=0
wait "$live_launcher" || live_rc=$?
term_elapsed=$(($(now_ms) - term_start))
((live_rc == 143)) || fail "expected launcher exit 143 on SIGTERM, got $live_rc"
((term_elapsed < 1500)) || fail "SIGTERM cleanup took ${term_elapsed}ms"
[[ ! -f $ps_fail_once ]] || fail "transient ps failure probe did not fire"
assert_dead "$fake_qemu_pid" "fake QEMU"
assert_dead "$audio_bridge_pid" "audio bridge"
assert_dead "$restarted_guest_pid" "restarted guest-status bridge"
assert_dead "$active_waiter_pid" "session waiter"

rm -f "$live_pids"/*.pids "$live_pids/qemu.pid"
env PATH="$live_shims:$PATH" OMARCHY_QEMU_GPU_STATE_ROOT="$live_state" \
  OMARCHY_QEMU_GPU_CPUS=4 OMARCHY_QEMU_GPU_MEMORY_MIB=2048 OMARCHY_QEMU_GPU_DISK_GIB=1 \
  OMARCHY_QEMU_GPU_BRIDGES='' \
  "$live_res/scripts/run-qemu-gpu.sh" >"$live_log" 2>&1 &
live_launcher=$!
wait_for_file_lines "$live_pids/waiter.pids" 1 || { kill -TERM "$live_launcher" 2>/dev/null || true; fail "shutdown test did not start"; }
fake_qemu_pid=$(cat "$live_pids/qemu.pid")
: >"$live_root/ps-unavailable"
kill -TERM "$live_launcher"
if ! wait_for_exit "$live_launcher" 80; then
  kill -KILL "$live_launcher" 2>/dev/null || true
  wait "$live_launcher" 2>/dev/null || true
  fail "launcher hung during shutdown with ps unavailable"
fi
live_rc=0
wait "$live_launcher" || live_rc=$?
rm "$live_root/ps-unavailable"
((live_rc == 143)) || fail "expected exit 143 with ps unavailable, got $live_rc"
assert_contains "$(cat "$live_root/failed-ps-calls")" "-p $fake_qemu_pid "
assert_dead "$fake_qemu_pid" "fake QEMU with ps unavailable"
assert_dead "$(cat "$live_pids/native-audio.pids")" "audio bridge with ps unavailable"
assert_dead "$(cat "$live_pids/guest-status.pids")" "guest-status bridge with ps unavailable"
assert_dead "$(cat "$live_pids/waiter.pids")" "session waiter with ps unavailable"

# 2) Killing the audio bridge while QEMU keeps running observes the 2 s grace period before failing.
rm -f "$live_pids"/*.pids "$live_pids/qemu.pid"
live_audio_log="$live_root/audio-fail.log"
env PATH="$live_shims:$PATH" OMARCHY_QEMU_GPU_STATE_ROOT="$live_state" \
  OMARCHY_QEMU_GPU_CPUS=4 OMARCHY_QEMU_GPU_MEMORY_MIB=2048 OMARCHY_QEMU_GPU_DISK_GIB=1 \
  OMARCHY_QEMU_GPU_BRIDGES= \
  "$live_res/scripts/run-qemu-gpu.sh" >"$live_audio_log" 2>&1 &
live_launcher=$!
wait_for_file_lines "$live_pids/waiter.pids" 1 || { kill -KILL "$live_launcher" 2>/dev/null || true; fail "audio failure test did not start"; }
grace_start=$(now_ms)
kill -KILL "$(head -n 1 "$live_pids/native-audio.pids")"
if ! wait_for_exit "$live_launcher" 100; then
  kill -KILL "$live_launcher" 2>/dev/null || true
  wait "$live_launcher" 2>/dev/null || true
  fail "launcher did not fail after audio bridge exited"
fi
live_rc=0
wait "$live_launcher" || live_rc=$?
grace_elapsed=$(($(now_ms) - grace_start))
((live_rc == 1)) || fail "expected launcher exit 1 on audio bridge failure, got $live_rc"
((grace_elapsed >= 1800)) || fail "audio bridge failure skipped the 2 s QEMU grace wait (${grace_elapsed}ms)"
assert_contains "$(cat "$live_audio_log")" "the native audio bridge exited while QEMU was running"
assert_dead "$(cat "$live_pids/qemu.pid")" "fake QEMU after audio failure"

# 3) If QEMU exits during the audio-bridge grace window, the launcher exits cleanly with QEMU's status.
rm -f "$live_pids"/*.pids "$live_pids/qemu.pid"
grace_ok_log="$live_root/audio-grace-ok.log"
env PATH="$live_shims:$PATH" OMARCHY_QEMU_GPU_STATE_ROOT="$live_state" \
  OMARCHY_QEMU_GPU_CPUS=4 OMARCHY_QEMU_GPU_MEMORY_MIB=2048 OMARCHY_QEMU_GPU_DISK_GIB=1 \
  OMARCHY_QEMU_GPU_BRIDGES= \
  "$live_res/scripts/run-qemu-gpu.sh" >"$grace_ok_log" 2>&1 &
live_launcher=$!
wait_for_file_lines "$live_pids/waiter.pids" 1 || { kill -KILL "$live_launcher" 2>/dev/null || true; fail "audio grace ok test did not start"; }
grace_ok_start=$(now_ms)
kill -KILL "$(head -n 1 "$live_pids/native-audio.pids")"
sleep 0.2
kill -USR1 "$(cat "$live_pids/qemu.pid")"
if ! wait_for_exit "$live_launcher" 60; then
  kill -KILL "$live_launcher" 2>/dev/null || true
  wait "$live_launcher" 2>/dev/null || true
  fail "launcher did not exit after QEMU finished during audio grace window"
fi
live_rc=0
wait "$live_launcher" || live_rc=$?
grace_ok_elapsed=$(($(now_ms) - grace_ok_start))
((live_rc == 0)) || fail "expected clean exit 0 when QEMU exits during audio grace, got $live_rc: $(cat "$grace_ok_log")"
((grace_ok_elapsed < 1500)) || fail "QEMU exit during audio grace took ${grace_ok_elapsed}ms"
assert_not_contains "$(cat "$grace_ok_log")" "native audio bridge exited"

# 4) After QEMU exits cleanly, the launcher waits for the audio bridge to drain.
rm -f "$live_pids"/*.pids "$live_pids/qemu.pid" "$live_root/audio-drained"
drain_log="$live_root/audio-drain.log"
env PATH="$live_shims:$PATH" OMARCHY_QEMU_GPU_STATE_ROOT="$live_state" \
  OMARCHY_QEMU_GPU_CPUS=4 OMARCHY_QEMU_GPU_MEMORY_MIB=2048 OMARCHY_QEMU_GPU_DISK_GIB=1 \
  OMARCHY_QEMU_GPU_BRIDGES= FAKE_AUDIO_DRAIN_FILE="$live_root/audio-drained" \
  "$live_res/scripts/run-qemu-gpu.sh" >"$drain_log" 2>&1 &
live_launcher=$!
wait_for_file_lines "$live_pids/waiter.pids" 1 || { kill -KILL "$live_launcher" 2>/dev/null || true; fail "audio drain test did not start"; }
kill -USR1 "$(cat "$live_pids/qemu.pid")"
if ! wait_for_exit "$live_launcher" 60; then
  kill -KILL "$live_launcher" 2>/dev/null || true
  wait "$live_launcher" 2>/dev/null || true
  fail "launcher did not finish audio drain"
fi
live_rc=0
wait "$live_launcher" || live_rc=$?
((live_rc == 0)) || fail "expected exit 0 after audio drain, got $live_rc"
[[ -f $live_root/audio-drained ]] || fail "launcher did not wait for the audio bridge to drain"

# 5) If the kqueue waiter fails unexpectedly, the launcher falls back cleanly and still tracks QEMU exit.
rm -f "$live_pids"/*.pids "$live_pids/qemu.pid"
fallback_log="$live_root/waiter-fallback.log"
env PATH="$live_shims:$PATH" OMARCHY_QEMU_GPU_STATE_ROOT="$live_state" \
  OMARCHY_QEMU_GPU_CPUS=4 OMARCHY_QEMU_GPU_MEMORY_MIB=2048 OMARCHY_QEMU_GPU_DISK_GIB=1 \
  OMARCHY_QEMU_GPU_BRIDGES= FAKE_WAITER_FAIL=1 \
  "$live_res/scripts/run-qemu-gpu.sh" >"$fallback_log" 2>&1 &
live_launcher=$!
wait_for_file_lines "$live_pids/waiter.pids" 2 || { kill -KILL "$live_launcher" 2>/dev/null || true; fail "waiter failure fallback did not continue running"; }
: >"$ps_count_file"
wait_for_file_lines "$ps_count_file" 12 || { kill -TERM "$live_launcher" 2>/dev/null || true; fail "launcher stopped checking children during waiter backoff"; }
waiter_count=$(wc -l <"$live_pids/waiter.pids")
kill -USR1 "$(cat "$live_pids/qemu.pid")"
if ! wait_for_exit "$live_launcher" 60; then
  kill -KILL "$live_launcher" 2>/dev/null || true
  wait "$live_launcher" 2>/dev/null || true
  fail "launcher did not exit after QEMU exited under waiter fallback"
fi
live_rc=0
wait "$live_launcher" || live_rc=$?
((live_rc == 0)) || fail "expected exit 0 under waiter fallback, got $live_rc: $(cat "$fallback_log")"
((waiter_count == 2)) || fail "expected two waiter attempts before QEMU exit, got $waiter_count"

echo "run-qemu-gpu.test: ok"
