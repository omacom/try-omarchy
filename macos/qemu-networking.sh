#!/bin/bash
# Sourced by the sealed launcher. NAT never invokes privileged code.
QEMU_NETWORK_DIRECTORY=''
QEMU_NETWORK_STOP=''
QEMU_NETWORK_HOST_ISOLATION=0
QEMU_NETWORK_HOST_ALLOW=''
QEMU_NETWORK_USER_OPTIONS=''
QEMU_NETWORK_HOST_ALLOW_MAX_RULES=32
QEMU_NETWORK_HOST_ALLOW_MAX_INPUT_BYTES=4096

qemu_network_validate() {
  QEMU_NETWORK_MODE=${OMARCHY_NETWORK_MODE:-nat}
  QEMU_NETWORK_INTERFACE=${OMARCHY_NETWORK_INTERFACE:-}
  QEMU_NETWORK_COMPATIBILITY=${OMARCHY_NETWORK_WIFI_COMPATIBILITY:-0}
  QEMU_NETWORK_SSH=${OMARCHY_NETWORK_BRIDGED_SSH:-0}
  QEMU_NETWORK_HOST_ISOLATION=${OMARCHY_NETWORK_HOST_ISOLATION:-0}
  QEMU_NETWORK_HOST_ALLOW=${OMARCHY_NETWORK_HOST_ALLOW:-}
  QEMU_NETWORK_USER_OPTIONS=''
  case "$QEMU_NETWORK_MODE" in nat|bridged) ;; *) fail 'Network mode must be NAT or Bridged.' ;; esac
  case "$QEMU_NETWORK_HOST_ISOLATION" in 0|1) ;; *) fail 'Host isolation must be 0 or 1.' ;; esac
  if [[ $QEMU_NETWORK_MODE == bridged ]]; then
    [[ $QEMU_NETWORK_INTERFACE =~ ^[A-Za-z][A-Za-z0-9]{0,31}$ ]] || fail 'Choose an available bridge interface.'
    case "$QEMU_NETWORK_COMPATIBILITY:$QEMU_NETWORK_SSH" in 0:0|0:1|1:0|1:1) ;; *) fail 'Invalid bridged networking options.' ;; esac
    [[ $QEMU_NETWORK_HOST_ISOLATION == 0 ]] || fail 'Host isolation applies only in NAT mode.'
    [[ -z $QEMU_NETWORK_HOST_ALLOW ]] || fail 'Host isolation applies only in NAT mode.'
  elif [[ $QEMU_NETWORK_HOST_ISOLATION == 1 ]]; then
    qemu_network_parse_host_allow "$QEMU_NETWORK_HOST_ALLOW" || fail "$QEMU_NETWORK_HOST_ALLOW_ERROR"
    QEMU_NETWORK_USER_OPTIONS=',host-isolation=on'
    local remaining=$QEMU_NETWORK_HOST_ALLOW_CANONICAL
    local rule
    while [[ -n $remaining ]]; do
      rule=${remaining%%;*}
      QEMU_NETWORK_USER_OPTIONS+=",hostallow=$rule"
      if [[ $remaining == *';'* ]]; then
        remaining=${remaining#*;}
      else
        remaining=''
      fi
    done
  elif [[ -n $QEMU_NETWORK_HOST_ALLOW ]]; then
    fail 'Host allow rules require host isolation.'
  fi
}

qemu_network_parse_host_allow() {
  local input=${1-}
  local remaining=''
  local rule=''
  local protocol=''
  local port_text=''
  local port=0
  local count=0
  local final=0
  local key=''
  local seen='|'
  local LC_ALL=C

  QEMU_NETWORK_HOST_ALLOW_CANONICAL=''
  QEMU_NETWORK_HOST_ALLOW_ERROR=''
  if ((${#input} > QEMU_NETWORK_HOST_ALLOW_MAX_INPUT_BYTES)); then
    QEMU_NETWORK_HOST_ALLOW_ERROR="host-allow configuration exceeds $QEMU_NETWORK_HOST_ALLOW_MAX_INPUT_BYTES bytes"
    return 1
  fi
  [[ -n $input ]] || return 0

  remaining=$input
  while :; do
    count=$((count + 1))
    if ((count > QEMU_NETWORK_HOST_ALLOW_MAX_RULES)); then
      QEMU_NETWORK_HOST_ALLOW_ERROR="host-allow configuration has more than $QEMU_NETWORK_HOST_ALLOW_MAX_RULES rules"
      return 1
    fi
    if [[ $remaining == *';'* ]]; then
      rule=${remaining%%;*}
      remaining=${remaining#*;}
      final=0
    else
      rule=$remaining
      remaining=''
      final=1
    fi
    if [[ -z $rule ]]; then
      QEMU_NETWORK_HOST_ALLOW_ERROR="host-allow rule $count is empty"
      return 1
    fi
    if [[ ! $rule =~ ^(tcp|udp):([0-9]+)$ ]]; then
      QEMU_NETWORK_HOST_ALLOW_ERROR="host-allow rule $count must use protocol:port"
      return 1
    fi
    protocol=${BASH_REMATCH[1]}
    port_text=${BASH_REMATCH[2]}
    if [[ $port_text == 0?* ]]; then
      QEMU_NETWORK_HOST_ALLOW_ERROR="host-allow rule $count ports must use canonical decimal without leading zeroes"
      return 1
    fi
    if ((${#port_text} > 5)); then
      QEMU_NETWORK_HOST_ALLOW_ERROR="host-allow rule $count port must be 1...65535"
      return 1
    fi
    port=$((10#$port_text))
    if ((port < 1 || port > 65535)); then
      QEMU_NETWORK_HOST_ALLOW_ERROR="host-allow rule $count port must be 1...65535"
      return 1
    fi
    key="$protocol:$port"
    case "$seen" in
      *"|$key|"*)
        QEMU_NETWORK_HOST_ALLOW_ERROR="host-allow rule $count duplicates $protocol port $port"
        return 1
        ;;
    esac
    seen="${seen}${key}|"
    if [[ -n $QEMU_NETWORK_HOST_ALLOW_CANONICAL ]]; then
      QEMU_NETWORK_HOST_ALLOW_CANONICAL+=';'
    fi
    QEMU_NETWORK_HOST_ALLOW_CANONICAL+="$protocol:$port"
    ((final)) && break
  done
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

qemu_network_start() {
  [[ $QEMU_NETWORK_MODE == bridged ]] || return 0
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
  if ! QEMU_NETWORK_DIRECTORY=$(exec "$client" start "$QEMU_NETWORK_INTERFACE" "$app_pid" "$QEMU_NETWORK_STOP" "$QEMU_NETWORK_COMPATIBILITY" 1); then
    fail 'Bridged networking could not start. Check networking helper approval or use Set Up / Repair Networking in the launch menu.'
  fi
  case "$QEMU_NETWORK_DIRECTORY" in /private/tmp/omarchy-network.??????) ;; *) fail 'Invalid network helper response.' ;; esac
  local attempt
  for ((attempt=0; attempt<200; attempt++)); do
    if [[ -f $QEMU_NETWORK_DIRECTORY/failed ]]; then
      cat "$QEMU_NETWORK_DIRECTORY/log" >&2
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
