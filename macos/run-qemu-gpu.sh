#!/bin/bash
#
# Launches the Omarchy VM: a stock aarch64 Omarchy install that owns its boot
# (edk2 UEFI firmware on pflash → Limine → the guest's own UKI). See
# docs/architecture.md.
#
#   run-qemu-gpu.sh [--ephemeral | --reset-storage | --reset-storage-only] [GUEST_DIR]
#
# Host settings reach the guest as the systemd credential tryomarchy.host
# (SMBIOS type 11), never on the kernel command line, which is the guest's.
# The app reads the progress lines ("[qemu-gpu] Launch phase: …", "Launch
# progress: …", "Reset phase: …", "Ready. QMP: …") and maps "run-qemu-gpu: …"
# errors.

set -euo pipefail

usage() {
  echo "Usage: run-qemu-gpu.sh [--ephemeral | --reset-storage | --reset-storage-only] [GUEST_DIR]" >&2
  exit 64
}

fail() {
  echo "run-qemu-gpu: $*" >&2
  exit 1
}

storage_mode=persistent
reset_only=0
case ${1:-} in
  --ephemeral) storage_mode=ephemeral; shift ;;
  --reset-storage) storage_mode=reset; shift ;;
  --reset-storage-only) storage_mode=reset; reset_only=1; shift ;;
  --*) usage ;;
esac
(($# <= 1)) || usage

if ((reset_only)); then
  echo '[qemu-gpu] Reset phase: checking' >&2
else
  echo '[qemu-gpu] Launch phase: checking' >&2
fi

case ${OMARCHY_QEMU_GPU_DRY_RUN:-0} in 0) dry_run=0 ;; 1) dry_run=1 ;; *) fail "OMARCHY_QEMU_GPU_DRY_RUN must be 0 or 1" ;; esac
case ${OMARCHY_QEMU_GPU_LOCKDOWN:-0} in 0) lockdown_mode=0 ;; 1) lockdown_mode=1 ;; *) fail "OMARCHY_QEMU_GPU_LOCKDOWN must be 0 or 1" ;; esac
lockdown_network=${OMARCHY_QEMU_GPU_LOCKDOWN_NETWORK:-offline}
case $lockdown_network in offline | isolated) ;; *) fail "OMARCHY_QEMU_GPU_LOCKDOWN_NETWORK must be offline or isolated" ;; esac

script_dir=$(cd "$(dirname "$0")" && pwd -P)
resources_dir=$(cd "$script_dir/.." && pwd -P)
contents_dir=$(cd "$resources_dir/.." && pwd -P)
app_bundle=$(cd "$contents_dir/.." && pwd -P)
guest_input=${1:-"$resources_dir/guest"}
qemu_bin="$resources_dir/runtime/bin/Try Omarchy"
qemu_lockdown_bin="$resources_dir/runtime/bin/Try Omarchy Lockdown"
isolated_net_bin="$resources_dir/runtime/bin/omarchy-isolated-net"
qemu_sandbox_profile="$resources_dir/sandbox/qemu-lockdown.sb"
isolated_net_sandbox_profile="$resources_dir/sandbox/isolated-net.sb"
sandbox_exec_bin="/usr/bin/sandbox-exec"
native_bridge="$contents_dir/MacOS/omarchy-vm-helper"
zstd_bin="$resources_dir/runtime/bin/zstd"
firmware_code=${OMARCHY_SHELL_FIRMWARE:-"$resources_dir/firmware/edk2-aarch64-code.fd"}

[[ $(uname -m) == arm64 && $(uname -s) == Darwin ]] || fail "requires an Apple Silicon Mac"
macos_major=$(sw_vers -productVersion | cut -d. -f1)
[[ $macos_major =~ ^[0-9]+$ ]] && ((macos_major >= 15)) || fail "requires macOS 15 or newer"
# Nested virtualization (EL2) is opt-in: the UEFI firmware then runs at EL2
# too, where its virtual-timer interrupt never arrives under HVF, so Limine
# hangs in its first timer wait (seen on macOS 26 and 27, M4 and M5). 1 probes
# EL2 on macOS 26 or newer; 0, the default, always uses EL1.
case ${OMARCHY_QEMU_GPU_NESTED_VIRT:-0} in
  1) ((macos_major >= 26 && !lockdown_mode)) && probe_nested=1 || probe_nested=0 ;;
  0) probe_nested=0 ;;
  *) fail "OMARCHY_QEMU_GPU_NESTED_VIRT must be 0 or 1" ;;
esac
[[ -d $guest_input && ! -L $guest_input ]] || fail "guest directory is missing or unsafe: $guest_input"
guest_dir=$(cd "$guest_input" && pwd -P)

case ${OMARCHY_QEMU_GPU_INSPECT_ONLY:-0} in
  0) codesign --verify --deep --strict "$app_bundle" >/dev/null 2>&1 ||
       fail "the installed app is damaged or has an invalid code signature" ;;
  1) ;;
  *) fail "OMARCHY_QEMU_GPU_INSPECT_ONLY must be 0 or 1" ;;
esac
[[ -f $qemu_bin && -x $qemu_bin && -f $native_bridge && -x $native_bridge && -f $zstd_bin && -x $zstd_bin ]] ||
  fail "the bundled runtime is incomplete"
if ((lockdown_mode)); then
  [[ -f $qemu_lockdown_bin && -x $qemu_lockdown_bin && ! -L $qemu_lockdown_bin ]] ||
    fail "the bundled lockdown QEMU runtime is missing"
  [[ -x $sandbox_exec_bin ]] || fail "macOS sandbox-exec is required for Lockdown Mode"
  [[ -f $qemu_sandbox_profile && ! -L $qemu_sandbox_profile ]] ||
    fail "the lockdown sandbox profile is missing"
  if [[ $lockdown_network == isolated ]]; then
    [[ -f $isolated_net_bin && -x $isolated_net_bin && ! -L $isolated_net_bin ]] ||
      fail "the isolated networking helper is missing"
    [[ -f $isolated_net_sandbox_profile && ! -L $isolated_net_sandbox_profile ]] ||
      fail "the isolated networking sandbox profile is missing"
  fi
  qemu_bin=$qemu_lockdown_bin
fi
[[ -f $firmware_code && ! -L $firmware_code ]] || fail "the bundled UEFI firmware is missing: $firmware_code"

# --- the factory ---------------------------------------------------------------
factory="$guest_dir/factory.json"
[[ -f $factory && ! -L $factory ]] || fail "the guest directory has no factory.json"
factory_field() {
  /usr/bin/plutil -extract "$1" raw -o - "$factory" 2>/dev/null
}
[[ $(factory_field kind) == upstream-shell-factory && $(factory_field format) == 1 ]] ||
  fail "unsupported factory format"
[[ $(factory_field boot) == uefi-limine ]] || fail "the factory does not boot through UEFI"
compressed_name=$(factory_field compressed.path)
compressed_sha=$(factory_field compressed.sha256)
disk_sha=$(factory_field disk.sha256)
disk_bytes=$(factory_field disk.bytes)
[[ $compressed_name =~ ^[A-Za-z0-9._-]+\.img\.zst$ && $compressed_sha =~ ^[0-9a-f]{64}$ &&
  $disk_sha =~ ^[0-9a-f]{64}$ && $disk_bytes =~ ^[1-9][0-9]*$ ]] || fail "the factory manifest is invalid"
compressed="$guest_dir/$compressed_name"
# A release app downloads the compressed factory instead of carrying it
# (FactoryImageDownload.swift) and names the verified copy here. It is only
# read when a new VM disk needs the factory.
if [[ ! -e $compressed && ! -L $compressed ]]; then
  compressed=${OMARCHY_QEMU_GPU_FACTORY_IMAGE:-}
  [[ -z $compressed || ($compressed == /* && $compressed != *$'\n'*) ]] ||
    fail "OMARCHY_QEMU_GPU_FACTORY_IMAGE must be an absolute path"
fi
factory_identity=$disk_sha

if [[ ${OMARCHY_QEMU_GPU_INSPECT_ONLY:-0} == 1 ]]; then
  printf '%s\t%s\n' "$factory_identity" "$disk_bytes"
  exit 0
fi

# --- storage -----------------------------------------------------------------
volume_filesystem() {
  if [[ -n ${OMARCHY_QEMU_GPU_TEST_FS_TYPE:-} ]]; then
    printf '%s\n' "$OMARCHY_QEMU_GPU_TEST_FS_TYPE"
    return
  fi
  local device
  device=$(/bin/df -P "$1" 2>/dev/null | awk 'NR == 2 { print $1 }')
  [[ -n $device ]] || return 1
  # "<device> on <mount point> (<type>, …)"; the mount point may contain spaces.
  /sbin/mount | awk -v prefix="$device on " 'index($0, prefix) == 1 { print; exit }' |
    sed -E 's/.* \(([^,)]+)[,)].*/\1/'
}
free_bytes() {
  if [[ -n ${OMARCHY_QEMU_GPU_TEST_FREE_BYTES:-} ]]; then
    printf '%s\n' "$OMARCHY_QEMU_GPU_TEST_FREE_BYTES"
    return
  fi
  local kibibytes
  kibibytes=$(/bin/df -Pk "$1" 2>/dev/null | awk 'NR == 2 { print $4 }')
  [[ $kibibytes =~ ^[0-9]+$ ]] || return 1
  printf '%s\n' "$((kibibytes * 1024))"
}
require_free_space() { # path bytes
  local available
  available=$(free_bytes "$1") || fail "cannot determine free space on the volume holding $1"
  ((available >= $2)) ||
    fail "not enough free space for the Omarchy VM: $(($2 / 1048576)) MiB required, $((available / 1048576)) MiB available"
}

# The storage folder's marker: a private regular file holding exactly the
# token. The app's folder picker applies the same rules
# (StorageLocationPolicy.hasValidRootMarker, StorageMarkerAgreementTests).
valid_root_marker() { # path
  [[ -f $1 && ! -L $1 && $(/usr/bin/stat -f %u "$1") == "$(id -u)" && $(/usr/bin/stat -f %Lp "$1") == 600 &&
    $(<"$1") == omarchy-qemu-storage-root-v1 ]]
}

# Resolves and checks the storage folder and takes the persistent VM's lock.
open_storage() {
  state_root=${OMARCHY_QEMU_GPU_STATE_ROOT:-"$HOME/Library/Application Support/Try Omarchy/VM/v1"}
  [[ $state_root == /* && $state_root != *$'\n'* && $state_root != *$'\r'* ]] ||
    fail "the VM storage location must be an absolute single-line path"
  case ${state_root%/} in
    '' | /Users | /Volumes | /private | /private/tmp | /tmp) fail "refusing an unsafe VM storage location: $state_root" ;;
  esac
  umask 077
  mkdir -p "$state_root"
  chmod 700 "$state_root"
  state_root=$(cd "$state_root" && pwd -P)
  [[ $(/usr/bin/stat -f %u "$state_root") == "$(id -u)" ]] || fail "the VM storage folder is not owned by this user: $state_root"

  # VM disks are sparse APFS clones; other filesystems would allocate every byte.
  filesystem=$(volume_filesystem "$state_root") || filesystem=''
  [[ -n $filesystem ]] || fail "cannot determine the filesystem holding $state_root"
  [[ $filesystem == apfs ]] || fail "the Omarchy VM requires an APFS volume; $state_root is on $filesystem"

  # The app checks this marker before it stores its per-workspace settings here.
  root_marker="$state_root/.omarchy-qemu-storage"
  if [[ ! -e $root_marker && ! -L $root_marker ]]; then
    (set -o noclobber; printf '%s\n' omarchy-qemu-storage-root-v1 >"$root_marker") 2>/dev/null || true
  fi
  valid_root_marker "$root_marker" || fail "the VM storage folder has an invalid marker: $root_marker"
  vm_dir="$state_root/shell"
  factory_cache="$state_root/shell-factory"
  mkdir -p "$vm_dir" "$factory_cache"
  chmod 700 "$vm_dir" "$factory_cache"

  [[ -x /usr/bin/lockf ]] || fail "/usr/bin/lockf is required"
  # One persistent VM per storage folder. A disposable VM runs beside it.
  if [[ $storage_mode != ephemeral ]]; then
    exec 9>>"$vm_dir/lock"
    /usr/bin/lockf -s -t 0 9 || fail "this VM is already open"
  fi
  disk="$vm_dir/disk.img"
  vars="$vm_dir/efi-vars.fd"
  metadata="$vm_dir/vm.json"
  # Another app's newer core may have written a layout this one does not know.
  # It refuses that VM rather than migrating it.
  if [[ -f $metadata && ! -L $metadata ]]; then
    layout=$(/usr/bin/plutil -extract format raw -o - "$metadata" 2>/dev/null) || layout=1
    [[ $layout == 1 ]] || fail "this VM uses a storage layout this version does not know; update the app"
  fi
}

reset_vm() {
  rm -f "$disk" "$disk.partial" "$vars" "$metadata" "$vm_dir/guest-status.json"
}

# A reset-only request needs none of the launch inputs below.
if ((reset_only)); then
  open_storage
  echo '[qemu-gpu] Reset phase: deleting' >&2
  reset_vm
  echo '[qemu-gpu] Reset phase: finishing' >&2
  echo '[qemu-gpu] Reset complete.' >&2
  exit 0
fi

# --- QEMU capabilities -------------------------------------------------------------
# The app's signature covers the runtime; these catch a development build
# staged without the project's QEMU patches.
for marker in TryOmarchy.icns OMARCHY_SDL_AUDIO_CONTROL_DIRECTORY guest_owner_uid; do
  LC_ALL=C grep -aFq "$marker" "$qemu_bin" || fail "the bundled QEMU lacks the project patches; run make runtime"
done
qemu_devices=$("$qemu_bin" -device help 2>&1) || fail "cannot inspect the bundled QEMU"
require_qemu_device() {
  [[ $qemu_devices == *"name \"$1\""* ]] || fail "the bundled QEMU does not provide $1; run make runtime"
}
for device in hda-micro intel-hda virtconsole virtserialport virtio-balloon-pci virtio-9p-pci \
  virtio-fs-pci virtio-blk-pci virtio-gpu-gl-pci virtio-keyboard-pci virtio-net-pci virtio-rng-pci \
  virtio-serial-pci virtio-tablet-pci virtio-pinch-pci qemu-xhci usb-kbd; do
  require_qemu_device "$device"
done

# --- bridges -----------------------------------------------------------------
# Audio and the guest status always run. The app that starts the VM chooses
# the others; without settings the guest has no settings port, so Omarchy's
# Setup menu shows no row for an app that cannot open them, and without
# stay-awake it has no Stay Awake port.
if ((lockdown_mode)); then
  enabled_bridges=""
else
  enabled_bridges=${OMARCHY_QEMU_GPU_BRIDGES-clipboard authentication camera battery timezone stay-awake settings}
  for bridge in $enabled_bridges; do
    case $bridge in
      clipboard | authentication | camera | battery | timezone | stay-awake | settings) ;;
      *) fail "OMARCHY_QEMU_GPU_BRIDGES names an unknown bridge: $bridge" ;;
    esac
  done
fi
bridge_enabled() { [[ " $enabled_bridges " == *" $1 "* ]]; }

# --- product -----------------------------------------------------------------
# QEMU owns the Omarchy window, so its Dock entry, icon and menus name the app
# that runs the VM: Try Omarchy, or the app that embeds the kit.
product_name=${OMARCHY_PRODUCT_NAME:-Try Omarchy}
[[ ${#product_name} -le 1024 && $product_name != *[[:cntrl:]]* && $product_name =~ ^[^[:space:]](.*[^[:space:]])?$ ]] ||
  fail "OMARCHY_PRODUCT_NAME must be a single-line name without surrounding spaces"
unset TRYOMARCHY_PRODUCT_ICON
if [[ -n ${OMARCHY_PRODUCT_ICON:-} ]]; then
  [[ $OMARCHY_PRODUCT_ICON == /* && $OMARCHY_PRODUCT_ICON != *[[:cntrl:]]* && -f $OMARCHY_PRODUCT_ICON ]] ||
    fail "OMARCHY_PRODUCT_ICON must be the absolute path of an icon file"
  if ((!lockdown_mode)) || [[ $OMARCHY_PRODUCT_ICON == "$app_bundle"/* ]]; then
    export TRYOMARCHY_PRODUCT_ICON=$OMARCHY_PRODUCT_ICON
  fi
elif [[ -f $resources_dir/TryOmarchy.icns ]]; then
  export TRYOMARCHY_PRODUCT_ICON="$resources_dir/TryOmarchy.icns"
fi

# --- resources ---------------------------------------------------------------
host_cpu_count=$(sysctl -n hw.logicalcpu)
((host_cpu_count >= 4)) || fail "the guest requires at least four host CPUs"
default_vcpu_count=$((host_cpu_count < 8 ? host_cpu_count : 8))
vcpu_count=${OMARCHY_QEMU_GPU_CPUS-$default_vcpu_count}
[[ $vcpu_count =~ ^[1-9][0-9]{0,6}$ ]] && ((vcpu_count >= 4 && vcpu_count <= host_cpu_count)) ||
  fail "OMARCHY_QEMU_GPU_CPUS must be between 4 and $host_cpu_count"
host_memory_mib=$(($(sysctl -n hw.memsize) / 1048576))
default_memory_mib=$((host_memory_mib >= 16384 ? 8192 : 4096))
memory_mib=${OMARCHY_QEMU_GPU_MEMORY_MIB:-$default_memory_mib}
[[ $memory_mib =~ ^[0-9]{1,7}$ ]] || fail "OMARCHY_QEMU_GPU_MEMORY_MIB must be a whole number of MiB"
memory_mib=$((10#$memory_mib))
((memory_mib >= 2048)) || fail "the guest requires at least 2048 MiB of memory"
((memory_mib <= 4096 || memory_mib + 4096 <= host_memory_mib)) ||
  fail "OMARCHY_QEMU_GPU_MEMORY_MIB must leave the host at least 4096 MiB"

disk_capacity_gib=${OMARCHY_QEMU_GPU_DISK_GIB:-}
if [[ -n $disk_capacity_gib ]]; then
  [[ $disk_capacity_gib =~ ^[1-9][0-9]{0,3}$ ]] && ((disk_capacity_gib <= 8192)) ||
    fail "OMARCHY_QEMU_GPU_DISK_GIB must be a whole number of GiB from 1 to 8192"
fi

# --- host settings for the guest (credential tryomarchy.host) ---------------------
host_options="omarchy.qemu_virgl=1 omarchy.virgl_dual_source=1"

source "$script_dir/qemu-port-forwarding.sh"
source "$script_dir/qemu-networking.sh"
if ((lockdown_mode)); then
  QEMU_NETWORK_MODE="lockdown-$lockdown_network"
  network_forwards=""
  qemu_netdev=""
  port_forwarding_summary="disabled in Lockdown Mode"
else
  qemu_network_validate
  network_forwards=${OMARCHY_QEMU_GPU_PORT_FORWARDS:-}
  [[ $QEMU_NETWORK_MODE == nat ]] || network_forwards=
  qemu_port_forwarding_configure "$network_forwards" || fail "$QEMU_PORT_FORWARDING_ERROR"
  qemu_netdev=$QEMU_PORT_FORWARDING_NETDEV
  port_forwarding_summary=$QEMU_PORT_FORWARDING_SUMMARY
  if ((QEMU_PORT_FORWARDING_ENABLES_SSH)); then
    host_options+=" tryomarchy.ssh_access=1"
  elif [[ $QEMU_NETWORK_MODE == bridged && ${QEMU_NETWORK_SSH:-0} == 1 ]]; then
    host_options+=" tryomarchy.ssh_access=1 tryomarchy.ssh_from=any"
  fi
  [[ $QEMU_NETWORK_MODE == nat ]] || port_forwarding_summary='inactive in bridged mode'
fi

keyboard=$("$native_bridge" --host-keyboard-geometry) || fail "cannot detect the Mac keyboard geometry"
case $keyboard in ansi | iso | jis) host_options+=" tryomarchy.keyboard=$keyboard" ;; *) fail "invalid keyboard geometry" ;; esac
# QEMU's Cocoa display maps the ISO section key from the same geometry.
export TRYOMARCHY_KEYBOARD=$keyboard
# A non-Latin input method lets Caps Lock switch input source, as the Mac's
# 한/영 key on Korean Macs. Cocoa then mirrors the Mac input source into the
# guest. JIS Macs keep their かな/英数 keys.
unset TRYOMARCHY_CAPS_LOCK
if [[ $keyboard != jis ]]; then
  caps_lock_input=$("$native_bridge" --host-caps-lock-input 2>/dev/null) || caps_lock_input=
  case $caps_lock_input in
    hangul | input-method) export TRYOMARCHY_CAPS_LOCK=$caps_lock_input ;;
  esac
fi

# The camera housing of the Mac's built-in panel, one WIDTHxHEIGHT:TOP per
# display mode in pixels: QEMU's full screen covers the strip beside it, and
# the guest describes it to Omarchy's bar. Nothing on a Mac without a notch,
# or with the launcher's Camera notch setting off (OMARCHY_QEMU_GPU_NOTCH=0):
# full screen then stays below the housing, which QEMU reads as
# TRYOMARCHY_NOTCH=0. The notch is cosmetic, so a failed probe only leaves it
# out.
case ${OMARCHY_QEMU_GPU_NOTCH:-1} in
  1) ;;
  0) export TRYOMARCHY_NOTCH=0 ;;
  *) fail "OMARCHY_QEMU_GPU_NOTCH must be 0 or 1" ;;
esac
if [[ ${TRYOMARCHY_NOTCH:-1} != 0 ]]; then
  display_cutouts=$("$native_bridge" --host-display-cutouts 2>/dev/null) || display_cutouts=
  if [[ $display_cutouts =~ ^[1-9][0-9]{0,4}x[1-9][0-9]{0,4}:[1-9][0-9]{0,3}(,[1-9][0-9]{0,4}x[1-9][0-9]{0,4}:[1-9][0-9]{0,3}){0,63}$ ]]; then
    host_options+=" tryomarchy.display_cutouts=$display_cutouts"
  elif [[ -n $display_cutouts ]]; then
    echo "run-qemu-gpu: ignoring unexpected display cutouts: $display_cutouts" >&2
  fi
fi

if ((!lockdown_mode)); then
  if [[ -n ${OMARCHY_QEMU_GPU_MAC_LANGUAGE:-} ]]; then
    [[ $OMARCHY_QEMU_GPU_MAC_LANGUAGE =~ ^[a-z]{2,3}$ ]] || fail "invalid Mac language"
    host_options+=" tryomarchy.mac_language=$OMARCHY_QEMU_GPU_MAC_LANGUAGE"
  fi
  case ${OMARCHY_QEMU_GPU_LOCALE:-} in
    '') ;;
    en_US.UTF-8 | zh_TW.UTF-8 | zh_CN.UTF-8 | ko_KR.UTF-8 | ja_JP.UTF-8) host_options+=" tryomarchy.locale=$OMARCHY_QEMU_GPU_LOCALE" ;;
    *) fail "unsupported guest locale: $OMARCHY_QEMU_GPU_LOCALE" ;;
  esac
  host_timezone=$("$native_bridge" --host-timezone) || fail "cannot read the Mac time zone"
  case $host_timezone in
    '' | *[!A-Za-z0-9_+/-]* | /* | */ | *//* | . | .. | ./* | ../* | */./* | */../*) fail "invalid Mac time zone" ;;
  esac
  host_options+=" tryomarchy.timezone=$host_timezone"
fi

# One optional Mac folder for the guest. The app validates the selection
# first; re-check so a stray environment value can never export an unsafe tree.
# Lockdown Mode unconditionally disables folder sharing.
shared_folder=${OMARCHY_QEMU_GPU_SHARED_FOLDER:-}
((lockdown_mode)) && shared_folder=""
if [[ -n $shared_folder ]]; then
  [[ $shared_folder == /* && $shared_folder != *$'\n'* && $shared_folder != *$'\r'* && $shared_folder != *,* ]] ||
    fail "shared folder path contains an unsupported character"
  [[ -d $shared_folder && ! -L $shared_folder ]] || fail "shared folder is missing or is a symbolic link: $shared_folder"
  shared_folder=$(cd "$shared_folder" && pwd -P) || fail "cannot resolve the shared folder"
  # A symlink in the middle of the path can resolve to a name the first check
  # never saw, so validate the canonical path before it goes into -fsdev.
  [[ $shared_folder != *$'\n'* && $shared_folder != *$'\r'* && $shared_folder != *,* ]] ||
    fail "shared folder resolves to a path with an unsupported character: $shared_folder"
  [[ $(/usr/bin/stat -f %u "$shared_folder") == "$(id -u)" ]] || fail "shared folder must be owned by this user: $shared_folder"
  home_dir=$(cd "$HOME" 2>/dev/null && pwd -P || true)
  case $shared_folder in
    / | /Users | /private | /private/tmp | /tmp | /System | /Library | /Applications | /Volumes)
      fail "refusing to share a system directory: $shared_folder" ;;
  esac
  if [[ -n $home_dir ]]; then
    [[ $shared_folder != "$home_dir" ]] || fail "refusing to share the whole home folder"
    [[ $shared_folder != "$home_dir/Library" && $shared_folder != "$home_dir/Library/"* ]] ||
      fail "refusing to share the Library folder"
  fi
  # The guest links ~/<name> to the mount; the name travels as URL-safe base64.
  shared_folder_name=${shared_folder##*/}
  name_encoded=$(printf '%s' "$shared_folder_name" | base64 | tr '+/' '-_' | tr -d '=\n')
  [[ $name_encoded =~ ^[A-Za-z0-9_-]+$ ]] || fail "cannot encode the shared folder name"
  host_options+=" omarchy.shared_folder_name=$name_encoded"
fi

credential() { # name value
  printf 'io.systemd.credential.binary:%s=%s' "$1" "$(printf '%s' "$2" | base64 | tr -d '\n')"
}

fido_device=${OMARCHY_QEMU_GPU_FIDO_DEVICE:-}
((lockdown_mode)) && fido_device=""
if [[ -n $fido_device ]]; then
  [[ $fido_device =~ ^0x[0-9A-Fa-f]{1,16}$ && ! $fido_device =~ ^0x0+$ ]] ||
    fail "OMARCHY_QEMU_GPU_FIDO_DEVICE must be one ID from --list-fido-devices"
  [[ -z ${OMARCHY_QEMU_GPU_USB_HOST:-} ]] ||
    fail "choose FIDO forwarding or experimental whole-device USB passthrough"
fi

# Experimental host USB passthrough: usb-host properties, either a device
# class (vendorid=0x05ac) or exact host ports. Anything else is refused rather
# than reinterpreted as further QEMU options.
usb_host_properties=${OMARCHY_QEMU_GPU_USB_HOST:-}
((lockdown_mode)) && usb_host_properties=""
if [[ -n $usb_host_properties ]]; then
  [[ $usb_host_properties =~ ^[a-z]+=[0-9A-Fa-fx.]+(,[a-z]+=[0-9A-Fa-fx.]+)*$ ]] ||
    fail "OMARCHY_QEMU_GPU_USB_HOST must be usb-host properties, for example vendorid=0x05ac"
  require_qemu_device usb-host
  # Unpatched QEMU reads hostbus=0 as "any bus" and could take a twin.
  LC_ALL=C grep -aFq 'exact bus 0 matching' "$qemu_bin" ||
    fail "the bundled QEMU lacks exact USB bus matching; run make runtime"
fi

# Diagnostics for HVF memory-mapping crashes.
hvf_trace_log=${OMARCHY_QEMU_GPU_HVF_TRACE_LOG:-}
((lockdown_mode)) && hvf_trace_log=""
[[ -z $hvf_trace_log || $hvf_trace_log == /* ]] || fail "OMARCHY_QEMU_GPU_HVF_TRACE_LOG must be an absolute path"

# Integration updates: the app shares its bundled try-omarchy package on every
# boot. The guest installs it before login only when it is newer than the
# installed one (try-omarchy-package-install.service), so a guest that already
# took a newer package from [omarchy] keeps it. OMARCHY_SHELL_INSTALL_PACKAGE
# names another archive; an empty value turns the offer off.
# Lockdown Mode omits the 9p package share so zero virtio-9p surface exists.
bundled_package=""
for candidate in "$resources_dir"/guest-packages/try-omarchy-*.pkg.tar.zst; do
  [[ -f $candidate ]] && bundled_package=$candidate
done
package_to_install=${OMARCHY_SHELL_INSTALL_PACKAGE-$bundled_package}
((lockdown_mode)) && package_to_install=""
if [[ -n $package_to_install ]]; then
  [[ -f $package_to_install && ! -L $package_to_install &&
    ${package_to_install##*/} =~ ^try-omarchy-[0-9][A-Za-z0-9._+-]*-(aarch64|any)\.pkg\.tar\.zst$ ]] ||
    fail "invalid integration package: $package_to_install"
fi

# --- machine ---------------------------------------------------------------------
qemu_machine='virt,gic-version=3'
qemu_accel=(-accel hvf)
# On Macs without EL2 support the probe aborts; a subshell keeps the shell's
# job report about that out of the launch log.
if ((probe_nested)) && (
  printf '%s\n' '{"execute":"qmp_capabilities"}' '{"execute":"quit"}' |
    "$qemu_bin" -machine 'virt,gic-version=3,virtualization=on' -accel 'hvf,kernel-irqchip=on' \
      -cpu 'host,pmu=off' -smp 1 -m 128M -nodefaults -display none -S -qmp stdio
) >/dev/null 2>&1; then
  qemu_machine='virt,gic-version=3,virtualization=on'
  qemu_accel=(-accel 'hvf,kernel-irqchip=on')
  echo '[qemu-gpu] Nested virtualization is enabled.' >&2
elif ((probe_nested)); then
  echo '[qemu-gpu] Nested virtualization is unavailable; using the compatible EL1 path.' >&2
else
  echo '[qemu-gpu] Nested virtualization is off; using the EL1 path.' >&2
fi

case ${OMARCHY_QEMU_GPU_IMMERSIVE:-1} in
  1) full_screen=on immersive=on ;;
  0) full_screen=off immersive=off ;;
  *) fail "OMARCHY_QEMU_GPU_IMMERSIVE must be 0 or 1" ;;
esac

# Mac keycodes that stay with macOS while full grab owns the keyboard. Unset
# keeps the app's defaults (brightness, Mission Control, Spotlight,
# Dictation, Do Not Disturb); empty sends every dedicated key to Omarchy.
# A keycode with modifiers, such as 124+ctrl, is a shortcut that stays with
# macOS only while exactly those modifiers are held. QEMU separates options
# with commas, so the display option lists them with colons.
host_keys=${OMARCHY_QEMU_GPU_HOST_KEYS-131,144,145,160,176,177,178}
cocoa_host_keys=""
if [[ -n $host_keys ]]; then
  host_keys_error="OMARCHY_QEMU_GPU_HOST_KEYS must be comma-separated keycodes from 0 to 255, each with optional +ctrl, +opt, +shift or +cmd"
  host_key_pattern='[0-9]{1,3}(\+(ctrl|opt|shift|cmd))*'
  [[ $host_keys =~ ^$host_key_pattern(,$host_key_pattern)*$ ]] || fail "$host_keys_error"
  IFS=, read -r -a host_key_list <<<"$host_keys"
  host_shortcut_count=0
  for host_key in "${host_key_list[@]}"; do
    ((10#${host_key%%+*} <= 255)) || fail "$host_keys_error"
    [[ $host_key != *+* ]] || ((++host_shortcut_count))
  done
  ((host_shortcut_count <= 64)) ||
    fail "OMARCHY_QEMU_GPU_HOST_KEYS can keep at most 64 shortcuts with macOS"
  LC_ALL=C grep -aFq 'host-keys must be keycodes' "$qemu_bin" ||
    fail "the bundled QEMU cannot leave the Mac's dedicated keys with macOS; run make runtime"
  if [[ $host_keys == *+* ]]; then
    LC_ALL=C grep -aFq 'optional +ctrl, +opt, +shift or +cmd' "$qemu_bin" ||
      fail "the bundled QEMU cannot leave shortcuts with macOS; run make runtime"
  fi
  cocoa_host_keys=",host-keys=${host_keys//,/:}"
fi

# Media transport keys go to Omarchy only when the Keyboard setting says so.
case ${OMARCHY_QEMU_GPU_MEDIA_KEYS:-0} in
  0) cocoa_media_keys="" ;;
  1) cocoa_media_keys=",media-keys=on" ;;
  *) fail "OMARCHY_QEMU_GPU_MEDIA_KEYS must be 0 or 1" ;;
esac
if [[ -n $cocoa_media_keys ]]; then
  LC_ALL=C grep -aFq 'media-keys=on|off' "$qemu_bin" ||
    fail "the bundled QEMU cannot send the Mac's media keys to Omarchy; run make runtime"
fi

# The shortcut that gives macOS the keyboard and mouse until Omarchy is
# focused again, as a keycode with modifiers, such as 5+ctrl+opt. Unset or
# empty keeps QEMU's own Control-Option-G, which releases only the mouse.
release_key=${OMARCHY_QEMU_GPU_RELEASE_KEY-}
cocoa_release_key=""
if [[ -n $release_key ]]; then
  release_key_error="OMARCHY_QEMU_GPU_RELEASE_KEY must be one keycode from 0 to 255 with at least one of +ctrl, +opt, +shift or +cmd"
  [[ $release_key =~ ^[0-9]{1,3}(\+(ctrl|opt|shift|cmd))+$ ]] || fail "$release_key_error"
  ((10#${release_key%%+*} <= 255)) || fail "$release_key_error"
  LC_ALL=C grep -aFq 'release-key must be one keycode' "$qemu_bin" ||
    fail "the bundled QEMU cannot release the keyboard from a shortcut; run make runtime"
  cocoa_release_key=",release-key=$release_key"
fi

# In immersive mode, one virtio-gpu head per Mac display, arranged as the
# Mac's display settings are. The helper lists the main display first, as
# OUTPUT:XxY in Hyprland's logical pixels; the guest places its outputs from
# that line, and QEMU reads it as TRYOMARCHY_DISPLAY_LAYOUT to give each
# window its head. The built-in panel's output, named beside it, keeps the
# camera housing. Only the launcher's All Displays setting
# (OMARCHY_QEMU_GPU_DISPLAYS=1, off by default) in full screen gives more than
# one head; a window, one display, or a failed probe keep one.
case ${OMARCHY_QEMU_GPU_DISPLAYS:-0} in
  0 | 1) ;;
  *) fail "OMARCHY_QEMU_GPU_DISPLAYS must be 0 or 1" ;;
esac
# Full screen's first mode is the main display's size in pixels. Linux sizes
# its console when it probes the GPU and keeps that size, so the size has to
# be there before full screen reports it; a window starts at 1920x1080 as before.
gpu_xres=1920 gpu_yres=1080
if [[ $immersive == on ]]; then
  display_pixels=$("$native_bridge" --host-display-pixels 2>/dev/null) || display_pixels=
  if [[ $display_pixels =~ ^([1-9][0-9]{2,4})x([1-9][0-9]{2,4})$ ]] &&
     ((BASH_REMATCH[1] <= 16384 && BASH_REMATCH[2] <= 16384)); then
    gpu_xres=${BASH_REMATCH[1]} gpu_yres=${BASH_REMATCH[2]}
  elif [[ -n $display_pixels ]]; then
    echo "run-qemu-gpu: ignoring unexpected display size: $display_pixels" >&2
  fi
fi
display_count=1
unset TRYOMARCHY_DISPLAY_LAYOUT
if [[ $immersive == on && ${OMARCHY_QEMU_GPU_DISPLAYS:-0} == 1 ]]; then
  display_layout=$("$native_bridge" --host-display-layout 2>/dev/null) || display_layout=
  placement='Virtual-[1-4]:[0-9]{1,5}x[0-9]{1,5}'
  if [[ $display_layout =~ ^$placement(,$placement){1,3}$ ]]; then
    IFS=, read -ra placements <<<"$display_layout"
    display_count=${#placements[@]}
    host_options+=" tryomarchy.display_layout=$display_layout"
    export TRYOMARCHY_DISPLAY_LAYOUT=$display_layout
    display_panel=$("$native_bridge" --host-display-panel 2>/dev/null) || display_panel=
    if [[ $display_panel =~ ^Virtual-[1-4]$ && ",$display_layout" == *",$display_panel:"* ]]; then
      host_options+=" tryomarchy.display_panel=$display_panel"
    elif [[ -n $display_panel ]]; then
      echo "run-qemu-gpu: ignoring unexpected display panel: $display_panel" >&2
    fi
  elif [[ -n $display_layout && ! $display_layout =~ ^$placement$ ]]; then
    echo "run-qemu-gpu: ignoring unexpected display layout: $display_layout" >&2
  fi
fi

case ${OMARCHY_QEMU_GPU_VIDEO:-0} in
  0) gpu_video="" ;;
  1) gpu_video="video=on," ;;
  *) fail "OMARCHY_QEMU_GPU_VIDEO must be 0 or 1" ;;
esac
if [[ -n $gpu_video ]]; then
  LC_ALL=C grep -aFq 'virgl video acceleration' "$qemu_bin" ||
    fail "the bundled QEMU lacks hardware video acceleration; run make runtime"
  virgl_video_linked=0
  for virgl_lib in "$resources_dir/runtime/lib"/libvirglrenderer*.dylib; do
    [[ -f $virgl_lib ]] || continue
    if LC_ALL=C grep -aFq 'VideoToolbox.framework' "$virgl_lib"; then
      virgl_video_linked=1
      break
    fi
  done
  ((virgl_video_linked)) ||
    fail "the bundled QEMU lacks hardware video acceleration; run make runtime"
fi

open_storage
if [[ $storage_mode == reset ]]; then
  reset_vm
  storage_mode=persistent
fi

# The decompressed factory is kept once per factory identity and cloned (APFS
# clonefile) for each new VM, so creating or resetting a VM costs no space. A
# disposable VM first tries to clone the storage folder's copy, and so does a
# VM whose storage the app keeps elsewhere for one session
# (OMARCHY_QEMU_GPU_FACTORY_CACHE, the main storage folder's shell-factory).
factory_disk="$factory_cache/$factory_identity.img"
shared_factory=${OMARCHY_QEMU_GPU_FACTORY_CACHE:-}
[[ -z $shared_factory || ($shared_factory == /* && $shared_factory != *$'\n'*) ]] ||
  fail "OMARCHY_QEMU_GPU_FACTORY_CACHE must be an absolute path"
prepare_factory_disk() {
  [[ -f $factory_disk ]] && return 0
  if [[ -n $shared_factory ]]; then
    local shared="$shared_factory/$factory_identity.img"
    if [[ -f $shared && ! -L $shared ]] && /bin/cp -c "$shared" "$factory_disk.partial" 2>/dev/null; then
      mv -f "$factory_disk.partial" "$factory_disk"
      return 0
    fi
    rm -f "$factory_disk.partial"
  fi
  [[ -n $compressed && -f $compressed && ! -L $compressed ]] ||
    fail "the Omarchy image has not been downloaded; open Try Omarchy to download it"
  echo '[qemu-gpu] Preparing the Omarchy factory disk (first launch only)...' >&2
  echo '[qemu-gpu] Launch phase: verifying' >&2
  local stale
  for stale in "$factory_cache"/*.img "$factory_cache"/*.partial; do
    [[ -e $stale ]] && rm -f "$stale"
  done
  # The decompressed disk is sparse, but about half of it is written.
  require_free_space "$factory_cache" $((disk_bytes / 2 + 1073741824))
  local actual available
  actual=$(/usr/bin/shasum -a 256 "$compressed" | cut -d' ' -f1)
  [[ $actual == "$compressed_sha" ]] || fail "the Omarchy factory image is damaged: $compressed"
  echo '[qemu-gpu] Launch phase: preparing' >&2
  # A failed decompression (most often a full disk) must not leave gigabytes
  # of partial disk behind.
  if ! decompress_factory_disk; then
    rm -f "$factory_disk.partial"
    available=$(free_bytes "$factory_cache") || available=0
    ((available >= 1073741824)) || fail "not enough free space to prepare the Omarchy VM; free up some space and launch again"
    fail "could not decompress the factory disk"
  fi
  [[ $(/usr/bin/stat -f %z "$factory_disk.partial") == "$disk_bytes" ]] || fail "the factory disk has the wrong size"
  chmod 600 "$factory_disk.partial"
  echo '[qemu-gpu] Launch phase: finishing' >&2
  # zstd leaves much of the filesystem's free space allocated on APFS where
  # data and zeros alternate; return those blocks (about half the disk).
  "$native_bridge" --sparsify "$factory_disk.partial" >/dev/null || true
  mv -f "$factory_disk.partial" "$factory_disk"
}

# The sparse output grows to its full size as zstd writes it, so its size
# measures progress.
decompress_factory_disk() {
  local size percent reported=-1 status=0
  "$zstd_bin" -q -d --sparse -f "$compressed" -o "$factory_disk.partial" &
  decompress_pid=$!
  while kill -0 "$decompress_pid" 2>/dev/null; do
    size=$(/usr/bin/stat -f %z "$factory_disk.partial" 2>/dev/null) || size=0
    percent=$((size * 100 / disk_bytes))
    if ((percent > reported && percent < 100)); then
      echo "[qemu-gpu] Launch progress: $percent" >&2
      reported=$percent
    fi
    sleep 0.25
  done
  wait "$decompress_pid" || status=$?
  decompress_pid=''
  return "$status"
}

new_disk() { # destination
  prepare_factory_disk
  /bin/cp -c "$factory_disk" "$1" 2>/dev/null || fail "could not clone the factory disk (the VM storage must be on APFS)"
  chmod 600 "$1"
}

new_vars() { # destination
  /bin/dd if=/dev/null of="$1" bs=1 count=0 seek=67108864 2>/dev/null || fail "could not create the UEFI variable store"
  chmod 600 "$1"
}

# --- run directory -----------------------------------------------------------------
# Remove run directories left by a launcher that was killed, once neither it
# nor its QEMU is still alive.
reap_stale_work_dirs() {
  local candidate marker launcher_pid qemu_pid_file stale_qemu_pid live
  live=$(ps -U "$(id -u)" -o pid= 2>/dev/null) || return 0
  for candidate in /private/tmp/omarchy-qemu-gpu.??????; do
    [[ -d $candidate && ! -L $candidate && $(/usr/bin/stat -f %u "$candidate") == "$(id -u)" ]] || continue
    marker="$candidate/.run-qemu-gpu.owner"
    [[ -f $marker && ! -L $marker && $(<"$marker") =~ ^run-qemu-gpu:v2:([0-9]+)$ ]] || continue
    launcher_pid=${BASH_REMATCH[1]}
    stale_qemu_pid=''
    qemu_pid_file="$candidate/.qemu.pid"
    [[ -f $qemu_pid_file && ! -L $qemu_pid_file ]] && stale_qemu_pid=$(<"$qemu_pid_file")
    [[ -z $stale_qemu_pid || $stale_qemu_pid =~ ^[0-9]+$ ]] || continue
    if grep -qxE "[[:space:]]*($launcher_pid${stale_qemu_pid:+|$stale_qemu_pid})" <<<"$live"; then
      continue
    fi
    /bin/rm -rf "$candidate"
  done
}
reap_stale_work_dirs

work_dir=$(mktemp -d '/private/tmp/omarchy-qemu-gpu.XXXXXX') || fail "could not create a private temporary directory"
printf 'run-qemu-gpu:v2:%s\n' "$$" >"$work_dir/.run-qemu-gpu.owner"
# Every exit from here on stops QEMU and the bridges and removes the work directory.
qemu_pid=""
isolated_net_pid=""
decompress_pid=''
waiter_pid=''
bridge_pids=()

child_state() { # pid -> prints live | zombie | absent | unknown
  local attempt line ppid state ps_rc children child
  for ((attempt = 0; attempt < 5; attempt++)); do
    ps_rc=0
    line=$(ps -p "$1" -o ppid=,state= 2>/dev/null) || ps_rc=$?
    if ((ps_rc == 0)); then
      if read -r ppid state <<<"$line" && [[ $ppid =~ ^[0-9]+$ && -n $state ]]; then
        if [[ $ppid != "$$" ]]; then
          printf 'absent\n'
        elif [[ $state == *Z* ]]; then
          printf 'zombie\n'
        else
          printf 'live\n'
        fi
        return 0
      fi
    elif ((ps_rc == 1)) && ! kill -0 "$1" 2>/dev/null; then
      printf 'absent\n'
      return 0
    fi
    if children=$(/usr/bin/pgrep -P "$$" 2>/dev/null); then
      while read -r child; do
        if [[ $child == "$1" ]]; then
          printf 'live\n'
          return 0
        fi
      done <<<"$children"
      printf 'absent\n'
      return 0
    elif (($? == 1)); then
      printf 'absent\n'
      return 0
    fi
    sleep 0.05
  done
  printf 'unknown\n'
}

is_running() {
  local state
  state=$(child_state "$1")
  [[ $state == live || $state == unknown ]]
}

terminate() { # pid attempts
  local pid=$1 attempt state killed=0
  [[ $pid =~ ^[0-9]+$ ]] || return 0
  state=$(child_state "$pid")
  [[ $state != unknown ]] || return 1
  if [[ $state == live ]]; then
    kill -TERM "$pid" 2>/dev/null || true
    for ((attempt = 0; attempt < $2; attempt++)); do
      state=$(child_state "$pid")
      [[ $state == live || $state == unknown ]] || break
      sleep 0.05
    done
    if [[ $state == live || $state == unknown ]]; then
      state=$(child_state "$pid")
      [[ $state != unknown ]] || return 1
      if [[ $state == live ]]; then
        kill -KILL "$pid" 2>/dev/null || return 1
        killed=1
      fi
    fi
  fi
  if ((killed)) || [[ $state == zombie ]]; then
    wait "$pid" 2>/dev/null || true
  fi
}

cleanup() {
  local status=$? pid keep_work_dir=0
  trap - EXIT HUP INT TERM
  set +e
  [[ -z $waiter_pid ]] || terminate "$waiter_pid" 20
  [[ -z $qemu_pid ]] || terminate "$qemu_pid" 40 || keep_work_dir=1
  [[ -z $isolated_net_pid ]] || terminate "$isolated_net_pid" 20
  [[ -z $decompress_pid ]] || terminate "$decompress_pid" 20
  for pid in ${bridge_pids[@]+"${bridge_pids[@]}"}; do
    terminate "$pid" 20
  done
  if declare -F qemu_network_stop >/dev/null && ! qemu_network_stop; then
    ((status != 0)) || status=1
  fi
  if ((keep_work_dir)); then
    echo "[qemu-gpu] Could not confirm QEMU stopped. Keeping $work_dir" >&2
    ((status != 0)) || status=1
  else
    case $work_dir in /private/tmp/omarchy-qemu-gpu.??????) rm -rf "$work_dir" ;; esac
  fi
  exit "$status"
}
trap cleanup EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

# The Dock names a process without an app bundle after its resolved file, so
# QEMU starts from a bundle named after the product whose executable links to
# the signed binary. The binary keeps its path, so the bridges still recognise
# it. A name that cannot be a file name starts QEMU under the binary's own name.
make_product_app() { # app
  local plist="$1/Contents/Info.plist"
  mkdir -p "$1/Contents/MacOS" &&
    ln -s "$qemu_bin" "$1/Contents/MacOS/$product_name" &&
    /usr/bin/plutil -create xml1 "$plist" &&
    /usr/bin/plutil -insert CFBundleExecutable -string "$product_name" "$plist" &&
    /usr/bin/plutil -insert CFBundleName -string "$product_name" "$plist" &&
    /usr/bin/plutil -insert CFBundleDisplayName -string "$product_name" "$plist" &&
    /usr/bin/plutil -insert CFBundlePackageType -string APPL "$plist"
}
qemu_exec=$qemu_bin
case $product_name in
  "${qemu_bin##*/}" | */* | . | ..) ;;
  *)
    product_app="$work_dir/product/$product_name.app"
    if (($(printf '%s' "$product_name" | wc -c) <= 251)) && make_product_app "$product_app" 2>/dev/null; then
      qemu_exec="$product_app/Contents/MacOS/$product_name"
    fi
    ;;
esac

socket_dir="/tmp/${work_dir##*/}"

if [[ $storage_mode == ephemeral ]]; then
  # A disposable disk lives in the run directory and is deleted with it.
  shared_factory=$factory_cache
  factory_cache="$work_dir/factory"
  mkdir -m 700 "$factory_cache"
  factory_disk="$factory_cache/$factory_identity.img"
  working_disk="$work_dir/disk.img"
  working_vars="$work_dir/efi-vars.fd"
  new_disk "$working_disk"
  new_vars "$working_vars"
else
  if [[ ! -f $disk ]]; then
    new_disk "$disk.partial"
    new_vars "$vars"
    mv -f "$disk.partial" "$disk"
    printf '{"format":1,"kind":"upstream-shell-vm","factory":"%s","created":"%s"}\n' \
      "$factory_identity" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" >"$metadata"
  fi
  [[ -f $vars ]] || new_vars "$vars"
  working_disk=$disk
  working_vars=$vars
fi

# A VM from an earlier direct-boot version of the app (a bare ext4 root in
# disks/) is never booted. It is attached read-only so the guest's
# try-omarchy-import-previous can copy the user's files into this VM; deleting
# the disks folder detaches it.
previous_disk=''
if ((!lockdown_mode)) && [[ $storage_mode == persistent && -d $state_root/disks && ! -L $state_root/disks ]]; then
  for candidate in "$state_root/disks/current/rootfs.ext4" "$state_root"/disks/*/rootfs.ext4; do
    [[ -f $candidate && ! -L $candidate && ! -L ${candidate%/*} ]] || continue
    previous_disk=$candidate
    break
  done
fi

# Growing the disk file is enough: the guest grows its root partition and
# btrfs to fill the disk at boot (try-omarchy-grow-root.service).
if [[ -n $disk_capacity_gib ]]; then
  wanted=$((disk_capacity_gib * 1073741824))
  current=$(/usr/bin/stat -f %z "$working_disk")
  # Disks never shrink; a setting below the current size keeps the disk as is.
  if ((wanted > current && !dry_run)); then
    # dd with count=0 sets the length at the seek offset: a sparse extension.
    /bin/dd if=/dev/null of="$working_disk" bs=1 count=0 seek="$wanted" 2>/dev/null || fail "could not grow the VM disk"
  fi
fi

QEMU_SELECTED_STORAGE_MODE=$storage_mode
QEMU_NETWORK_STATE_ROOT=$state_root

if [[ -n $package_to_install ]]; then
  mkdir "$work_dir/packages"
  cp "$package_to_install" "$work_dir/packages/"
fi

qmp_socket="$socket_dir/qmp.sock"
audio_socket="$socket_dir/audio.sock"
clipboard_socket="$socket_dir/clipboard.sock"
authentication_socket="$socket_dir/authentication.sock"
fido_socket="$socket_dir/fido.sock"
camera_socket="$socket_dir/camera.sock"
battery_socket="$socket_dir/battery.sock"
timezone_socket="$socket_dir/timezone.sock"
display_socket="$socket_dir/display.sock"
settings_socket="$socket_dir/settings.sock"
guest_socket="$socket_dir/guest.sock"
stay_awake_socket="$socket_dir/stay-awake.sock"
audio_routes="$socket_dir/audio-routes"
mkdir -m 700 "$work_dir/audio-routes"

console_log="$vm_dir/console.log"
[[ $storage_mode == persistent ]] || console_log="$work_dir/console.log"
((dry_run)) || [[ ! -f $console_log ]] || mv -f "$console_log" "$console_log.1"

isolated_net_dir="$work_dir/net"
isolated_net_socket="$isolated_net_dir/isolated-net.sock"
network_dir_identity=''
if ((lockdown_mode)); then
  network_mac='52:54:00:12:34:56'
  if [[ $lockdown_network == isolated ]]; then
    mkdir -m 700 "$isolated_net_dir"
    qemu_netdev="stream,id=omarchy-net,server=off,addr.type=unix,addr.path=$isolated_net_socket"
  fi
else
  network_mac=$(qemu_network_mac) || fail "cannot prepare the VM network identity"
  if [[ $QEMU_NETWORK_MODE == bridged ]]; then
    if ((dry_run)); then
      qemu_netdev='stream,id=omarchy-net,server=off,addr.type=unix,addr.path=/private/tmp/bridge-dry-run/network.sock'
    else
      qemu_network_start "$resources_dir" "$work_dir"
      network_dir_identity=$(/usr/bin/stat -f '%d:%i' "$QEMU_NETWORK_DIRECTORY" 2>/dev/null || true)
      [[ $network_dir_identity =~ ^[0-9]+:[0-9]+$ ]] || fail "the networking session directory is unavailable"
      qemu_netdev=$QEMU_NETWORK_NETDEV
    fi
  fi
fi

host_audio_frequency() { # direction sdl-device-name
  local rate
  rate=$("$native_bridge" --host-audio-frequency "$1" "$2" 2>/dev/null) || return 1
  [[ $rate =~ ^[1-9][0-9]{3,5}$ ]] || return 1
  printf '%s\n' "$rate"
}
if ((!lockdown_mode)); then
  audio_output_frequency=$(host_audio_frequency output "${OMARCHY_SDL_OUTPUT_DEVICE_NAME:-}") || audio_output_frequency=48000
  audio_input_frequency=$(host_audio_frequency input "${OMARCHY_SDL_INPUT_DEVICE_NAME:-}") || audio_input_frequency=48000
fi

qemu_args=(
  -name "guest=${product_name//,/,,}"
  -machine "$qemu_machine"
  "${qemu_accel[@]}"
  -cpu 'host,pmu=off'
  -smp "$vcpu_count,sockets=1,cores=$vcpu_count,threads=1"
  -m "${memory_mib}M"
  -nodefaults
  # edk2 reads splash-time only with menu=on; 0 skips its 5 s boot-manager wait.
  -boot 'menu=on,splash-time=0'
  -action 'reboot=reset,shutdown=poweroff'
  -drive "if=pflash,format=raw,readonly=on,file=${firmware_code//,/,,}"
  -drive "if=pflash,format=raw,file=${working_vars//,/,,}"
  -smbios "type=11,value=$(credential tryomarchy.host "$host_options")"
  -serial none
  -monitor none
  -qmp "unix:$qmp_socket,server=on,wait=off"
  -drive "if=none,id=omarchy-root,file=${working_disk//,/,,},format=raw,media=disk,cache=writeback"
  -object 'iothread,id=omarchy-blk-io,poll-max-ns=32768'
  -device 'virtio-blk-pci,drive=omarchy-root,serial=omarchy-root,bootindex=0,iothread=omarchy-blk-io,num-queues=4'
  -device "virtio-gpu-gl-pci,id=omarchy-gpu,max_outputs=$display_count,xres=$gpu_xres,yres=$gpu_yres,${gpu_video}romfile="
  -display "cocoa,gl=on,show-cursor=on,zoom-to-fit=on,full-screen=$full_screen,full-grab=on,immersive=$immersive,swap-opt-cmd=off$cocoa_host_keys$cocoa_media_keys$cocoa_release_key"
  -device 'virtio-keyboard-pci,romfile='
  -device 'virtio-tablet-pci,romfile='
  -device 'virtio-pinch-pci,romfile='
  -device 'qemu-xhci,id=omarchy-usb,streams=off'
  -device 'usb-kbd,bus=omarchy-usb.0,id=omarchy-boot-keyboard'
  -object 'rng-random,id=omarchy-rng,filename=/dev/urandom'
  -device 'virtio-rng-pci,rng=omarchy-rng'
  -device virtio-balloon-pci,free-page-reporting=on
  -device 'virtio-serial-pci,id=omarchy-serial'
  -chardev "file,id=omarchy-hvc0,path=${console_log//,/,,}"
  -device 'virtconsole,bus=omarchy-serial.0,nr=0,chardev=omarchy-hvc0'
  -chardev "socket,id=omarchy-display-layout,path=$display_socket,server=on,wait=off"
  -device 'virtserialport,bus=omarchy-serial.0,nr=9,chardev=omarchy-display-layout,name=dev.tryomarchy.display'
)
if ((lockdown_mode)) && [[ $lockdown_network == offline ]]; then
  qemu_args+=(-nic none)
else
  qemu_args+=(
    -netdev "$qemu_netdev"
    -device "virtio-net-pci,id=omarchy-nic,netdev=omarchy-net,mac=$network_mac,romfile="
  )
fi
if ((!lockdown_mode)); then
  qemu_args+=(
    -audiodev "sdl,id=omarchy-audio,timer-period=1000,out.buffer-count=8,out.frequency=$audio_output_frequency,in.frequency=$audio_input_frequency"
    -device 'intel-hda,id=omarchy-hda,romfile='
    -device 'hda-micro,bus=omarchy-hda.0,audiodev=omarchy-audio'
    -chardev "socket,id=omarchy-audio-bridge,path=$audio_socket,server=on,wait=off"
    -device 'virtserialport,bus=omarchy-serial.0,nr=1,chardev=omarchy-audio-bridge,name=dev.tryomarchy.audio'
    -chardev "socket,id=omarchy-clipboard-bridge,path=$clipboard_socket,server=on,wait=off"
    -device 'virtserialport,bus=omarchy-serial.0,nr=2,chardev=omarchy-clipboard-bridge,name=dev.tryomarchy.clipboard'
    -chardev "socket,id=omarchy-authentication-bridge,path=$authentication_socket,server=on,wait=off"
    -device 'virtserialport,bus=omarchy-serial.0,nr=3,chardev=omarchy-authentication-bridge,name=dev.tryomarchy.authentication'
    -chardev "socket,id=omarchy-camera-bridge,path=$camera_socket,server=on,wait=off"
    -device 'virtserialport,bus=omarchy-serial.0,nr=4,chardev=omarchy-camera-bridge,name=dev.tryomarchy.camera'
    -chardev "socket,id=omarchy-guest-status,path=$guest_socket,server=on,wait=off"
    -device 'virtserialport,bus=omarchy-serial.0,nr=5,chardev=omarchy-guest-status,name=dev.tryomarchy.guest'
    -chardev "socket,id=omarchy-battery-bridge,path=$battery_socket,server=on,wait=off"
    -device 'virtserialport,bus=omarchy-serial.0,nr=7,chardev=omarchy-battery-bridge,name=dev.tryomarchy.battery'
    -chardev "socket,id=omarchy-timezone-bridge,path=$timezone_socket,server=on,wait=off"
    -device 'virtserialport,bus=omarchy-serial.0,nr=8,chardev=omarchy-timezone-bridge,name=dev.tryomarchy.timezone'
  )
fi
# The guest reports its display layout on dev.tryomarchy.display, and QEMU's
# Cocoa display reads it to place the pointer (docs/multi-display.md).
export TRYOMARCHY_DISPLAY_SOCKET=$display_socket
if bridge_enabled settings; then
  qemu_args+=(
    -chardev "socket,id=omarchy-settings-bridge,path=$settings_socket,server=on,wait=off"
    -device 'virtserialport,bus=omarchy-serial.0,nr=6,chardev=omarchy-settings-bridge,name=dev.tryomarchy.settings'
  )
fi
if bridge_enabled stay-awake; then
  qemu_args+=(
    -chardev "socket,id=omarchy-stay-awake,path=$stay_awake_socket,server=on,wait=off"
    -device 'virtserialport,bus=omarchy-serial.0,nr=10,chardev=omarchy-stay-awake,name=dev.tryomarchy.awake'
  )
fi

if [[ -n $package_to_install ]]; then
  qemu_args+=(
    -smbios "type=11,value=$(credential tryomarchy.package "${package_to_install##*/}")"
    -fsdev "local,id=omarchy-packages,path=$work_dir/packages,security_model=none,readonly=on"
    -device 'virtio-9p-pci,fsdev=omarchy-packages,mount_tag=tryomarchy-packages,romfile='
  )
fi
if [[ -n $previous_disk ]]; then
  qemu_args+=(
    -drive "if=none,id=omarchy-previous,file=${previous_disk//,/,,},format=raw,media=disk,readonly=on"
    -device 'virtio-blk-pci,drive=omarchy-previous,serial=omarchy-previous'
  )
fi
if [[ -n $shared_folder ]]; then
  virtio_fs_queues=$((vcpu_count < 16 ? vcpu_count : 16))
  # Expose virtio-fs for current guests and keep virtio-9p so older guest
  # packages still mount /mnt/mac before upgrading.
  qemu_args+=(
    -device "virtio-fs-pci,tag=mac,path=$shared_folder,guest-owner-uid=1000,guest-owner-gid=1000,num-request-queues=$virtio_fs_queues,romfile="
    -fsdev "local,id=omarchy-share,path=$shared_folder,security_model=none,multidevs=remap,guest_owner_uid=1000,guest_owner_gid=1000"
    -device 'virtio-9p-pci,fsdev=omarchy-share,mount_tag=mac,romfile='
  )
fi
if [[ -n $fido_device ]]; then
  qemu_args+=(
    -chardev "socket,id=omarchy-fido-bridge,path=$fido_socket,server=on,wait=off"
    -device 'virtserialport,bus=omarchy-serial.0,nr=11,chardev=omarchy-fido-bridge,name=dev.tryomarchy.fido.v2'
  )
fi
if [[ -n $usb_host_properties ]]; then
  qemu_args+=(
    -device "usb-host,bus=omarchy-usb.0,id=omarchy-usb-host,$usb_host_properties"
  )
fi
if [[ -n $hvf_trace_log ]]; then
  qemu_args+=(-trace hvf_vm_map -trace hvf_vm_unmap -trace hvf_vm_protect -D "$hvf_trace_log")
fi
# QEMU holds the persistent VM's lock for as long as it runs.
[[ $storage_mode == ephemeral ]] || qemu_args+=(-add-fd 'fd=9,set=77,opaque=omarchy-persistent-lock')

unset SDL_AUDIO_DEVICE_NAME
if ((lockdown_mode)); then
  unset OMARCHY_SDL_AUDIO_CONTROL_DIRECTORY OMARCHY_SDL_OUTPUT_DEVICE_NAME OMARCHY_SDL_INPUT_DEVICE_NAME
  sb_vm_dir=$vm_dir
  [[ $storage_mode == persistent ]] || sb_vm_dir=$work_dir
  sb_firmware="$(cd "$(dirname "$firmware_code")" && pwd -P)/$(basename "$firmware_code")"
  sb_qemu_exec="$(cd "$(dirname "$qemu_exec")" && pwd -P)/$(basename "$qemu_exec")"
  sb_allow_net=0
  [[ $lockdown_network == isolated ]] && sb_allow_net=1
  qemu_launch_cmd=(
    "$sandbox_exec_bin"
    -f "$qemu_sandbox_profile"
    -D "QEMU_BIN=$qemu_lockdown_bin"
    -D "QEMU_EXEC=$sb_qemu_exec"
    -D "APP_BUNDLE=$app_bundle"
    -D "RUNTIME_DIR=$resources_dir/runtime"
    -D "FIRMWARE_PATH=$sb_firmware"
    -D "VM_DIR=$sb_vm_dir"
    -D "WORK_DIR=$work_dir"
    -D "QMP_SOCKET=$work_dir/qmp.sock"
    -D "DISPLAY_SOCKET=$work_dir/display.sock"
    -D "ALLOW_ISOLATED_NET=$sb_allow_net"
    -D "ISOLATED_NET_SOCKET=$isolated_net_socket"
    --
    "$qemu_exec"
    "${qemu_args[@]}"
  )
else
  export OMARCHY_SDL_AUDIO_CONTROL_DIRECTORY="$audio_routes"
  qemu_launch_cmd=("$qemu_exec" "${qemu_args[@]}")
fi

if ((dry_run)); then
  printf '[qemu-gpu] dry-run command:' >&2
  printf ' %q' "${qemu_launch_cmd[@]}" >&2
  printf '\n[qemu-gpu] host settings: %s\n' "$host_options" >&2
  printf '[qemu-gpu] Caps Lock input: %s\n' "${TRYOMARCHY_CAPS_LOCK:-caps-lock}" >&2
  printf '[qemu-gpu] Product icon: %s\n' "${TRYOMARCHY_PRODUCT_ICON:-none}" >&2
  if ((lockdown_mode)); then
    printf '[qemu-gpu] lockdown: %s\n' "$lockdown_network" >&2
  fi
  exit 0
fi

if [[ $storage_mode == persistent ]]; then
  echo "[qemu-gpu] Starting the persistent Omarchy VM with $vcpu_count vCPUs and $memory_mib MiB RAM." >&2
  echo "[qemu-gpu] User data: $vm_dir" >&2
else
  echo "[qemu-gpu] Starting a disposable Omarchy VM with $vcpu_count vCPUs and $memory_mib MiB RAM." >&2
fi
((lockdown_mode)) && echo "[qemu-gpu] Lockdown Mode: $lockdown_network (sandboxed QEMU, zero host integrations)" >&2
echo "[qemu-gpu] Port forwarding: $port_forwarding_summary" >&2
[[ -z $shared_folder ]] || echo "[qemu-gpu] Shared folder: $shared_folder (guest ~/$shared_folder_name)" >&2
[[ -z $previous_disk ]] || echo "[qemu-gpu] Previous VM attached read-only: $previous_disk" >&2
echo '[qemu-gpu] Launch phase: starting' >&2

if ((lockdown_mode)) && [[ $lockdown_network == isolated ]]; then
  (
    cd "$isolated_net_dir"
    exec /usr/bin/env -i PATH=/usr/bin:/bin \
      "$sandbox_exec_bin" -f "$isolated_net_sandbox_profile" \
      -D "HELPER_BIN=$isolated_net_bin" \
      -D "RUNTIME_DIR=$resources_dir/runtime" \
      -D "NET_DIR=$isolated_net_dir" \
      -- "$isolated_net_bin" --socket "$isolated_net_socket" --parent-pid "$$" 9>&-
  ) &
  isolated_net_pid=$!
  for ((attempt = 0; attempt < 100; attempt++)); do
    [[ -S $isolated_net_socket ]] && break
    kill -0 "$isolated_net_pid" 2>/dev/null || fail "the isolated networking helper exited before it was ready"
    sleep 0.05
  done
  [[ -S $isolated_net_socket ]] || fail "the isolated networking helper did not become ready"
fi

if ((lockdown_mode)); then
  mkdir -m 700 "$work_dir/home" "$work_dir/tmp"
  lockdown_env=(
    /usr/bin/env -i
    PATH=/usr/bin:/bin
    "HOME=$work_dir/home"
    "CFFIXED_USER_HOME=$work_dir/home"
    "TMPDIR=$work_dir/tmp"
    "LANG=en_US.UTF-8"
    "TRYOMARCHY_DISPLAY_SOCKET=$TRYOMARCHY_DISPLAY_SOCKET"
    "TRYOMARCHY_KEYBOARD=$TRYOMARCHY_KEYBOARD"
  )
  [[ -z ${__CF_USER_TEXT_ENCODING:-} ]] || lockdown_env+=("__CF_USER_TEXT_ENCODING=$__CF_USER_TEXT_ENCODING")
  [[ -z ${TRYOMARCHY_PRODUCT_ICON:-} ]] || lockdown_env+=("TRYOMARCHY_PRODUCT_ICON=$TRYOMARCHY_PRODUCT_ICON")
  [[ -z ${TRYOMARCHY_CAPS_LOCK:-} ]] || lockdown_env+=("TRYOMARCHY_CAPS_LOCK=$TRYOMARCHY_CAPS_LOCK")
  [[ -z ${TRYOMARCHY_NOTCH:-} ]] || lockdown_env+=("TRYOMARCHY_NOTCH=$TRYOMARCHY_NOTCH")
  [[ -z ${TRYOMARCHY_DISPLAY_LAYOUT:-} ]] || lockdown_env+=("TRYOMARCHY_DISPLAY_LAYOUT=$TRYOMARCHY_DISPLAY_LAYOUT")
  (
    cd "$work_dir"
    exec "${lockdown_env[@]}" "${qemu_launch_cmd[@]}"
  ) &
else
  "${qemu_launch_cmd[@]}" &
fi
qemu_pid=$!
printf '%s\n' "$qemu_pid" >"$work_dir/.qemu.pid"

for ((attempt = 0; attempt < 200; attempt++)); do
  [[ -S $qmp_socket ]] && { ((lockdown_mode)) || [[ -S $guest_socket ]]; } &&
    { ! bridge_enabled settings || [[ -S $settings_socket ]]; } && break
  kill -0 "$qemu_pid" 2>/dev/null || fail "QEMU exited before it was ready"
  sleep 0.05
done
[[ -S $qmp_socket ]] || fail "QEMU did not create its control socket"
"$native_bridge" --wait-for-qmp "$qemu_pid" "$qmp_socket" 9>&- || fail "QEMU's QMP monitor did not become ready"
echo "[qemu-gpu] Ready. QMP: $qmp_socket" >&2

# --- host bridges ------------------------------------------------------------------
# Audio is the guest's sound transport: QEMU without it is a failed session.
# The others are conveniences; each restarts up to five times, then only its
# feature stays unavailable for the rest of the session.
# Lockdown Mode runs zero host bridges.
status_file="$vm_dir/guest-status.json"
[[ $storage_mode == persistent ]] || status_file="$work_dir/guest-status.json"
bridge_names=()
if ((!lockdown_mode)); then
  bridge_names=(audio)
  for bridge in clipboard authentication camera battery timezone stay-awake; do
    bridge_enabled "$bridge" && bridge_names+=("$bridge")
  done
  bridge_names+=(guest-status)
  [[ -z $fido_device ]] || bridge_names+=(fido)
  [[ $QEMU_NETWORK_MODE != bridged ]] || bridge_names+=(network-link)
fi
bridge_restarts=()
for _ in ${bridge_names[@]+"${bridge_names[@]}"}; do bridge_restarts+=(0); done
start_bridge() { # index
  case ${bridge_names[$1]} in
    audio) "$native_bridge" --bridge-native-audio "$qemu_pid" "$audio_socket" "$audio_routes" 9>&- & ;;
    clipboard) "$native_bridge" --bridge-native-clipboard "$qemu_pid" "$clipboard_socket" 9>&- & ;;
    authentication) "$native_bridge" --bridge-native-authentication "$qemu_pid" "$authentication_socket" 9>&- & ;;
    camera) "$native_bridge" --bridge-native-camera "$qemu_pid" "$camera_socket" 9>&- & ;;
    fido) "$native_bridge" --bridge-native-fido "$qemu_pid" "$fido_socket" "$fido_device" 9>&- & ;;
    battery) "$native_bridge" --bridge-native-battery "$qemu_pid" "$battery_socket" 9>&- & ;;
    timezone) "$native_bridge" --bridge-native-timezone "$qemu_pid" "$timezone_socket" 9>&- & ;;
    guest-status) "$native_bridge" --bridge-guest-status "$qemu_pid" "$guest_socket" "$status_file" 9>&- & ;;
    stay-awake) "$native_bridge" --bridge-stay-awake "$qemu_pid" "$stay_awake_socket" 9>&- & ;;
    network-link) "$native_bridge" --bridge-network-link "$qemu_pid" "$qmp_socket" "$QEMU_NETWORK_DIRECTORY/link-state" 9>&- & ;;
  esac
  bridge_pids[$1]=$!
}
for index in "${!bridge_names[@]}"; do
  start_bridge "$index"
done

# Wait in the background so bash interrupts `wait` immediately on HUP/INT/TERM.
wait_for_session_event() { # args...
  local status=0
  "$native_bridge" --wait-for-session-event "$@" 9>&- &
  waiter_pid=$!
  wait "$waiter_pid" || status=$?
  waiter_pid=''
  return "$status"
}

wait_for_child_exit() {
  local wait_status=0 attempt
  is_running "$1" || return 0
  wait_for_session_event --timeout-ms 2000 "$1" || wait_status=$?
  if ((wait_status != 0 && wait_status != 2)); then
    for ((attempt = 0; attempt < 40; attempt++)); do
      is_running "$1" || break
      sleep 0.05
    done
  fi
}

last_wait_was_event=0
polls_before_retry=0
while is_running "$qemu_pid"; do
  if [[ -n $isolated_net_pid ]] && ! is_running "$isolated_net_pid"; then
    # QEMU closes its stream socket before finishing its own shutdown.
    for ((attempt = 0; attempt < 40; attempt++)); do
      is_running "$qemu_pid" || break 2
      sleep 0.05
    done
    fail "the isolated networking helper stopped while Omarchy was running"
  fi
  if [[ $QEMU_NETWORK_MODE == bridged ]]; then
    if [[ -f $QEMU_NETWORK_DIRECTORY/failed ]]; then
      cat "$QEMU_NETWORK_DIRECTORY/log" >&2
      fail "the network helper stopped while Omarchy was running"
    fi
    [[ -d $QEMU_NETWORK_DIRECTORY && ! -f $QEMU_NETWORK_DIRECTORY/done &&
      $(/usr/bin/stat -f '%d:%i' "$QEMU_NETWORK_DIRECTORY" 2>/dev/null || true) == "$network_dir_identity" ]] ||
      fail "the networking session ended while Omarchy was running"
  fi
  watch_pids=("$qemu_pid")
  [[ -z $isolated_net_pid ]] || watch_pids+=("$isolated_net_pid")
  bridge_changed=0
  for index in "${!bridge_names[@]}"; do
    pid=${bridge_pids[$index]}
    [[ $pid =~ ^[0-9]+$ ]] || continue
    bridge_state=$(child_state "$pid")
    if [[ $bridge_state == live || $bridge_state == unknown ]]; then
      watch_pids+=("$pid")
      continue
    fi
    bridge_changed=1
    if wait "$pid"; then bridge_status=0; else bridge_status=$?; fi
    bridge_pids[$index]=""
    name=${bridge_names[$index]}
    # QEMU closes its channels before it finishes exiting.
    wait_for_child_exit "$qemu_pid"
    is_running "$qemu_pid" || break 2
    [[ $name != audio ]] || fail "the native audio bridge exited while QEMU was running (status $bridge_status)"
    if ((bridge_restarts[index] < 5)); then
      bridge_restarts[index]=$((bridge_restarts[index] + 1))
      echo "[qemu-gpu] $name bridge exited (status $bridge_status); restarting (${bridge_restarts[index]}/5)" >&2
      start_bridge "$index"
    else
      echo "[qemu-gpu] the $name bridge is unavailable for the rest of this session" >&2
    fi
  done
  if ((bridge_changed)); then
    last_wait_was_event=0
    continue
  fi
  if ((polls_before_retry > 0)); then
    polls_before_retry=$((polls_before_retry - 1))
    sleep 0.1
    continue
  fi
  ((last_wait_was_event)) && sleep 0.1
  wait_args=()
  if [[ $QEMU_NETWORK_MODE == bridged ]]; then
    wait_args+=(--network-dir "$QEMU_NETWORK_DIRECTORY" --network-dir-id "$network_dir_identity")
  fi
  wait_status=0
  wait_for_session_event ${wait_args[@]+"${wait_args[@]}"} "${watch_pids[@]}" || wait_status=$?
  if ((wait_status == 3)); then
    if [[ -f $QEMU_NETWORK_DIRECTORY/failed ]]; then
      cat "$QEMU_NETWORK_DIRECTORY/log" >&2
      fail "the network helper stopped while Omarchy was running"
    fi
    fail "the networking session ended while Omarchy was running"
  elif ((wait_status == 0)); then
    last_wait_was_event=1
  else
    last_wait_was_event=0
    polls_before_retry=20
  fi
done

if wait "$qemu_pid"; then qemu_status=0; else qemu_status=$?; fi
qemu_pid=""
# Let the audio bridge drain after QEMU closes its channel.
if [[ ${bridge_pids[0]:-} =~ ^[0-9]+$ ]]; then
  wait_for_child_exit "${bridge_pids[0]}"
fi
exit "$qemu_status"
