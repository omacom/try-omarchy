"""Report only the disposable desktop's numeric counters and software versions."""

import json
import os
from pathlib import Path
import subprocess


def output(*args):
    return subprocess.check_output(args, text=True, timeout=5).strip()


runtime = Path(f"/run/user/{os.getuid()}")
socket, = (runtime / "hypr").glob("*/.socket.sock")
os.environ.update(XDG_RUNTIME_DIR=str(runtime), HYPRLAND_INSTANCE_SIGNATURE=socket.parent.name)
monitor, = json.loads(output("hyprctl", "monitors", "-j"))
layers = output("hyprctl", "layers", "-j")
if (monitor["disabled"] or not monitor["dpmsStatus"] or
        json.loads(output("hyprctl", "clients", "-j")) or
        '"omarchy-bar"' not in layers or '"omarchy-background"' not in layers or
        Path("/var/lib/omarchy/provisioning/pending").exists()):
    raise SystemExit("Expected a provisioned, empty desktop with the display on")
if output("findmnt", "-rn", "-o", "FSTYPE", "--mountpoint", "/mnt/mac") not in ("virtiofs", "9p"):
    raise SystemExit("Expected a Mac share on /mnt/mac")
memory = {line.split(":")[0]: int(line.split()[1])
          for line in Path("/proc/meminfo").read_text().splitlines()}
print(json.dumps({
    "cpus": os.cpu_count(),
    "ticks": list(map(int, Path("/proc/stat").read_text().splitlines()[0].split()[1:9])),
    "total_mib": memory["MemTotal"] / 1024,
    "used_mib": (memory["MemTotal"] - memory["MemAvailable"]) / 1024,
    "swap_mib": (memory["SwapTotal"] - memory["SwapFree"]) / 1024,
    "display": [monitor[k] for k in ("width", "height", "scale", "refreshRate")],
    "stay_awake": json.loads(output("omarchy-toggle-idle", "status"))["enabled"],
    "kernel": os.uname().release,
    "omarchy": output("pacman", "-Q", "omarchy-dev").split()[1],
    "package": output("pacman", "-Q", "try-omarchy").split()[1],
    "mesa": output("pacman", "-Q", "mesa").split()[1],
    "compiler": output("cc", "-dumpfullversion")
}))
