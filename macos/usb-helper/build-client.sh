#!/bin/bash
set -euo pipefail
root=$(cd "$(dirname "$0")" && pwd -P)
output=${1:?output directory required}
service=${OMARCHY_USB_SERVICE_NAME:-dev.tryomarchy.usb}
[[ $service =~ ^[A-Za-z0-9]+(\.[A-Za-z0-9-]+)+$ ]] || {
  echo "Invalid USB service name: $service" >&2
  exit 1
}
mkdir -p "$output"
/usr/bin/clang -O2 -Wall -Wextra -Werror -Wno-deprecated-declarations -fblocks \
  -mmacosx-version-min=15.0 -Werror=unguarded-availability-new \
  "-DUSB_SERVICE_NAME=\"$service\"" \
  "$root/client.c" -o "$output/omarchy-usb-client"
