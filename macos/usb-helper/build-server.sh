#!/bin/bash
set -euo pipefail
root=$(cd "$(dirname "$0")" && pwd -P)
output=${1:?output binary path required}
libusb_root=${2:?libusb root required}
usbredir_root=${3:?usbredir root required}
mkdir -p "$(dirname "$output")"
/usr/bin/clang -O2 -Wall -Wextra -Werror -Wno-deprecated-declarations \
  -mmacosx-version-min=15.0 -Werror=unguarded-availability-new \
  -I "$libusb_root/include/libusb-1.0" \
  -I "$usbredir_root/include" \
  "$root/server.c" \
  "$usbredir_root/lib/libusbredirhost.a" \
  "$usbredir_root/lib/libusbredirparser.a" \
  "$libusb_root/lib/libusb-1.0.a" \
  -framework CoreFoundation -framework IOKit -framework DiskArbitration -framework Security -lobjc \
  -o "$output"
