#!/bin/bash
set -euo pipefail
source "$(dirname "$0")/e2e/guest-clock.sh"

# Feed the two Mac readings through stdin so each date subprocess consumes one.
date() { local epoch; read -r epoch; echo "$epoch"; }
guest() { echo "$reading"; return "$ssh_status"; }
pass() { result="ok $*"; }
miss() { result="FAIL $*"; }

check() {
  local reading=$1 end=$2 ssh_status=$3 expected=$4 result=""
  check_guest_clock "the guest" <<TIMES
1798681897
$end
TIMES
  if [[ $result != "$expected"* ]]; then
    echo "guest $reading, end $end, ssh $ssh_status: expected '$expected', got '$result'" >&2
    exit 1
  fi
}

check 1798681897 1798681897 0 ok
check 1798681896 1798681897 0 ok
check 1798681898 1798681897 0 ok
check 1798681899 1798681898 0 ok
check 1798681895 1798681897 0 "FAIL the guest clock is at least 2 s behind"
check 1798681899 1798681897 0 "FAIL the guest clock is at least 2 s ahead"
check 1798895869 1798681897 0 "FAIL the guest clock is at least 213972 s ahead"
check 1798681897 1798681900 0 "FAIL unreliable"
check 1798681897 1798681896 0 "FAIL unreliable"
check 1798681897 1798681897 255 "FAIL could not read"
check "" 1798681897 0 "FAIL could not read"
check "1798681896+1" 1798681897 0 "FAIL could not read"
check 99999999999999999999999 1798681897 0 "FAIL could not read"
