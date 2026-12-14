#!/bin/bash
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd -P)
source "$root/qemu-networking.sh"
fail() { echo "qemu-networking.test: $*" >&2; exit 1; }
test_root=$(mktemp -d /private/tmp/omarchy-network-test.XXXXXX)
network_stage=''
trap 'rm -rf "$test_root"; [[ -z $network_stage ]] || rm -rf "$network_stage"' EXIT
qemu_network_validate
[[ $QEMU_NETWORK_MODE == nat ]] || fail 'default is not NAT'
[[ $(qemu_network_mac) == 52:54:00:12:34:56 ]] || fail 'NAT identity changed'
for invalid in unknown NAT '' bridge; do
  if (OMARCHY_NETWORK_MODE="${invalid:-bad}"; qemu_network_validate) 2>/dev/null; then fail 'invalid mode accepted'; fi
done
OMARCHY_NETWORK_MODE=bridged OMARCHY_NETWORK_INTERFACE=en0
qemu_network_validate
QEMU_SELECTED_STORAGE_MODE=ephemeral QEMU_NETWORK_STATE_ROOT=$test_root
first=$(qemu_network_mac)
[[ $first =~ ^02(:[0-9a-f]{2}){5}$ ]] || fail 'invalid bridge MAC'
[[ $first != "$(qemu_network_mac)" ]] || fail 'ephemeral identities reused'
mkdir -p "$test_root/shell"
printf 'disk' >"$test_root/shell/disk.img"
QEMU_SELECTED_STORAGE_MODE=persistent
first=$(qemu_network_mac)
[[ $first == "$(qemu_network_mac)" ]] || fail 'persistent identity changed'
# A reset replaces the disk; the VM keeps its address.
rm "$test_root/shell/disk.img"
printf 'reset' >"$test_root/shell/disk.img"
second=$(qemu_network_mac)
[[ $first == "$second" ]] || fail 'replacement disk changed identity'
[[ $second == "$(qemu_network_mac)" ]] || fail 'replacement identity not retained'
chmod 644 "$test_root/network-identities/current.json"
if qemu_network_mac >/dev/null 2>&1; then fail 'unsafe record permissions accepted'; fi
chmod 600 "$test_root/network-identities/current.json"
mv "$test_root/network-identities/current.json" "$test_root/record"
ln -s "$test_root/record" "$test_root/network-identities/current.json"
if qemu_network_mac >/dev/null 2>&1; then fail 'symlink record accepted'; fi
[[ -s $test_root/record ]] || fail 'symlink target modified'

# Exercise the real startup function under the launcher's /bin/bash. The XPC
# client must be a direct child of that launcher for daemon authorization.
network_stage=$(mktemp -d /private/tmp/omarchy-network.XXXXXX)
mkdir -p "$test_root/resources/network" "$test_root/session"
touch "$network_stage/ready"
python3 - "$network_stage/network.sock" <<'PY'
import socket, sys
with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as listener:
    listener.bind(sys.argv[1])
PY
cat >"$test_root/client-parent.c" <<'C'
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>
int main(int argc, char **argv) {
    const char *args_path = getenv("NETWORK_ARGS");
    FILE *out;
    int index;
    if (getppid() != atoi(getenv("EXPECTED_LAUNCHER_PID"))) {
        fputs("Networking client is not a direct child of the launcher\n", stderr);
        return 1;
    }
    if (args_path != NULL && args_path[0] != '\0') {
        out = fopen(args_path, "w");
        if (out == NULL) return 1;
        for (index = 0; index < argc; index++) fprintf(out, "%s\n", argv[index]);
        fclose(out);
    }
    puts(getenv("NETWORK_STAGE"));
    return 0;
}
C
cc -Wall -Wextra -Werror "$test_root/client-parent.c" -o "$test_root/resources/network/omarchy-network-client"
for helper in omarchy-network-supervisor socket_vmnet; do
  cp "$test_root/resources/network/omarchy-network-client" "$test_root/resources/network/$helper"
done
NETWORK_STAGE="$network_stage" /bin/bash -eu -o pipefail -c '
  source "$1/qemu-networking.sh"
  fail() { echo "$*" >&2; exit 1; }
  export EXPECTED_LAUNCHER_PID=$$
  OMARCHY_NETWORK_MODE=bridged OMARCHY_NETWORK_INTERFACE=en0
  qemu_network_validate
  qemu_network_start "$2/resources" "$2/session"
  [[ $QEMU_NETWORK_DIRECTORY == "$NETWORK_STAGE" ]]
  [[ $QEMU_NETWORK_NETDEV == "stream,id=omarchy-net,server=off,addr.type=unix,addr.path=$NETWORK_STAGE/network.sock" ]]
  export NETWORK_ARGS="$2/client-args"
  OMARCHY_NETWORK_MODE=join OMARCHY_NETWORK_INTERFACE=bridge0
  OMARCHY_NETWORK_WIFI_COMPATIBILITY=0 OMARCHY_NETWORK_BRIDGED_SSH=0 OMARCHY_NETWORK_ADDRESSING=dhcp
  OMARCHY_NETWORK_BRIDGE_READY_FOR_TEST=bridge0
  QEMU_NETWORK_OFFLINE=1
  qemu_network_validate
  qemu_network_start "$2/resources" "$2/session"
  [[ ${QEMU_NETWORK_OFFLINE:-0} == 0 ]]
  [[ $QEMU_NETWORK_DIRECTORY == "$NETWORK_STAGE" ]]
  [[ $QEMU_NETWORK_NETDEV == "stream,id=omarchy-net,server=off,addr.type=unix,addr.path=$NETWORK_STAGE/network.sock" ]]
  {
    read -r _client
    read -r action
    read -r interface
    read -r owner
    read -r stop
    read -r compatibility
    read -r flag
    read -r attach
  } <"$NETWORK_ARGS"
  [[ $action == start && $interface == bridge0 && $owner == $PPID && $stop == $QEMU_NETWORK_STOP ]]
  [[ $compatibility == 0 && $flag == 1 && $attach == join ]]
' networking-start-test "$root" "$test_root"
rm -f "$network_stage/ready"
printf 'ERROR vmnet_start_interface: [1002] VMNET_INVALID_ARGUMENT\nThe network helper exited unexpectedly.\n' >"$network_stage/log"
printf 'failed\n' >"$network_stage/failed"
if failure=$(NETWORK_STAGE="$network_stage" /bin/bash -eu -o pipefail -c '
  source "$1/qemu-networking.sh"
  fail() { echo "$*" >&2; exit 1; }
  export EXPECTED_LAUNCHER_PID=$$
  OMARCHY_NETWORK_MODE=join OMARCHY_NETWORK_INTERFACE=bridge0
  OMARCHY_NETWORK_WIFI_COMPATIBILITY=0 OMARCHY_NETWORK_BRIDGED_SSH=0 OMARCHY_NETWORK_ADDRESSING=dhcp
  OMARCHY_NETWORK_BRIDGE_READY_FOR_TEST=bridge0
  qemu_network_validate
  qemu_network_start "$2/resources" "$2/session"
' networking-failed-test "$root" "$test_root" 2>&1); then
  fail 'failed network stage succeeded'
fi
[[ $failure == *'The network helper could not start: ERROR vmnet_start_interface: [1002] VMNET_INVALID_ARGUMENT | The network helper exited unexpectedly.'* ]] ||
  fail "helper failure log was not surfaced: $failure"

offline_join() {
  (
    source "$1/qemu-networking.sh"
    fail() { echo "$*" >&2; exit 1; }
    OMARCHY_NETWORK_MODE=join OMARCHY_NETWORK_INTERFACE=notabridge
    OMARCHY_NETWORK_WIFI_COMPATIBILITY=0 OMARCHY_NETWORK_BRIDGED_SSH=0 OMARCHY_NETWORK_ADDRESSING=dhcp
    unset OMARCHY_NETWORK_BRIDGE_READY_FOR_TEST
    qemu_network_validate
    qemu_network_start unused unused
    [[ ${QEMU_NETWORK_OFFLINE:-0} == 1 && -z ${QEMU_NETWORK_DIRECTORY:-} ]]
    ! qemu_network_bridge_ready lo0
    ! qemu_network_bridge_ready abcdefghijklmnop
  )
}

accept_network() {
  (
    while (($#)); do export "$1"; shift; done
    qemu_network_validate
  )
}
reject_network() {
  if (
    while (($#)); do export "$1"; shift; done
    qemu_network_validate
  ) >/dev/null 2>&1; then
    fail "accepted invalid network: $*"
  fi
}

accept_network OMARCHY_NETWORK_MODE=join OMARCHY_NETWORK_INTERFACE=bridge0 \
  OMARCHY_NETWORK_WIFI_COMPATIBILITY=0 OMARCHY_NETWORK_BRIDGED_SSH=0 OMARCHY_NETWORK_ADDRESSING=dhcp \
  OMARCHY_NETWORK_ADDRESS=not-an-ip
accept_network OMARCHY_NETWORK_MODE=join OMARCHY_NETWORK_INTERFACE=bridge12 \
  OMARCHY_NETWORK_WIFI_COMPATIBILITY=0 OMARCHY_NETWORK_BRIDGED_SSH=1 OMARCHY_NETWORK_ADDRESSING=dhcp
accept_network OMARCHY_NETWORK_MODE=join OMARCHY_NETWORK_INTERFACE=bridge0 \
  OMARCHY_NETWORK_WIFI_COMPATIBILITY=0 OMARCHY_NETWORK_BRIDGED_SSH=0 OMARCHY_NETWORK_ADDRESSING=manual \
  OMARCHY_NETWORK_ADDRESS=10.99.0.50 OMARCHY_NETWORK_PREFIX=24 OMARCHY_NETWORK_GATEWAY=10.99.0.10 \
  OMARCHY_NETWORK_DNS=1.1.1.1
accept_network OMARCHY_NETWORK_MODE=join OMARCHY_NETWORK_INTERFACE=bridge0 \
  OMARCHY_NETWORK_WIFI_COMPATIBILITY=0 OMARCHY_NETWORK_BRIDGED_SSH=0 OMARCHY_NETWORK_ADDRESSING=manual \
  OMARCHY_NETWORK_ADDRESS=10.99.0.50 OMARCHY_NETWORK_PREFIX=24 OMARCHY_NETWORK_GATEWAY=10.99.0.10
accept_network OMARCHY_NETWORK_MODE=join OMARCHY_NETWORK_INTERFACE=bridge0 \
  OMARCHY_NETWORK_WIFI_COMPATIBILITY=0 OMARCHY_NETWORK_BRIDGED_SSH=0 OMARCHY_NETWORK_ADDRESSING=manual \
  OMARCHY_NETWORK_ADDRESS=10.99.0.50 OMARCHY_NETWORK_PREFIX=24
accept_network OMARCHY_NETWORK_MODE=join OMARCHY_NETWORK_INTERFACE=bridge0 \
  OMARCHY_NETWORK_WIFI_COMPATIBILITY=0 OMARCHY_NETWORK_BRIDGED_SSH=0 OMARCHY_NETWORK_ADDRESSING=manual \
  OMARCHY_NETWORK_ADDRESS=10.99.0.50 OMARCHY_NETWORK_PREFIX=24 OMARCHY_NETWORK_DNS=1.1.1.1
accept_network OMARCHY_NETWORK_MODE=join OMARCHY_NETWORK_INTERFACE=bridge0 \
  OMARCHY_NETWORK_WIFI_COMPATIBILITY=0 OMARCHY_NETWORK_BRIDGED_SSH=1 OMARCHY_NETWORK_ADDRESSING=manual \
  OMARCHY_NETWORK_ADDRESS=192.168.1.2 OMARCHY_NETWORK_PREFIX=30 OMARCHY_NETWORK_GATEWAY=192.168.1.1 \
  OMARCHY_NETWORK_DNS=1.1.1.1,8.8.8.8

reject_network OMARCHY_NETWORK_MODE=join OMARCHY_NETWORK_INTERFACE=bridge0 \
  OMARCHY_NETWORK_WIFI_COMPATIBILITY=0 OMARCHY_NETWORK_BRIDGED_SSH=0 OMARCHY_NETWORK_ADDRESSING=manual \
  OMARCHY_NETWORK_ADDRESS=10.99.0.50 OMARCHY_NETWORK_PREFIX=0 OMARCHY_NETWORK_GATEWAY=10.99.0.10
reject_network OMARCHY_NETWORK_MODE=join OMARCHY_NETWORK_INTERFACE=bridge0 \
  OMARCHY_NETWORK_WIFI_COMPATIBILITY=0 OMARCHY_NETWORK_BRIDGED_SSH=0 OMARCHY_NETWORK_ADDRESSING=manual \
  OMARCHY_NETWORK_ADDRESS=10.99.0.50 OMARCHY_NETWORK_PREFIX=32 OMARCHY_NETWORK_GATEWAY=10.99.0.10
reject_network OMARCHY_NETWORK_MODE=join OMARCHY_NETWORK_INTERFACE=bridge0 \
  OMARCHY_NETWORK_WIFI_COMPATIBILITY=0 OMARCHY_NETWORK_BRIDGED_SSH=0 OMARCHY_NETWORK_ADDRESSING=manual \
  OMARCHY_NETWORK_ADDRESS=10.99.0.0 OMARCHY_NETWORK_PREFIX=24 OMARCHY_NETWORK_GATEWAY=10.99.0.10
reject_network OMARCHY_NETWORK_MODE=join OMARCHY_NETWORK_INTERFACE=bridge0 \
  OMARCHY_NETWORK_WIFI_COMPATIBILITY=0 OMARCHY_NETWORK_BRIDGED_SSH=0 OMARCHY_NETWORK_ADDRESSING=manual \
  OMARCHY_NETWORK_ADDRESS=10.99.0.255 OMARCHY_NETWORK_PREFIX=24 OMARCHY_NETWORK_GATEWAY=10.99.0.10
reject_network OMARCHY_NETWORK_MODE=join OMARCHY_NETWORK_INTERFACE=bridge0 \
  OMARCHY_NETWORK_WIFI_COMPATIBILITY=0 OMARCHY_NETWORK_BRIDGED_SSH=0 OMARCHY_NETWORK_ADDRESSING=manual \
  OMARCHY_NETWORK_ADDRESS=10.99.0.50 OMARCHY_NETWORK_PREFIX=24 OMARCHY_NETWORK_GATEWAY=10.99.0.0
reject_network OMARCHY_NETWORK_MODE=join OMARCHY_NETWORK_INTERFACE=bridge0 \
  OMARCHY_NETWORK_WIFI_COMPATIBILITY=0 OMARCHY_NETWORK_BRIDGED_SSH=0 OMARCHY_NETWORK_ADDRESSING=manual \
  OMARCHY_NETWORK_ADDRESS=10.99.0.50 OMARCHY_NETWORK_PREFIX=24 OMARCHY_NETWORK_GATEWAY=10.99.0.255
reject_network OMARCHY_NETWORK_MODE=join OMARCHY_NETWORK_INTERFACE=bridge0 \
  OMARCHY_NETWORK_WIFI_COMPATIBILITY=0 OMARCHY_NETWORK_BRIDGED_SSH=0 OMARCHY_NETWORK_ADDRESSING=manual \
  OMARCHY_NETWORK_ADDRESS=10.99.0.10 OMARCHY_NETWORK_PREFIX=24 OMARCHY_NETWORK_GATEWAY=10.99.0.10
reject_network OMARCHY_NETWORK_MODE=join OMARCHY_NETWORK_INTERFACE=bridge0 \
  OMARCHY_NETWORK_WIFI_COMPATIBILITY=0 OMARCHY_NETWORK_BRIDGED_SSH=0 OMARCHY_NETWORK_ADDRESSING=manual \
  OMARCHY_NETWORK_ADDRESS=10.99.0.50 OMARCHY_NETWORK_PREFIX=24 OMARCHY_NETWORK_GATEWAY=10.100.0.1
reject_network OMARCHY_NETWORK_MODE=join OMARCHY_NETWORK_INTERFACE=bridge0 \
  OMARCHY_NETWORK_WIFI_COMPATIBILITY=0 OMARCHY_NETWORK_BRIDGED_SSH=0 OMARCHY_NETWORK_ADDRESSING=manual \
  OMARCHY_NETWORK_ADDRESS=10.99.0.0 OMARCHY_NETWORK_PREFIX=24
reject_network OMARCHY_NETWORK_MODE=join OMARCHY_NETWORK_INTERFACE=bridge0 \
  OMARCHY_NETWORK_WIFI_COMPATIBILITY=0 OMARCHY_NETWORK_BRIDGED_SSH=0 OMARCHY_NETWORK_ADDRESSING=manual \
  OMARCHY_NETWORK_ADDRESS=10.99.0.255 OMARCHY_NETWORK_PREFIX=24
reject_network OMARCHY_NETWORK_MODE=join OMARCHY_NETWORK_INTERFACE=bridge0 \
  OMARCHY_NETWORK_WIFI_COMPATIBILITY=0 OMARCHY_NETWORK_BRIDGED_SSH=0 OMARCHY_NETWORK_ADDRESSING=manual \
  OMARCHY_NETWORK_ADDRESS=10.99.0.50 OMARCHY_NETWORK_PREFIX=24 OMARCHY_NETWORK_GATEWAY=bad
reject_network OMARCHY_NETWORK_MODE=join OMARCHY_NETWORK_INTERFACE=bridge0 \
  OMARCHY_NETWORK_WIFI_COMPATIBILITY=1 OMARCHY_NETWORK_BRIDGED_SSH=0 OMARCHY_NETWORK_ADDRESSING=dhcp
reject_network OMARCHY_NETWORK_MODE=join OMARCHY_NETWORK_INTERFACE=bad-name \
  OMARCHY_NETWORK_WIFI_COMPATIBILITY=0 OMARCHY_NETWORK_BRIDGED_SSH=0 OMARCHY_NETWORK_ADDRESSING=dhcp
reject_network OMARCHY_NETWORK_MODE=bridge

(
  OMARCHY_NETWORK_MODE=join OMARCHY_NETWORK_INTERFACE=bridge0
  OMARCHY_NETWORK_WIFI_COMPATIBILITY=0 OMARCHY_NETWORK_BRIDGED_SSH=0 OMARCHY_NETWORK_ADDRESSING=dhcp
  QEMU_SELECTED_STORAGE_MODE=ephemeral
  qemu_network_validate
  mac=$(qemu_network_mac)
  [[ $mac =~ ^02(:[0-9a-f]{2}){5}$ && $mac != 52:54:00:12:34:56 ]]
  QEMU_SELECTED_STORAGE_MODE=persistent
  QEMU_NETWORK_STATE_ROOT=$test_root/join-persistent
  mkdir -p "$QEMU_NETWORK_STATE_ROOT/shell"
  chmod 700 "$QEMU_NETWORK_STATE_ROOT" "$QEMU_NETWORK_STATE_ROOT/shell"
  printf disk >"$QEMU_NETWORK_STATE_ROOT/shell/disk.img"
  first=$(qemu_network_mac)
  [[ $first == "$(qemu_network_mac)" && $first != 52:54:00:12:34:56 ]]
)
offline_join "$root"
echo 'qemu-networking.test: PASS'
