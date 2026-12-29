#!/bin/bash
#
# Builds the USB helper daemon after omarchy-usb-server and omarchy-usb-client
# have been signed, pinning the client's code-signing hash and the server's
# SHA-256. The daemon serves the helper beside it, with payloads in RESOURCES/usb.
#
#   build-daemon.sh DAEMON RESOURCES
set -euo pipefail
root=$(cd "$(dirname "$0")" && pwd -P)
daemon=${1:?daemon path required}
resources=${2:?resources directory required}
header_dir=$(mktemp -d /private/tmp/omarchy-usb-build.XXXXXX)
trap 'rm -rf "$header_dir"' EXIT
mkdir -p "$(dirname "$daemon")"
python3 - "$daemon" "$resources" "$header_dir/usb-build.h" <<'PY'
import hashlib, json, os, re, subprocess, sys
from pathlib import Path
daemon, resources = Path(sys.argv[1]).resolve(), Path(sys.argv[2]).resolve()
service = os.environ.get("OMARCHY_USB_SERVICE_NAME", "dev.tryomarchy.usb")
if not re.fullmatch(r"[A-Za-z0-9]+(?:[.][A-Za-z0-9-]+)+", service):
    raise SystemExit("Invalid USB service name")
location = os.path.relpath(resources, daemon.parent)
if not re.fullmatch(r"[A-Za-z0-9 ._/-]+", location):
    raise SystemExit("Invalid USB resources location")
values = {"USB_SERVICE_NAME": service, "USB_RESOURCES": location}
client = resources / "usb/omarchy-usb-client"
output = subprocess.run(["codesign", "-d", "--verbose=4", str(client)], check=True, capture_output=True, text=True).stderr
match = re.search(r"^CDHash=([0-9a-f]{40})$", output, re.M)
if not match:
    raise SystemExit("Missing signed USB client identity")
values["CLIENT_REQUIREMENT"] = 'cdhash H"' + match[1] + '"'
values["SERVER_SHA256"] = hashlib.sha256((resources / "usb/omarchy-usb-server").read_bytes()).hexdigest()
Path(sys.argv[3]).write_text("".join("#define " + key + " " + json.dumps(value) + "\n" for key, value in values.items()))
PY
/usr/bin/clang -O2 -Wall -Wextra -Werror -Wno-deprecated-declarations -fblocks \
  -mmacosx-version-min=15.0 -Werror=unguarded-availability-new \
  -I "$header_dir" -framework CoreFoundation -framework IOKit -framework DiskArbitration \
  -framework Security -framework SystemConfiguration \
  "$root/daemon.c" -o "$daemon"
