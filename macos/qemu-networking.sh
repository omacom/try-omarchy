#!/bin/bash
# Sourced by the sealed launcher. NAT never invokes privileged code.
QEMU_NETWORK_DIRECTORY=''
QEMU_NETWORK_STOP=''
QEMU_NETWORK_OFFLINE=0

qemu_network_ipv4_integer() { # dotted-quad
  local ip=$1 octet a b c d
  [[ $ip =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]] || return 1
  a=${BASH_REMATCH[1]} b=${BASH_REMATCH[2]} c=${BASH_REMATCH[3]} d=${BASH_REMATCH[4]}
  for octet in "$a" "$b" "$c" "$d"; do
    [[ $octet == 0 || $octet =~ ^[1-9][0-9]{0,2}$ ]] || return 1
    ((10#$octet <= 255)) || return 1
  done
  printf '%s\n' $(( (10#$a << 24) | (10#$b << 16) | (10#$c << 8) | 10#$d ))
}

qemu_network_dns_list_ok() { # comma-separated IPv4
  local dns=$1 server
  local -a servers
  [[ $dns =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}(,[0-9]{1,3}(\.[0-9]{1,3}){3})*$ ]] || return 1
  IFS=',' read -r -a servers <<<"$dns"
  for server in "${servers[@]}"; do
    qemu_network_ipv4_integer "$server" >/dev/null || return 1
  done
}

# The guest address is a host on its subnet, and any gateway is another host on
# the same subnet. The bridge's own address is rejected by the app; this
# launcher cannot see it.
qemu_network_manual_consistent() { # address prefix [gateway]
  local address=$1 prefix=$2 gateway=${3:-}
  local address_int gateway_int shift mask network broadcast
  [[ $prefix =~ ^([1-9]|[12][0-9]|30)$ ]] || return 1
  address_int=$(qemu_network_ipv4_integer "$address") || return 1
  shift=$((32 - prefix))
  mask=$(( (0xffffffff << shift) & 0xffffffff ))
  network=$((address_int & mask))
  broadcast=$((network | (mask ^ 0xffffffff)))
  (( address_int != network && address_int != broadcast )) || return 1
  if [[ -n $gateway ]]; then
    gateway_int=$(qemu_network_ipv4_integer "$gateway") || return 1
    (( (gateway_int & mask) == network )) || return 1
    (( gateway_int != network && gateway_int != broadcast && address_int != gateway_int )) || return 1
  fi
}

qemu_network_validate() {
  QEMU_NETWORK_MODE=${OMARCHY_NETWORK_MODE:-nat}
  QEMU_NETWORK_INTERFACE=${OMARCHY_NETWORK_INTERFACE:-}
  QEMU_NETWORK_COMPATIBILITY=${OMARCHY_NETWORK_WIFI_COMPATIBILITY:-0}
  QEMU_NETWORK_SSH=${OMARCHY_NETWORK_BRIDGED_SSH:-0}
  QEMU_NETWORK_ADDRESSING=${OMARCHY_NETWORK_ADDRESSING:-}
  QEMU_NETWORK_ADDRESS=${OMARCHY_NETWORK_ADDRESS:-}
  QEMU_NETWORK_PREFIX=${OMARCHY_NETWORK_PREFIX:-}
  QEMU_NETWORK_GATEWAY=${OMARCHY_NETWORK_GATEWAY:-}
  QEMU_NETWORK_DNS=${OMARCHY_NETWORK_DNS:-}
  case "$QEMU_NETWORK_MODE" in nat|bridged|join) ;; *) fail 'Network mode must be NAT, Bridged, or Join.' ;; esac
  if [[ $QEMU_NETWORK_MODE == bridged ]]; then
    [[ $QEMU_NETWORK_INTERFACE =~ ^[A-Za-z][A-Za-z0-9]{0,31}$ ]] || fail 'Choose an available bridge interface.'
    case "$QEMU_NETWORK_COMPATIBILITY:$QEMU_NETWORK_SSH" in 0:0|0:1|1:0|1:1) ;; *) fail 'Invalid bridged networking options.' ;; esac
  fi
  if [[ $QEMU_NETWORK_MODE == join ]]; then
    [[ $QEMU_NETWORK_INTERFACE =~ ^[A-Za-z][A-Za-z0-9]{0,31}$ ]] || fail 'Choose an available bridge interface.'
    [[ $QEMU_NETWORK_COMPATIBILITY == 0 && ( $QEMU_NETWORK_SSH == 0 || $QEMU_NETWORK_SSH == 1 ) ]] ||
      fail 'Invalid join networking options.'
    case $QEMU_NETWORK_ADDRESSING in
      dhcp) ;;
      manual)
        qemu_network_manual_consistent "$QEMU_NETWORK_ADDRESS" "$QEMU_NETWORK_PREFIX" "$QEMU_NETWORK_GATEWAY" ||
          fail 'Join address, prefix, and any gateway must be one IPv4 subnet.'
        if [[ -n $QEMU_NETWORK_DNS ]]; then
          qemu_network_dns_list_ok "$QEMU_NETWORK_DNS" ||
            fail 'Join DNS must be a comma-separated list of IPv4 addresses.'
        fi
        ;;
      *) fail 'Join addressing must be DHCP or manual.' ;;
    esac
  fi
}

qemu_network_mac() {
  if [[ $QEMU_NETWORK_MODE == nat ]]; then
    printf '%s\n' '52:54:00:12:34:56'
    return
  fi
  if [[ $QEMU_SELECTED_STORAGE_MODE != persistent ]]; then
    python3 -c 'import secrets; print("02:" + ":".join(f"{b:02x}" for b in secrets.token_bytes(5)))'
    return
  fi
  local identity_script
  identity_script="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/network-identity.py"
  python3 "$identity_script" ensure "$QEMU_NETWORK_STATE_ROOT" current
}

# An active host bridge with an IPv4 address. Tests set
# OMARCHY_NETWORK_BRIDGE_READY_FOR_TEST to the interface name so they do not
# depend on a bridge that exists on the runner.
qemu_network_bridge_ready() {
  local name=$1
  [[ ${OMARCHY_NETWORK_BRIDGE_READY_FOR_TEST:-} == "$name" ]] && return 0
  [[ $name =~ ^[A-Za-z][A-Za-z0-9]{0,14}$ ]] || return 1
  python3 - "$name" <<'PY'
import ctypes, ctypes.util, errno, fcntl, socket, sys

libc = ctypes.CDLL(ctypes.util.find_library("c"), use_errno=True)
libc.getifaddrs.argtypes = [ctypes.c_void_p]
libc.getifaddrs.restype = ctypes.c_int
libc.freeifaddrs.argtypes = [ctypes.c_void_p]
libc.freeifaddrs.restype = None

class Sockaddr(ctypes.Structure):
    _fields_ = [
        ("sa_len", ctypes.c_uint8),
        ("sa_family", ctypes.c_uint8),
    ]

class Ifaddrs(ctypes.Structure):
    pass
Ifaddrs._fields_ = [
    ("ifa_next", ctypes.POINTER(Ifaddrs)),
    ("ifa_name", ctypes.c_char_p),
    ("ifa_flags", ctypes.c_uint),
    ("ifa_addr", ctypes.POINTER(Sockaddr)),
    ("ifa_netmask", ctypes.c_void_p),
    ("ifa_dstaddr", ctypes.c_void_p),
    ("ifa_data", ctypes.c_void_p),
]
class Ifdrv(ctypes.Structure):
    _fields_ = [
        ("ifd_name", ctypes.c_char * 16),
        ("ifd_cmd", ctypes.c_ulong),
        ("ifd_len", ctypes.c_size_t),
        ("ifd_data", ctypes.c_void_p),
    ]

name = sys.argv[1].encode()
head = ctypes.POINTER(Ifaddrs)()
if libc.getifaddrs(ctypes.byref(head)) != 0:
    sys.exit(1)
up = False
has_ipv4 = False
node = head
while node:
    item = node.contents
    if item.ifa_name == name:
        if item.ifa_flags & 0x1:
            up = True
        if bool(item.ifa_addr) and item.ifa_addr.contents.sa_family == socket.AF_INET:
            has_ipv4 = True
    node = item.ifa_next
libc.freeifaddrs(head)
if not (up and has_ipv4):
    sys.exit(1)
probe = ctypes.create_string_buffer(80)
request = Ifdrv(ifd_name=name, ifd_cmd=2, ifd_len=len(probe), ifd_data=ctypes.addressof(probe))
with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as sock:
    try:
        fcntl.ioctl(sock.fileno(), 0xC028697B, bytearray(request))
        sys.exit(0)
    except OSError as error:
        sys.exit(0 if error.errno == errno.ENOENT else 1)
PY
}

qemu_network_start() {
  QEMU_NETWORK_OFFLINE=0
  [[ $QEMU_NETWORK_MODE == bridged || $QEMU_NETWORK_MODE == join ]] || return 0
  if [[ $QEMU_NETWORK_MODE == join ]] && ! qemu_network_bridge_ready "$QEMU_NETWORK_INTERFACE"; then
    QEMU_NETWORK_OFFLINE=1
    QEMU_NETWORK_DIRECTORY=
    echo 'That network is not on this Mac. Omarchy will start offline.' >&2
    return 0
  fi
  local resources=$1
  local session=$2
  local app_pid=${OMARCHY_NETWORK_OWNER_PID:-$PPID}
  local supervisor="$resources/network/omarchy-network-supervisor"
  local server="$resources/network/socket_vmnet"
  local client="$resources/network/omarchy-network-client"
  [[ $app_pid =~ ^[0-9]+$ ]] || fail 'Invalid networking owner.'
  [[ -x $supervisor && ! -L $supervisor && -x $server && ! -L $server && -x $client && ! -L $client ]] || fail 'The bundled network helper is missing.'
  QEMU_NETWORK_STOP="$session/network.stop"
  # Replace the command-substitution shell so the client remains a direct child
  # of this launcher, as required by the daemon's process-chain authorization.
  local started=0
  if [[ $QEMU_NETWORK_MODE == join ]]; then
    QEMU_NETWORK_DIRECTORY=$(exec "$client" start "$QEMU_NETWORK_INTERFACE" "$app_pid" "$QEMU_NETWORK_STOP" "$QEMU_NETWORK_COMPATIBILITY" 1 join) && started=1
  else
    QEMU_NETWORK_DIRECTORY=$(exec "$client" start "$QEMU_NETWORK_INTERFACE" "$app_pid" "$QEMU_NETWORK_STOP" "$QEMU_NETWORK_COMPATIBILITY" 1) && started=1
  fi
  if [[ $started != 1 ]]; then
    fail 'Bridged networking could not start. Check networking helper approval or use Set Up / Repair Networking in the launch menu.'
  fi
  case "$QEMU_NETWORK_DIRECTORY" in /private/tmp/omarchy-network.??????) ;; *) fail 'Invalid network helper response.' ;; esac
  local attempt detail=''
  for ((attempt=0; attempt<200; attempt++)); do
    if [[ -f $QEMU_NETWORK_DIRECTORY/failed ]]; then
      cat "$QEMU_NETWORK_DIRECTORY/log" >&2
      detail=$(awk 'NF { a = b; b = $0 } END { if (a != "" && b != "") print a " | " b; else if (b != "") print b }' "$QEMU_NETWORK_DIRECTORY/log" 2>/dev/null || true)
      if [[ -n $detail ]]; then
        fail "The network helper could not start: $detail"
      fi
      fail 'The network helper could not start.'
    fi
    if [[ -f $QEMU_NETWORK_DIRECTORY/ready && -S $QEMU_NETWORK_DIRECTORY/network.sock ]]; then
      QEMU_NETWORK_NETDEV="stream,id=omarchy-net,server=off,addr.type=unix,addr.path=$QEMU_NETWORK_DIRECTORY/network.sock"
      return 0
    fi
    sleep 0.1
  done
  fail 'The network helper did not become ready.'
}

qemu_network_stop() {
  [[ -n $QEMU_NETWORK_DIRECTORY ]] || return 0
  [[ -n $QEMU_NETWORK_STOP ]] && : >"$QEMU_NETWORK_STOP"
  local attempt
  for ((attempt=0; attempt<80; attempt++)); do
    [[ -f $QEMU_NETWORK_DIRECTORY/done ]] && return 0
    if [[ -f $QEMU_NETWORK_DIRECTORY/failed ]]; then
      cat "$QEMU_NETWORK_DIRECTORY/log" >&2
      return 1
    fi
    [[ ! -d $QEMU_NETWORK_DIRECTORY ]] && return 0
    sleep 0.1
  done
  echo 'Networking cleanup is still pending. Check Wi-Fi compatibility restoration before another bridged launch.' >&2
  return 1
}
