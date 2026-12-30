#!/bin/bash
#
# End-to-end upgrade test on an Apple Silicon Mac: creates and provisions a
# disposable VM with an earlier published release (its real app and factory
# image), writes user files, shuts it down, and boots that exact VM folder
# under this tree's built app to check that user data, settings, the offline
# try-omarchy package upgrade, VirGL rendering and every Mac bridge survive.
#
#   tests/e2e/upgrade.sh [--from TAG] [--from-app APP --from-factory FILE]
#                        [--app APP] [--package FILE] [--out DIR] [--keep]
#                        [--omarchy-update]
#
# --from TAG          published release tag to upgrade from (default: latest)
# --from-app APP      already-extracted previous release app (skip download)
# --from-factory FILE compressed factory image (.img.zst) for --from-app
# --app APP           new app to upgrade into (default dist/app.noindex/Try Omarchy.app)
# --package FILE      offer this try-omarchy package instead of the new app's
# --out DIR           results, screenshots and logs (default .build/e2e/upgrade-<time>)
# --keep              keep the disposable VM folder afterwards
# --omarchy-update    also run a full `pacman -Syu` upgrade inside the upgraded VM

set -euo pipefail

fail() {
  echo "e2e-upgrade: $*" >&2
  exit 1
}

repo=$(cd "$(dirname "$0")/../.." && pwd -P)
from_tag=""
from_app=""
from_factory=""
new_app="$repo/dist/app.noindex/Try Omarchy.app"
package=""
out=""
keep=0
check_omarchy_update=0

while (($#)); do
  case $1 in
    --from) from_tag=${2:?}; shift 2 ;;
    --from-app) from_app=${2:?}; shift 2 ;;
    --from-factory) from_factory=${2:?}; shift 2 ;;
    --app) new_app=${2:?}; shift 2 ;;
    --package) package=$(cd "$(dirname "${2:?}")" && pwd -P)/$(basename "$2"); shift 2 ;;
    --out) out=${2:?}; shift 2 ;;
    --keep) keep=1; shift ;;
    --omarchy-update) check_omarchy_update=1; shift ;;
    -h | --help) sed -n '2,21p' "$0"; exit 0 ;;
    *) fail "unknown option: $1" ;;
  esac
done

[[ $(uname -s) == Darwin && $(uname -m) == arm64 ]] || fail "runs on an Apple Silicon Mac"
[[ -d $new_app ]] || fail "no built app at $new_app (run make app)"
new_app=$(cd "$new_app" && pwd -P)
new_helper="$new_app/Contents/MacOS/omarchy-vm-helper"
[[ -x $new_helper ]] || fail "new app has no helper: $new_helper"
command -v docker >/dev/null && docker info >/dev/null 2>&1 ||
  fail "Docker must be running (the disk is prepared in the guest builder image)"
docker image inspect try-omarchy-guest-builder >/dev/null 2>&1 ||
  docker build --quiet --platform linux/arm64 -f "$repo/guest/factory/Containerfile" -t try-omarchy-guest-builder "$repo" >/dev/null

release_cache="$repo/.build/downloads/releases"
factory_cache="$release_cache/shell-factory"
mkdir -p "$release_cache" "$factory_cache"

if [[ -n $from_app || -n $from_factory ]]; then
  [[ -d $from_app && -f $from_factory ]] || fail "--from-app and --from-factory must both point to existing paths"
  from_app=$(cd "$from_app" && pwd -P)
  from_factory=$(cd "$(dirname "$from_factory")" && pwd -P)/$(basename "$from_factory")
  [[ -n $from_tag ]] || from_tag=$(/usr/libexec/PlistBuddy -c 'Print TryOmarchyBuildDescribe' "$from_app/Contents/Info.plist" 2>/dev/null || echo "custom")
else
  fetch_args=(--with-app --output "$release_cache" --print-json)
  [[ -z $from_tag ]] || fetch_args+=(--tag "$from_tag")
  meta=$(/usr/bin/python3 "$repo/scripts/fetch-release-factory.py" "${fetch_args[@]}")
  from_tag=$(/usr/bin/python3 -c 'import json,sys; print(json.loads(sys.stdin.read())["tag"])' <<<"$meta")
  from_app=$(/usr/bin/python3 -c 'import json,sys; print(json.loads(sys.stdin.read())["app_path"])' <<<"$meta")
  from_factory=$(/usr/bin/python3 -c 'import json,sys; print(json.loads(sys.stdin.read())["compressed_path"])' <<<"$meta")
fi

old_launcher="$from_app/Contents/Resources/scripts/run-qemu-gpu.sh"
[[ -x $old_launcher ]] || fail "previous release app has no launcher: $old_launcher"

bundled_pkg_version() {
  local pkg_file=$1
  local base=${pkg_file##*/try-omarchy-}
  echo "${base%-*.pkg.tar.zst}"
}

if [[ -n $package ]]; then
  [[ -f $package ]] || fail "package not found: $package"
  new_pkg_file=$package
else
  new_pkg_file=""
  for candidate in "$new_app"/Contents/Resources/guest-packages/try-omarchy-*.pkg.tar.zst; do
    [[ -f $candidate ]] && new_pkg_file=$candidate
  done
  [[ -n $new_pkg_file ]] || fail "new app bundles no try-omarchy package"
fi
new_pkg_version=$(bundled_pkg_version "$new_pkg_file")

stamp=$(date +%Y%m%d-%H%M%S)
[[ -n $out ]] || out="$repo/.build/e2e/upgrade-$stamp"
mkdir -p "$out/screens"
out=$(cd "$out" && pwd -P)
work="$repo/.build/e2e/vm-upgrade-$stamp"
mkdir -p "$work"
work=$(cd "$work" && pwd -P)
state="$work/state"
share="$work/share"
inject="$work/inject"
mkdir -p "$share" "$inject/ci" "$inject/ci-run"
results="$out/results.txt"
: >"$results"
t0=$SECONDS
user=omarchy-ci

log() { printf '\n==> [%4ds] %s\n' "$((SECONDS - t0))" "$*"; }
record() { tee -a "$results"; }
pass() { echo "ok   $*" | record; }
miss() { echo "FAIL $*" | record; }

launcher_pid=""
cleanup() {
  local status=$?
  set +e
  exec 7>&- 2>/dev/null
  if [[ -n $launcher_pid ]] && kill -0 "$launcher_pid" 2>/dev/null; then
    guest systemctl poweroff >/dev/null 2>&1
    for _ in $(seq 1 60); do kill -0 "$launcher_pid" 2>/dev/null || break; sleep 1; done
    kill "$launcher_pid" 2>/dev/null
    wait "$launcher_pid" 2>/dev/null
  fi
  if ((keep)); then echo "e2e-upgrade: VM kept in $work"; else rm -rf "$work"; fi
  exit "$status"
}
trap cleanup EXIT

ssh-keygen -q -t ed25519 -N '' -C omarchy-e2e-upgrade -f "$work/ssh-key"
cp "$work/ssh-key.pub" "$inject/authorized_keys"
port=$(/usr/bin/python3 -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])')
password="e2e-$(head -c 6 /dev/urandom | od -An -tx1 | tr -d ' \n')"
marker="upgrade-marker-$(head -c 6 /dev/urandom | od -An -tx1 | tr -d ' \n')"
share_token="from-the-mac-$(head -c 4 /dev/urandom | od -An -tx1 | tr -d ' \n')"
printf 'CI_USER=%s\nCI_PASSWORD=%s\n' "$user" "$password" >"$inject/ci-run/answers"
cp "$repo"/guest/tests/desktop/provision-seeded.sh "$repo"/guest/tests/desktop/system-checks.sh \
  "$repo"/guest/tests/desktop/session-checks.sh "$repo"/tests/e2e/vm-checks.sh \
  "$repo"/guest/package/tests/virgl-smoke.c "$repo"/tests/e2e/hypr-state.sh "$inject/ci/"
: >"$inject/ci/container-expected"
printf '%s' "$share_token" >"$share/e2e-from-mac.txt"
mac_zone=$(readlink /etc/localtime | sed 's|.*/zoneinfo/||')

ssh_options=(-i "$work/ssh-key" -p "$port" -o IdentitiesOnly=yes -o StrictHostKeyChecking=no
  -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -o ConnectTimeout=5 -o BatchMode=yes)
guest() { ssh "${ssh_options[@]}" root@127.0.0.1 "$@"; }

common_env=(
  OMARCHY_QEMU_GPU_STATE_ROOT="$state"
  OMARCHY_QEMU_GPU_FACTORY_CACHE="$factory_cache"
  OMARCHY_QEMU_GPU_PORT_FORWARDS="tcp:$port:22"
  OMARCHY_QEMU_GPU_SHARED_FOLDER="$share"
  OMARCHY_QEMU_GPU_IMMERSIVE=0
)
for setting in OMARCHY_QEMU_GPU_MEMORY_MIB OMARCHY_QEMU_GPU_CPUS OMARCHY_QEMU_GPU_VIDEO; do
  [[ -z ${!setting:-} ]] || common_env+=("$setting=${!setting}")
done

wait_for_ssh() {
  local deadline=$((SECONDS + $1))
  until guest true 2>/dev/null; do
    kill -0 "$launcher_pid" 2>/dev/null || return 1
    ((SECONDS < deadline)) || return 1
    sleep 2
  done
}

desktop_drawing() {
  local rejected
  rejected=$(grep -acE 'context error reported [0-9]+ "(Hyprland|Xwayland|quickshell)"' "$1" || true)
  ((rejected == 0)) && pass "VirGL accepts every command from Hyprland, Xwayland and the shell" ||
    miss "VirGL rejected $rejected command buffers from Hyprland, Xwayland or the shell: $(grep -a -m1 'failed to dispatch' "$1")"
}

# --- Stage 1: create and provision a VM with the previous release ----------------------
log "Creating baseline VM with $from_tag ($from_app)"
env "${common_env[@]}" OMARCHY_QEMU_GPU_FACTORY_IMAGE="$from_factory" OMARCHY_QEMU_GPU_DRY_RUN=1 \
  "$old_launcher" >"$out/create-old.log" 2>&1 || {
  tail -20 "$out/create-old.log"
  fail "previous release launcher could not create the VM"
}
disk="$state/shell/disk.img"
[[ -f $disk ]] || fail "previous release launcher made no disk"

log "Preparing baseline VM first boot"
docker run --rm --privileged --platform linux/arm64 --entrypoint /bin/bash \
  -v "$state/shell:/vm" -v "$inject:/inject:ro" -v "$repo/tests/e2e:/e2e:ro" \
  try-omarchy-guest-builder /e2e/prepare-disk.sh /vm/disk.img /inject

log "Booting baseline VM under $from_tag"
boot_start=$SECONDS
env "${common_env[@]}" OMARCHY_QEMU_GPU_FACTORY_IMAGE="$from_factory" \
  "$old_launcher" >"$out/launch-old.log" 2>&1 &
launcher_pid=$!
wait_for_ssh 600 || { tail -30 "$out/launch-old.log"; fail "no SSH within 10 minutes on baseline boot"; }
guest systemctl is-system-running --wait >/dev/null 2>&1 || true
pass "baseline $from_tag VM booted and provisioned in $((SECONDS - boot_start)) s ($(guest systemctl is-system-running 2>/dev/null))"

old_pkg_version=$(guest pacman -Q try-omarchy 2>/dev/null | awk '{print $2}')
old_omarchy_version=$(guest pacman -Q omarchy-dev 2>/dev/null | awk '{print $2}' || true)
[[ -n $old_pkg_version ]] && pass "baseline VM runs try-omarchy $old_pkg_version (omarchy ${old_omarchy_version:-unknown})" ||
  fail "baseline VM has no try-omarchy package"

guest "runuser -u $user -- sh -c 'mkdir -p \"\$HOME/.config\" && printf \"%s\\n\" \"$marker\" >\"\$HOME/upgrade-marker\" && printf \"%s\\n\" \"$marker\" >\"\$HOME/.config/try-omarchy-upgrade-check\"'"
guest 'cat >/etc/sudoers.d/zz-e2e && chmod 440 /etc/sudoers.d/zz-e2e' <<<"$user ALL=(ALL) NOPASSWD: ALL"
guest journalctl -b --no-pager >"$out/journal-old.txt" 2>&1 || true

log "Shutting down baseline VM ($from_tag)"
guest systemctl poweroff >/dev/null 2>&1 || true
for _ in $(seq 1 90); do kill -0 "$launcher_pid" 2>/dev/null || break; sleep 1; done
if kill -0 "$launcher_pid" 2>/dev/null; then
  miss "baseline VM did not power off within 90 s"
  kill "$launcher_pid"
else
  pass "baseline VM powered off cleanly"
fi
wait "$launcher_pid" 2>/dev/null || true
launcher_pid=""

vm_json_before=$(/usr/bin/shasum -a 256 "$state/shell/vm.json" | awk '{print $1}')
disk_inode_before=$(/usr/bin/stat -f %i "$state/shell/disk.img")

# --- Stage 2: boot that exact VM under the new app -------------------------------------
log "Booting existing VM under new app ($new_app, offering try-omarchy $new_pkg_version)"
new_env=("${common_env[@]}")
[[ -z $package ]] || new_env+=(OMARCHY_SHELL_INSTALL_PACKAGE="$package")
run_config=$(/usr/bin/python3 -c 'import json, sys; print(json.dumps({"version": 1, "productName": "Try Omarchy", "storageRoot": sys.argv[1], "bridges": ["clipboard", "authentication", "camera", "battery", "timezone", "stay-awake"], "network": "shared"}))' "$state")

boot_start=$SECONDS
rm -f "$work/run-vm.in"
mkfifo "$work/run-vm.in"
env "${new_env[@]}" "$new_helper" --run-vm <"$work/run-vm.in" >"$out/launch-new.log.events" 2>"$out/launch-new.log" &
launcher_pid=$!
exec 7>"$work/run-vm.in"
printf '%s\n' "$run_config" >&7

wait_for_ssh 300 || { tail -30 "$out/launch-new.log"; fail "no SSH within 5 minutes on upgraded boot"; }
guest systemctl is-system-running --wait >/dev/null 2>&1 || true
pass "upgraded VM booted under new app in $((SECONDS - boot_start)) s ($(guest systemctl is-system-running 2>/dev/null))"

grep -q '"event":"ready"' "$out/launch-new.log.events" && pass "new app run mode reports the upgraded VM ready" ||
  miss "new app run mode did not report ready"
guest test -e /dev/virtio-ports/dev.tryomarchy.settings && pass "new app run mode offers the settings port" ||
  miss "new app run mode left the settings port out"

vm_json_after=$(/usr/bin/shasum -a 256 "$state/shell/vm.json" | awk '{print $1}')
disk_inode_after=$(/usr/bin/stat -f %i "$state/shell/disk.img")
if [[ $vm_json_after == "$vm_json_before" && $disk_inode_after == "$disk_inode_before" ]]; then
  pass "new app preserved the existing VM disk and vm.json"
else
  miss "existing VM disk or vm.json changed unexpectedly across upgrade"
fi

guest test -e /var/lib/omarchy/provisioning/pending && miss "first-boot setup ran again after upgrade" ||
  pass "first-boot setup did not run again after upgrade"

for path in "/home/$user/upgrade-marker" "/home/$user/.config/try-omarchy-upgrade-check"; do
  content=$(guest cat "$path" 2>/dev/null || true)
  owner=$(guest stat -c '%U' "$path" 2>/dev/null || true)
  if [[ $content == "$marker" && $owner == "$user" ]]; then
    pass "user file survived upgrade ($path)"
  else
    miss "user file $path lost or altered across upgrade (owner=${owner:-missing})"
  fi
done

installed_pkg_version=$(guest pacman -Q try-omarchy 2>/dev/null | awk '{print $2}')
install_result=$(guest jq -r .result /var/lib/try-omarchy/package-install.json 2>/dev/null || true)
order=$(guest vercmp "$new_pkg_version" "$old_pkg_version" 2>/dev/null || echo invalid)
if [[ ! $order =~ ^-?[0-9]+$ ]]; then
  miss "could not compare try-omarchy versions ($old_pkg_version -> $new_pkg_version)"
elif ((order > 0)); then
  if [[ $install_result == installed && $installed_pkg_version == "$new_pkg_version" ]]; then
    pass "offline package upgrade succeeded ($old_pkg_version -> $installed_pkg_version)"
  else
    miss "expected offline package upgrade $old_pkg_version -> $new_pkg_version, got result=${install_result:-missing} installed=${installed_pkg_version:-missing}"
  fi
  guest pacman -Qkk try-omarchy >/dev/null 2>&1 && pass "upgraded try-omarchy passes pacman -Qkk" ||
    miss "upgraded try-omarchy failed pacman -Qkk"
elif ((order == 0)); then
  if [[ $install_result == current && $installed_pkg_version == "$new_pkg_version" ]]; then
    pass "package install service recognized try-omarchy $installed_pkg_version as current"
  else
    miss "expected result=current for $new_pkg_version, got result=${install_result:-missing} installed=${installed_pkg_version:-missing}"
  fi
else
  miss "new app's try-omarchy $new_pkg_version is older than $from_tag's $old_pkg_version"
fi

# Refresh /ci-run/answers so system-checks.sh validates the offered version cleanly.
guest "cat >/ci-run/answers" <<EOF
CI_USER=$user
CI_PASSWORD=$password
CI_PACKAGE_VERSION=$old_pkg_version
CI_OFFERED_VERSION=$new_pkg_version
EOF

log "System checks on upgraded VM"
guest /ci/system-checks.sh 2>&1 | record

log "Desktop session & keybindings on upgraded VM"
uid=$(guest id -u "$user")
hypr() { guest "ls /run/user/$uid/hypr/*/.socket.sock" >/dev/null 2>&1; }
for _ in $(seq 1 90); do hypr && break; sleep 1; done
hypr && pass "desktop session started after upgrade" || miss "desktop session did not start after upgrade"

qmp=$(sed -n 's/^\[qemu-gpu\] Ready\. QMP: //p' "$out/launch-new.log" | tail -1)
press() { /usr/bin/python3 "$repo/tests/e2e/qmp-keys.py" "$qmp" "$@"; }
hypr_state() { guest "runuser -u $user -- /ci/hypr-state.sh $1" 2>/dev/null; }
eventually() {
  local deadline=$((SECONDS + $1))
  shift
  until "$@"; do
    ((SECONDS < deadline)) || return 1
    sleep 1
  done
}
if [[ -n $qmp ]] && hypr; then
  windows=$(hypr_state windows)
  more_windows() { [[ $(hypr_state windows) -gt $windows ]]; }
  same_windows() { [[ $(hypr_state windows) -eq $windows ]]; }
  press meta_l+ret
  if eventually 30 more_windows; then
    pass "Super + Return opens a terminal on upgraded VM"
    sleep 3
    guest rm -f /ci-run/keys.txt
    press --text "echo keys-$port > /ci-run/keys.txt" && press ret
    keys_typed() { [[ $(guest cat /ci-run/keys.txt 2>/dev/null) == "keys-$port" ]]; }
    eventually 15 keys_typed && pass "typing on the upgraded VM's keyboard runs" || miss "typed command did not run on upgraded VM"
    press meta_l+w
    eventually 15 same_windows && pass "Super + W closes the window on upgraded VM" || miss "Super + W did not close the window"
  else
    miss "Super + Return opened no terminal on upgraded VM"
  fi
fi

log "Mac integrations on upgraded VM"
video_accel=${OMARCHY_QEMU_GPU_VIDEO:-0}
expect_av1=0
if [[ $video_accel == 1 ]]; then
  expect_av1=$(/usr/bin/python3 -c '
import ctypes
vt = ctypes.CDLL("/System/Library/Frameworks/VideoToolbox.framework/VideoToolbox")
vt.VTIsHardwareDecodeSupported.argtypes = [ctypes.c_uint32]
vt.VTIsHardwareDecodeSupported.restype = ctypes.c_bool
print(1 if vt.VTIsHardwareDecodeSupported(0x61763031) else 0)
')
fi
guest /ci/vm-checks.sh "$user" "$mac_zone" "$share_token" "$video_accel" "$expect_av1" 2>&1 | record
[[ $(cat "$share/e2e-from-guest.txt" 2>/dev/null) == "$share_token" ]] &&
  pass "the Mac reads what the upgraded guest wrote to the share" ||
  miss "the Mac does not see the upgraded guest's file in the shared folder"

if [[ -n $qmp ]] && /usr/bin/python3 "$repo/tests/e2e/qmp-pause.py" "$qmp" 30 && notifyutil -p dev.tryomarchy.host-wake; then
  sleep 2
  behind=$(($(date +%s) - $(guest date +%s)))
  ((behind <= 1)) && pass "upgraded guest clock recovers right after a Mac wake" ||
    miss "upgraded guest clock is $behind s behind after Mac wake"
else
  miss "upgraded VM could not be paused and continued"
fi

status_file="$state/shell/guest-status.json"
reported_guest_pkg() {
  [[ -s $status_file ]] || return 1
  /usr/bin/python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print((d.get("report") or d).get("package",""))' "$status_file" 2>/dev/null
}
guest_status_matches() { [[ $(reported_guest_pkg) == "$new_pkg_version" ]]; }
if eventually 15 guest_status_matches; then
  pass "guest-status.json reports upgraded try-omarchy $(reported_guest_pkg)"
elif [[ -s $status_file ]]; then
  miss "guest-status.json reported package '$(reported_guest_pkg)', expected $new_pkg_version"
else
  miss "no guest status report at $status_file"
fi

if ((check_omarchy_update)); then
  log "Running full package upgrade (pacman -Syu) on upgraded VM"
  if guest pacman -Syu --noconfirm >"$out/pacman-syu.log" 2>&1; then
    pass "upgraded VM completed pacman -Syu cleanly"
  else
    tail -20 "$out/pacman-syu.log" || true
    miss "upgraded VM failed pacman -Syu (see $out/pacman-syu.log)"
  fi
fi

desktop_drawing "$out/launch-new.log"
guest journalctl -b --no-pager >"$out/journal-new.txt" 2>&1 || true

log "Shutdown when the app quits"
exec 7>&-
for _ in $(seq 1 90); do kill -0 "$launcher_pid" 2>/dev/null || break; sleep 1; done
if kill -0 "$launcher_pid" 2>/dev/null; then
  miss "new app run mode did not stop within 90 s of its input closing"
else
  wait "$launcher_pid" 2>/dev/null || true
  launcher_pid=""
  tail -2 "$out/launch-new.log.events" | tr -d '\n' | grep -q '"event":"stopping".*"event":"exited","status":0' &&
    pass "closing run mode input shut the upgraded VM down cleanly" ||
    miss "run mode did not shut down cleanly: $(tail -2 "$out/launch-new.log.events" | tr -d '\n')"
fi

failures=$(grep -c '^FAIL' "$results" || true)
{
  echo "# Upgrade end-to-end run, $(date -u +%Y-%m-%dT%H:%M:%SZ)"
  echo
  echo "- Mac: $(sysctl -n machdep.cpu.brand_string), macOS $(sw_vers -productVersion)"
  echo "- From: $from_tag (try-omarchy $old_pkg_version, omarchy ${old_omarchy_version:-unknown})"
  echo "- To: $(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "$new_app/Contents/Info.plist" 2>/dev/null) (try-omarchy $new_pkg_version)"
  echo "- $(grep -c '^ok' "$results" || true) passed, $failures failed, $(grep -c '^note' "$results" || true) notes, $((SECONDS - t0)) s"
  echo
  echo '```'
  grep -E '^(ok|FAIL|note)' "$results"
  echo '```'
} >"$out/results.md"
echo
echo "e2e-upgrade: $(grep -c '^ok' "$results" || true) passed, $failures failed; results in $out"
((failures == 0))
