"""Boot an isolated copy of the app's factory with the end-to-end harness."""

from contextlib import contextmanager
import json
import os
from pathlib import Path
import re
import select
import shlex
import socket
import subprocess
import time

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent
WORKERS = ("workload.c", "workload.h", "graphics.c", "git-diff.py")
CFLAGS = ["cc", "-std=gnu11", "-O3", "-march=armv8-a", "-Wall", "-Wextra", "-Werror",
          "-pthread", "workload.c", "graphics.c", "-lsqlite3", "-lz"]
USER = "omarchy-ci"
HOME = "/home/" + USER
BRIDGES = ["clipboard", "authentication", "camera", "battery", "timezone", "stay-awake"]
GUEST_SETTINGS = ("cpus", "total_mib", "display", "stay_awake", "kernel", "omarchy", "package", "mesa", "compiler")


def reply(stream, limit=4096, timeout=30):
    deadline = time.monotonic() + timeout
    data = b""
    while len(data) <= limit:
        if not select.select([stream], [], [], max(0, deadline - time.monotonic()))[0]:
            raise RuntimeError("Benchmark worker timed out")
        part = os.read(stream.fileno(), limit + 1 - len(data))
        if not part:
            break
        data += part
        if data.endswith(b"\n") and len(data) <= limit:
            return data[:-1].decode("ascii")
    raise RuntimeError("Incomplete or oversized worker response")


def check_desktop(record):
    keys = {*GUEST_SETTINGS, "ticks", "used_mib", "swap_mib"}
    if not isinstance(record, dict) or set(record) != keys:
        raise ValueError("Unexpected desktop report")
    if record["stay_awake"] is not True:
        raise ValueError("Omarchy’s Stay Awake setting must be on during sampling")
    for key in ("kernel", "omarchy", "package", "mesa", "compiler"):
        if not isinstance(record[key], str) or not re.fullmatch(r"[a-zA-Z0-9._:+~-]{1,96}", record[key]):
            raise ValueError(f"Invalid guest {key}")
    ticks, display = record["ticks"], record["display"]
    if not (isinstance(ticks, list) and len(ticks) == 8 and
            all(type(t) is int and 0 <= t < 2**64 for t in ticks) and
            isinstance(display, list) and len(display) == 4 and
            all(type(v) in (float, int) and 0 < v <= 65536 for v in display) and
            type(record["cpus"]) is int and 1 <= record["cpus"] <= 1024):
        raise ValueError("Invalid guest CPU or display")
    if not all(type(v) in (float, int) and 0 <= v < 2**32
               for v in (record["used_mib"], record["total_mib"], record["swap_mib"])):
        raise ValueError("Invalid guest memory")
    if record["used_mib"] > record["total_mib"]:
        raise ValueError("Invalid guest memory usage")
    return record


def child_pids(parent):
    try:
        return subprocess.check_output(["pgrep", "-P", str(parent)], text=True).split()
    except subprocess.CalledProcessError as error:
        if error.returncode == 1:
            return []
        raise


def processes(helper_pid, qmp):
    launcher = (qmp.parent / ".run-qemu-gpu.owner").read_text().strip().split(":")[-1]
    if not launcher.isdecimal() or launcher not in child_pids(helper_pid):
        raise RuntimeError("The launcher is missing or belongs to another session")
    qemu = int((qmp.parent / ".qemu.pid").read_text())
    pids = {"helper": helper_pid, "launcher": int(launcher), "qemu": qemu}
    children = child_pids(launcher)
    if str(qemu) not in children:
        raise RuntimeError("QEMU is missing or belongs to another launcher")
    for row in subprocess.check_output(["ps", "-ww", "-o", "pid=,command=", "-p",
                                        ",".join(children)], text=True).splitlines():
        match = re.match(r"\s*(\d+) .*omarchy-vm-helper --bridge-(?:native-)?([a-z-]+) " + str(qemu) + " ", row)
        if match:
            pids[match[2]] = int(match[1])
            continue
        waiter = re.match(r"\s*(\d+) .*omarchy-vm-helper --wait-for-session-event(?: .*)? " + str(qemu) + r"(?: |$)", row)
        if waiter:
            pids["session-waiter"] = int(waiter[1])
    for name in BRIDGES + ["audio", "guest-status"]:
        if name not in pids:
            raise RuntimeError(f"Missing {name} bridge")
    return pids


class VM:
    def __init__(self, app, directory, fullscreen):
        self.app = app
        self.fullscreen = fullscreen
        self.work = directory / "vm"
        self.env = {k: v for k, v in os.environ.items() if not k.startswith(("OMARCHY_", "TRYOMARCHY_"))}
        subprocess.run([ROOT / "tests/e2e/run.sh", "--app", app, "--out", directory / "logs",
                        "--prepare-in", self.work], check=True, env=self.env, stdout=subprocess.DEVNULL)
        self.env.update(OMARCHY_QEMU_GPU_STATE_ROOT=str(self.work / "state"),
                        OMARCHY_QEMU_GPU_IMMERSIVE="1" if fullscreen else "0",
                        OMARCHY_QEMU_GPU_SHARED_FOLDER=str(self.work / "share"))
        self.ssh = ["ssh", "-F", "/dev/null", "-i", str(self.work / "ssh-key"),
                    "-o", "IdentitiesOnly=yes", "-o", "BatchMode=yes", "-o", "ConnectTimeout=3",
                    "-o", "StrictHostKeyChecking=accept-new", "-o", "LogLevel=ERROR",
                    "-o", "HostKeyAlias=try-omarchy-benchmark", "-o", f'UserKnownHostsFile="{self.work}/known_hosts"']

    def user(self, command):
        return [*self.ssh, "-p", str(self.port), "root@127.0.0.1",
                shlex.join(["runuser", "-u", USER, "--", "sh", "-ec", f"cd {HOME} && {command}"])]

    def prepare(self):
        archive = subprocess.check_output(["/usr/bin/tar", "--no-xattrs", "--no-mac-metadata", "-cf", "-",
                                           *WORKERS, "guest.py"], cwd=HERE)
        compile_cmd = shlex.join([*CFLAGS, "-lEGL", "-lGL", "-o", "worker"])
        command = "tar -xf - && omarchy-toggle-idle stay-awake >/dev/null && " + compile_cmd
        subprocess.run(self.user(command), input=archive, check=True, timeout=90)

    def desktop(self):
        with subprocess.Popen(self.user("python3 guest.py"), stdout=subprocess.PIPE) as process:
            try:
                record = reply(process.stdout, timeout=15)
                if process.wait(timeout=5):
                    raise RuntimeError("Guest desktop check failed")
                return check_desktop(json.loads(record))
            finally:
                if process.poll() is None:
                    process.kill()

    @contextmanager
    def boot(self):
        config = {"version": 1, "productName": "Try Omarchy", "storageRoot": str(self.work / "state"),
                  "network": "shared", "bridges": BRIDGES}
        log = self.work / "launch.log"
        events = self.work / "events"
        with socket.socket() as sock:
            sock.bind(("127.0.0.1", 0))
            self.port = sock.getsockname()[1]
        self.env["OMARCHY_QEMU_GPU_PORT_FORWARDS"] = f"tcp:{self.port}:22"
        started = time.monotonic()
        with log.open("wb") as stream, events.open("wb") as output, subprocess.Popen(
                [self.app / "Contents/MacOS/omarchy-vm-helper", "--run-vm"], env=self.env,
                stdin=subprocess.PIPE, stdout=output, stderr=stream) as helper:
            try:
                helper.stdin.write((json.dumps(config) + "\n").encode())
                helper.stdin.flush()
                probe = self.user('test -S /run/user/$(id -u)/hypr/*/.socket.sock')
                while time.monotonic() - started < 600 and helper.poll() is None:
                    if subprocess.run(probe, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                                      timeout=12).returncode == 0:
                        break
                    time.sleep(1)
                else:
                    raise RuntimeError("Try failed to reach the desktop")
                self.boot_seconds = time.monotonic() - started
                with log.open("rb") as diagnostic:
                    ready = re.search(rb"\[qemu-gpu\] Ready\. QMP: (/tmp/omarchy-qemu-gpu\.\w+/qmp.sock)",
                                      diagnostic.read(65536))
                if not ready:
                    raise RuntimeError("The launcher did not publish its QMP socket")
                self.qmp = Path(ready[1].decode())
                self.helper_pid = helper.pid
                yield
            finally:
                try:
                    helper.stdin.close()
                except BrokenPipeError:
                    pass
                try:
                    helper.wait(timeout=90)
                except subprocess.TimeoutExpired:
                    helper.terminate()
                    try:
                        helper.wait(timeout=15)
                    except subprocess.TimeoutExpired:
                        helper.kill()
                    raise RuntimeError("Timed out shutting down the test VM")
            lines = events.read_bytes().splitlines()
            last = json.loads(lines[-1]) if lines else {}
            if (helper.returncode or last.get("event") != "exited" or last.get("status") != 0 or
                    subprocess.run(["grep", "-aq", "context error reported", log]).returncode != 1):
                raise RuntimeError("Unclean exit or VirGL context error")
