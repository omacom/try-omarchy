#!/bin/bash
#
# Upgrade check in systemd-nspawn on a Linux arm64 host: provisions an older
# published release's factory disk once (--prepare), then boots that already
# provisioned VM again (--verify) while offering this tree's try-omarchy
# package through the same credential and share the Mac app uses.
#
#   sudo guest/tests/desktop/upgrade.sh --prepare FACTORY_IMAGE CACHE_DIR
#   sudo guest/tests/desktop/upgrade.sh --verify  CACHE_DIR PACKAGE_FILE OUT_DIR
#
# --prepare writes CACHE_DIR/provisioned.img.zst and CACHE_DIR/baseline.json so
# CI can cache the provisioned disk per published release tag. --verify boots a
# disposable copy of that disk with PACKAGE_FILE offered, checks the offline
# package upgrade, user-data preservation, system checks and desktop session,
# and writes results, screenshots and logs into OUT_DIR.

set -euo pipefail

fail() {
  echo "upgrade-test: $*" >&2
  exit 1
}

((EUID == 0)) || fail "run as root"

mode=${1:-}
shift || true
case $mode in
  --prepare)
    (($# == 2)) || fail "usage: upgrade.sh --prepare FACTORY_IMAGE CACHE_DIR"
    factory_image=$(cd "$(dirname "$1")" && pwd)/$(basename "$1")
    [[ -f $factory_image ]] || fail "factory image not found: $1"
    mkdir -p "$2"
    cache_dir=$(cd "$2" && pwd)
    ;;
  --verify)
    (($# == 3)) || fail "usage: upgrade.sh --verify CACHE_DIR PACKAGE_FILE OUT_DIR"
    cache_dir=$(cd "$1" && pwd)
    [[ -f $cache_dir/provisioned.img.zst && -f $cache_dir/baseline.json ]] ||
      fail "provisioned cache incomplete in $1"
    offered=$(cd "$(dirname "$2")" && pwd)/$(basename "$2")
    [[ -f $offered && ${offered##*/} =~ ^try-omarchy-[0-9][A-Za-z0-9._+-]*-(aarch64|any)\.pkg\.tar\.zst$ ]] ||
      fail "not a try-omarchy package: $2"
    mkdir -p "$3"
    out=$(cd "$3" && pwd)
    ;;
  -h | --help)
    sed -n '2,15p' "$0"
    exit 0
    ;;
  *)
    fail "expected --prepare or --verify"
    ;;
esac

here=$(cd "$(dirname "$0")" && pwd)
machine=omarchy-upg
user=omarchy-ci
mac_timezone=Asia/Tokyo
for tool in systemd-nspawn zstd jq losetup; do
  command -v "$tool" >/dev/null || fail "$tool is required"
done
host_systemd=0
[[ -d /run/systemd/system ]] && host_systemd=1
((!host_systemd)) || command -v machinectl >/dev/null || fail "machinectl is required"

work=$(mktemp -d /var/tmp/omarchy-upgrade.XXXXXX)
root=$work/root
run=$work/ci-run
loop=""
nspawn_pid=""
iptables_added=0
t0=$SECONDS
log() { printf '\n==> [%4ds] %s\n' "$((SECONDS - t0))" "$*"; }

guest_pid() { [[ -n ${nspawn_pid:-} ]] && pgrep -P "$nspawn_pid" 2>/dev/null | head -n 1; }
guest_run() {
  if ((host_systemd)); then
    systemd-run --machine="$machine" "$@"
  else
    local gpid
    gpid=$(guest_pid)
    [[ -n $gpid ]] || return 1
    nsenter -t "$gpid" -a --root --wd -- /usr/bin/systemd-run "$@"
  fi
}
guest_journal() {
  if ((host_systemd)); then
    journalctl -M "$machine" "$@"
  else
    local gpid
    gpid=$(guest_pid)
    [[ -n $gpid ]] && nsenter -t "$gpid" -a --root --wd -- /usr/bin/journalctl "$@"
  fi
}
in_guest() { guest_run --quiet --wait --pipe --collect "$@"; }

stop_container() {
  local journal_out=${1:-}
  if ((host_systemd)); then
    if machinectl show "$machine" >/dev/null 2>&1; then
      [[ -z $journal_out ]] || journalctl -M "$machine" -b --no-pager >"$journal_out" 2>&1 || true
      machinectl poweroff "$machine" >/dev/null 2>&1 || true
      for _ in $(seq 1 60); do machinectl show "$machine" >/dev/null 2>&1 || break; sleep 1; done
      machinectl terminate "$machine" >/dev/null 2>&1 || true
    fi
  elif [[ -n ${nspawn_pid:-} ]] && kill -0 "$nspawn_pid" 2>/dev/null; then
    [[ -z $journal_out ]] || guest_journal -b --no-pager >"$journal_out" 2>&1 || true
    local gpid
    gpid=$(guest_pid)
    [[ -n $gpid ]] && nsenter -t "$gpid" -a --root --wd -- /usr/bin/systemctl poweroff >/dev/null 2>&1 || true
    for _ in $(seq 1 60); do kill -0 "$nspawn_pid" 2>/dev/null || break; sleep 1; done
    kill "$nspawn_pid" 2>/dev/null || true
  fi
  if [[ -n ${nspawn_pid:-} ]]; then
    wait "$nspawn_pid" 2>/dev/null || true
    nspawn_pid=""
  fi
  if ((iptables_added)); then
    if ((!host_systemd)); then
      iptables -t nat -D POSTROUTING -s 10.77.1.0/30 ! -o "ve-$machine" -j MASQUERADE 2>/dev/null || true
    fi
    iptables -D FORWARD -i "ve-$machine" -j ACCEPT 2>/dev/null || true
    iptables -D FORWARD -o "ve-$machine" -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT 2>/dev/null || true
    iptables_added=0
  fi
}

cleanup() {
  local status=$?
  set +e
  if [[ $mode == --verify ]]; then
    stop_container "$out/journal.txt"
    cp -r "$run/screens" "$out/" 2>/dev/null
    cp "$run"/*.txt "$run"/*.log "$out/" 2>/dev/null
    cp "$root/var/log/omarchy-provision-owner.log" "$out/" 2>/dev/null
    chmod -R a+rX "$out"
  else
    stop_container ""
  fi
  umount -R "$root" 2>/dev/null
  [[ -z $loop ]] || losetup -d "$loop" 2>/dev/null
  rm -rf "$work"
  exit "$status"
}
trap cleanup EXIT

mount_disk() {
  local disk=$1
  for i in 0 1 2 3 4 5 6 7; do
    [[ -e /dev/loop$i ]] || mknod -m 660 "/dev/loop$i" b 7 "$i"
  done
  loop=$(losetup --find --show --partscan "$disk")
  command -v udevadm >/dev/null && udevadm settle || true
  local loop_name=${loop#/dev/}
  local part major minor
  for part in 1 2; do
    if [[ ! -b ${loop}p${part} && -r /sys/block/$loop_name/${loop_name}p${part}/dev ]]; then
      IFS=: read -r major minor <"/sys/block/$loop_name/${loop_name}p${part}/dev"
      mknod -m 660 "${loop}p${part}" b "$major" "$minor"
    fi
  done
  mkdir -p "$root"
  mount -o subvol=@,compress=zstd "${loop}p2" "$root"
  mount -o subvol=@home,compress=zstd "${loop}p2" "$root/home"
  mount -o subvol=@log,compress=zstd "${loop}p2" "$root/var/log"
  mount -o subvol=@pkg,compress=zstd "${loop}p2" "$root/var/cache/pacman/pkg"
  mount "${loop}p1" "$root/boot"
}

setup_vkms() {
  find_vkms_card() {
    local entry
    for entry in /sys/class/drm/card*; do
      if [[ ${entry##*/} =~ ^card[0-9]+$ && $(readlink -f "$entry/device") == */vkms* ]]; then
        printf "/dev/dri/%s\n" "${entry##*/}"
        return 0
      fi
    done
    return 1
  }
  if ! card=$(find_vkms_card); then
    modprobe vkms 2>/dev/null || {
      apt-get install -yq "linux-modules-extra-$(uname -r)" >/dev/null 2>&1
      modprobe vkms
    }
    command -v udevadm >/dev/null && udevadm settle || true
    card=$(find_vkms_card) || fail "vkms created no DRM card"
  fi
  if [[ ! -c $card ]]; then
    local major minor
    IFS=: read -r major minor <"/sys/class/drm/${card##*/}/dev"
    mkdir -p /dev/dri
    mknod -m 666 "$card" c "$major" "$minor"
  fi
  chmod 666 "$card"
}

boot_container() {
  local console_log=$1
  shift
  local extra=("$@")
  sysctl -qw net.ipv4.ip_forward=1
  sysctl -qw kernel.apparmor_restrict_unprivileged_userns=0 2>/dev/null || true
  iptables -I FORWARD 1 -i "ve-$machine" -j ACCEPT
  iptables -I FORWARD 1 -o "ve-$machine" -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT
  iptables_added=1
  local nspawn_extra=()
  [[ -d /run/udev ]] && nspawn_extra+=(--bind-ro=/run/udev)
  if ((host_systemd)); then
    [[ -z ${card:-} ]] || nspawn_extra+=(--property="DeviceAllow=$card rw")
    nspawn_extra+=(--property="DeviceAllow=/dev/fuse rwm")
  else
    nspawn_extra+=(--register=no --keep-unit)
    mkdir -p /run/systemd/nspawn
    mountpoint -q /run/systemd/nspawn || mount -t tmpfs tmpfs /run/systemd/nspawn
    install -d -m 0755 "$root/etc/NetworkManager/system-connections"
    cat >"$root/etc/NetworkManager/system-connections/ci-host0.nmconnection" <<'NETEOF'
[connection]
id=ci-host0
type=ethernet
interface-name=host0
autoconnect=true
autoconnect-priority=100

[ipv4]
method=manual
address1=10.77.1.2/30,10.77.1.1
dns=1.1.1.1;8.8.8.8;

[ipv6]
method=disabled
NETEOF
    chmod 0600 "$root/etc/NetworkManager/system-connections/ci-host0.nmconnection"
  fi
  local card_bind=()
  [[ -z ${card:-} ]] || card_bind=(--bind="$card")
  systemd-nspawn --boot --quiet --machine="$machine" --directory="$root" \
    --network-veth --resolv-conf=auto --timezone=off --link-journal=no \
    --bind-ro="$work/fstab:/etc/fstab" --bind-ro="$here:/ci" --bind="$run:/ci-run" \
    ${card_bind[@]+"${card_bind[@]}"} --bind=/dev/fuse \
    "${nspawn_extra[@]}" "${extra[@]}" \
    --console=pipe </dev/null >"$console_log" 2>&1 &
  nspawn_pid=$!
  if ((!host_systemd)); then
    for _ in $(seq 1 60); do
      ip link show "ve-$machine" >/dev/null 2>&1 && break
      kill -0 "$nspawn_pid" 2>/dev/null || { tail -40 "$console_log"; fail "the container stopped before creating ve-$machine"; }
      sleep 0.5
    done
    ip addr add 10.77.1.1/30 dev "ve-$machine"
    ip link set "ve-$machine" up
    iptables -t nat -A POSTROUTING -s 10.77.1.0/30 ! -o "ve-$machine" -j MASQUERADE
  fi
  for _ in $(seq 1 120); do
    in_guest /usr/bin/true >/dev/null 2>&1 && break
    kill -0 "$nspawn_pid" 2>/dev/null || { tail -40 "$console_log"; fail "the container stopped during boot"; }
    sleep 1
  done
  if ((host_systemd)); then
    timeout 900 systemd-run --machine="$machine" --quiet --wait --pipe --collect \
      /usr/bin/systemctl is-system-running --wait >/dev/null 2>&1 || true
  else
    local gpid
    gpid=$(guest_pid)
    [[ -n $gpid ]] && timeout 900 nsenter -t "$gpid" -a --root --wd -- /usr/bin/systemd-run \
      --quiet --wait --pipe --collect /usr/bin/systemctl is-system-running --wait >/dev/null 2>&1 || true
  fi
}

mkdir -p "$run/screens"
chmod 1777 "$run" "$run/screens"
: >"$work/fstab"

if [[ $mode == --prepare ]]; then
  log "Decompressing previous release factory image"
  zstd -q -d --sparse "$factory_image" -o "$work/disk.img"
  mount_disk "$work/disk.img"

  password="ci-$(head -c 6 /dev/urandom | od -An -tx1 | tr -d ' \n')"
  marker="upgrade-marker-$(head -c 6 /dev/urandom | od -An -tx1 | tr -d ' \n')"
  printf 'CI_USER=%s\nCI_PASSWORD=%s\n' "$user" "$password" >"$run/answers"
  chmod 644 "$run/answers"
  ln -sfn /dev/null "$root/etc/systemd/system/sddm.service"
  ln -sfn /dev/null "$root/etc/systemd/system/greetd.service"
  grep -q '^DisableSandbox' "$root/etc/pacman.conf" || sed -i '/^\[options\]/a DisableSandbox' "$root/etc/pacman.conf"
  install -d "$root/etc/systemd/system/omarchy-provision-owner.service.d"
  cat >"$root/etc/systemd/system/omarchy-provision-owner.service.d/90-ci-seeded.conf" <<'EOF'
[Service]
ExecStart=
ExecStart=/ci/provision-seeded.sh
StandardInput=null
StandardOutput=journal
StandardError=journal
TTYPath=
TTYReset=no
TTYVHangup=no
TTYVTDisallocate=no
EOF

  log "Provisioning baseline VM (without offering a new package)"
  boot_container "$work/prepare-console.log" \
    --set-credential="tryomarchy.host:tryomarchy.timezone=$mac_timezone"

  in_guest /usr/bin/getent passwd "$user" >/dev/null || fail "baseline provisioning created no user"
  in_guest /usr/bin/test ! -e /var/lib/omarchy/provisioning/pending || fail "baseline provisioning is still pending"
  in_guest /usr/bin/grep -q 'first-boot setup complete' /var/log/omarchy-provision-owner.log ||
    fail "baseline provisioning log has no completion"

  old_package=$(in_guest /usr/bin/pacman -Q try-omarchy | awk '{print $2}')
  old_omarchy=$(in_guest /usr/bin/pacman -Q omarchy-dev 2>/dev/null | awk '{print $2}' || true)
  old_kernel=$(in_guest /usr/bin/pacman -Q linux-omarchy 2>/dev/null | awk '{print $2}' || true)
  [[ -n $old_package ]] || fail "baseline VM has no try-omarchy package"

  in_guest /usr/bin/runuser -u "$user" -- /usr/bin/bash -c \
    "mkdir -p \"\$HOME/.config\" && printf '%s\n' '$marker' >\"\$HOME/upgrade-marker\" && printf '%s\n' '$marker' >\"\$HOME/.config/try-omarchy-upgrade-check\""

  log "Shutting down baseline VM ($old_package)"
  stop_container ""
  rm -f "$root/etc/systemd/system/omarchy-provision-owner.service.d/90-ci-seeded.conf"
  rm -f "$root/var/lib/try-omarchy/package-install.json"
  fstrim "$root" >/dev/null 2>&1 || true
  fstrim "$root/boot" >/dev/null 2>&1 || true
  umount -R "$root"
  losetup -d "$loop"
  loop=""

  log "Compressing provisioned baseline disk"
  zstd -q -T0 -3 -f "$work/disk.img" -o "$cache_dir/provisioned.img.zst.tmp"
  mv "$cache_dir/provisioned.img.zst.tmp" "$cache_dir/provisioned.img.zst"
  jq -n \
    --arg user "$user" \
    --arg password "$password" \
    --arg marker "$marker" \
    --arg timezone "$mac_timezone" \
    --arg package_version "$old_package" \
    --arg omarchy_version "$old_omarchy" \
    --arg kernel_version "$old_kernel" \
    '{user:$user, password:$password, marker:$marker, timezone:$timezone, package_version:$package_version, omarchy_version:$omarchy_version, kernel_version:$kernel_version}' \
    >"$cache_dir/baseline.json"
  echo "Prepared baseline VM: try-omarchy $old_package, omarchy ${old_omarchy:-unknown}, kernel ${old_kernel:-unknown}"
  exit 0
fi

# --- --verify ----------------------------------------------------------------------------
results=$out/results.txt
: >"$results"
record() { tee -a "$results"; }
ok() { echo "ok   $*" | record; }
bad() { echo "FAIL $*" | record; }
note() { echo "note $*" | record; }

user=$(jq -r .user "$cache_dir/baseline.json")
password=$(jq -r .password "$cache_dir/baseline.json")
marker=$(jq -r .marker "$cache_dir/baseline.json")
mac_timezone=$(jq -r .timezone "$cache_dir/baseline.json")
old_package=$(jq -r .package_version "$cache_dir/baseline.json")
old_omarchy=$(jq -r .omarchy_version "$cache_dir/baseline.json")
old_kernel=$(jq -r .kernel_version "$cache_dir/baseline.json")
offered_version=${offered##*/try-omarchy-}
offered_version=${offered_version%-*.pkg.tar.zst}

{
  echo "baseline: try-omarchy $old_package, omarchy ${old_omarchy:-unknown}, kernel ${old_kernel:-unknown}"
  echo "offered: try-omarchy $offered_version"
} >"$out/versions.txt"

log "vkms virtual display"
setup_vkms
echo "vkms: $card"

log "Restoring provisioned baseline disk"
zstd -q -d --sparse "$cache_dir/provisioned.img.zst" -o "$work/disk.img"
mount_disk "$work/disk.img"

mkdir -p "$work/packages"
cp "$offered" "$work/packages/"
rm -f "$root/var/lib/try-omarchy/package-install.json"
ln -sfn /dev/null "$root/etc/systemd/system/sddm.service"
ln -sfn /dev/null "$root/etc/systemd/system/greetd.service"
grep -q '^DisableSandbox' "$root/etc/pacman.conf" || sed -i '/^\[options\]/a DisableSandbox' "$root/etc/pacman.conf"
printf 'CI_USER=%s\nCI_PASSWORD=%s\nCI_PACKAGE_VERSION=%s\nCI_OFFERED_VERSION=%s\n' \
  "$user" "$password" "$old_package" "$offered_version" >"$run/answers"
chmod 644 "$run/answers"

log "Booting provisioned VM with offered try-omarchy $offered_version"
boot_start=$SECONDS
boot_container "$out/console.log" \
  --set-credential="tryomarchy.host:tryomarchy.timezone=$mac_timezone" \
  --set-credential="tryomarchy.package:${offered##*/}" \
  --bind-ro="$work/packages:/run/try-omarchy/packages"
ok "upgraded VM booted in $((SECONDS - boot_start)) s ($(in_guest /usr/bin/systemctl is-system-running 2>/dev/null))"

log "Upgrade checks"
if in_guest /usr/bin/test ! -e /var/lib/omarchy/provisioning/pending; then
  ok "first-boot setup did not run again after upgrade"
else
  bad "first-boot setup became pending again after upgrade"
fi

for path in "/home/$user/upgrade-marker" "/home/$user/.config/try-omarchy-upgrade-check"; do
  content=$(in_guest /usr/bin/cat "$path" 2>/dev/null || true)
  owner=$(in_guest /usr/bin/stat -c '%U' "$path" 2>/dev/null || true)
  if [[ $content == "$marker" && $owner == "$user" ]]; then
    ok "user file preserved across upgrade ($path)"
  else
    bad "user file $path did not survive upgrade intact (owner=${owner:-missing})"
  fi
done

installed_version=$(in_guest /usr/bin/pacman -Q try-omarchy 2>/dev/null | awk '{print $2}')
install_result=$(in_guest /usr/bin/jq -r .result /var/lib/try-omarchy/package-install.json 2>/dev/null || true)
order=$(in_guest /usr/bin/vercmp "$offered_version" "$old_package" 2>/dev/null || echo invalid)
if [[ ! $order =~ ^-?[0-9]+$ ]]; then
  bad "could not compare try-omarchy versions ($old_package -> $offered_version)"
elif ((order > 0)); then
  if [[ $install_result == installed && $installed_version == "$offered_version" ]]; then
    ok "offline package upgrade succeeded ($old_package -> $installed_version)"
  else
    bad "expected offline package upgrade $old_package -> $offered_version, got result=${install_result:-missing} installed=${installed_version:-missing}"
  fi
  if in_guest /usr/bin/pacman -Qkk try-omarchy >/dev/null 2>&1; then
    ok "upgraded try-omarchy passes pacman -Qkk"
  else
    bad "upgraded try-omarchy failed pacman -Qkk"
  fi
elif ((order == 0)); then
  if [[ $install_result == current && $installed_version == "$offered_version" ]]; then
    ok "package install service recognized try-omarchy $installed_version as current"
  else
    bad "expected package install result=current for $offered_version, got result=${install_result:-missing} installed=${installed_version:-missing}"
  fi
else
  bad "offered try-omarchy $offered_version is older than baseline $old_package"
fi

log "System checks"
in_guest /ci/system-checks.sh 2>&1 | record

log "Desktop session (uwsm)"
uid=$(in_guest /usr/bin/id -u "$user")
in_guest /usr/bin/bash -c "printf '%s ALL=(ALL) NOPASSWD: ALL\n' $user >/etc/sudoers.d/zz-ci && chmod 440 /etc/sudoers.d/zz-ci"
entry=""
for candidate in usr/share/wayland-sessions usr/local/share/wayland-sessions; do
  [[ -f $root/$candidate/omarchy.desktop ]] && { entry=$root/$candidate/omarchy.desktop; break; }
done
[[ -n $entry ]] || fail "Omarchy ships no wayland session entry"
session=$(awk -F= '$1 == "Exec" { sub(/^Exec=/, ""); print; exit }' "$entry")
[[ -n $session ]] || fail "Omarchy ships no wayland session entry"
guest_run --quiet --unit=ci-desktop-session -p PAMName=login -p User="$user" \
  -p WorkingDirectory="~" -E LIBSEAT_BACKEND=noop -E AQ_DRM_DEVICES="$card" -E XDG_SESSION_TYPE=wayland \
  /usr/bin/bash -lc "XDG_SEAT=seat0 exec $session"

log "Session checks"
in_guest -p User="$user" -E "XDG_RUNTIME_DIR=/run/user/$uid" -E MENU_REQUIRED=0 -E "CI_INSTALLS=${CI_INSTALLS-}" \
  /ci/session-checks.sh omarchy-launch-nautilus foot 2>&1 | record
guest_journal --no-pager -u ci-desktop-session >"$out/session.log" 2>&1 || true

log "Results"
failures=$(grep -c '^FAIL' "$results" || true)
passes=$(grep -c '^ok' "$results" || true)
{
  echo "### Upgrade from published release factory"
  echo
  sed 's/^/- /' "$out/versions.txt"
  echo "- $passes passed, $failures failed, $(grep -c '^note' "$results" || true) notes, $((SECONDS - t0)) s"
  echo
  echo '```'
  grep -E '^(ok|FAIL|note)' "$results"
  echo '```'
} >"$out/results.md"
((failures == 0)) || exit 1
