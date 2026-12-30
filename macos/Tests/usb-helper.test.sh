#!/bin/bash
set -euo pipefail
root=$(cd "$(dirname "$0")/../usb-helper" && pwd -P)
output=$(mktemp -d /private/tmp/omarchy-usb-unit.XXXXXX)
trap 'rm -rf "$output"' EXIT

/usr/bin/clang -Wall -Wextra -Werror -Wno-deprecated-declarations -mmacosx-version-min=15.0 \
  "$root/usb-safety.test.c" -o "$output/usb-safety-test"
"$output/usb-safety-test"

mkdir -p "$output/Contents/Resources/usb" "$output/Contents/Resources/runtime/bin" "$output/Contents/MacOS"
OMARCHY_USB_SERVICE_NAME=dev.tryomarchy.test.usb \
  bash "$root/build-client.sh" "$output/Contents/Resources/usb"
# Stand-in server binary for daemon pinning verification (the real server links usbredir/libusb in runtime build).
printf 'int main(void) { return 0; }\n' >"$output/stub-server.c"
/usr/bin/clang -mmacosx-version-min=15.0 "$output/stub-server.c" -o "$output/Contents/Resources/usb/omarchy-usb-server"
codesign --force --sign - "$output/Contents/Resources/usb/omarchy-usb-client"
codesign --force --sign - "$output/Contents/Resources/usb/omarchy-usb-server"

daemon="$output/Contents/MacOS/omarchy-usb-daemon"
OMARCHY_USB_SERVICE_NAME=dev.tryomarchy.test.usb \
  bash "$root/build-daemon.sh" "$daemon" "$output/Contents/Resources"

if "$daemon"; then
  echo 'usb-helper.test: daemon accepted an unprivileged launch' >&2
  exit 1
fi
refuses() {
  if "$daemon" check 2>/dev/null; then
    echo "usb-helper.test: the daemon's check accepted $1" >&2
    exit 1
  fi
}
refuses 'a runtime without the helper beside it'
install -m 0755 /usr/bin/true "$output/Contents/MacOS/omarchy-vm-helper"
[[ $("$daemon" check) == dev.tryomarchy.test.usb ]] || {
  echo 'usb-helper.test: the daemon did not accept the runtime it was built with' >&2
  exit 1
}

cp "$output/Contents/Resources/usb/omarchy-usb-client" "$output/client.signed"
codesign --force --sign - --identifier dev.tryomarchy.resigned "$output/Contents/Resources/usb/omarchy-usb-client"
refuses 'a re-signed client'
cp "$output/client.signed" "$output/Contents/Resources/usb/omarchy-usb-client"

cp "$output/Contents/Resources/usb/omarchy-usb-server" "$output/server.built"
printf x >>"$output/Contents/Resources/usb/omarchy-usb-server"
refuses 'a changed server'
cp "$output/server.built" "$output/Contents/Resources/usb/omarchy-usb-server"
"$daemon" check >/dev/null

mv "$output/Contents/Resources" "$output/resources.moved"
if "$daemon" check 2>"$output/check.err" || ! grep -q 'USB runtime is not at' "$output/check.err"; then
  echo 'usb-helper.test: the daemon did not say its USB runtime is missing' >&2
  exit 1
fi
mv "$output/resources.moved" "$output/Contents/Resources"

if "$output/Contents/Resources/usb/omarchy-usb-client" invalid; then
  echo 'usb-helper.test: invalid client invocation accepted' >&2
  exit 1
fi

echo 'usb-helper.test: PASS'
