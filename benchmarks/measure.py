"""Sample the whole Mac and only the processes belonging to this run."""

from contextlib import contextmanager
import ctypes
import importlib
import re
import socket
import socketserver
import subprocess
import sys
import threading
import time

from vm import CFLAGS, GUEST_SETTINGS, HERE, HOME, ROOT, reply

sys.path.insert(0, str(ROOT / "scripts"))
profile = importlib.import_module("profile-process")
CASES = ("cpu", "parallel", "archive", "copy", "chase", "sqlite", "files", "shared", "git", "git_shared", "write", "read",
         "tcp", "bulk", "draw", "upload")
SHARED = {"shared": "files", "git_shared": "git"}
GRAPHICS = {"draw", "upload"}


def compile_native(directory):
    subprocess.run([*CFLAGS, "-framework", "OpenGL", "-o", directory / "worker"], cwd=HERE, check=True)
    subprocess.run(["cc", "-O2", "-fobjc-arc", "-dynamiclib", "gpu.m", "-framework", "Foundation",
                    "-framework", "IOKit", "-framework", "CoreGraphics", "-o", directory / "gpu.dylib"],
                   cwd=HERE, check=True)


def difference(before, after):
    if before is None or after is None or after < before:
        return None
    return after - before


class Host:
    def __init__(self, directory):
        self.read = profile.darwin_reader()
        self.system, self.modulus = profile.system_reader("Darwin")
        sensors = ctypes.CDLL(str(directory / "gpu.dylib"))
        self.locked = sensors.screen_locked
        self.asleep = sensors.display_asleep
        self.geometry = sensors.window_geometry
        self.geometry.argtypes = [ctypes.c_int, ctypes.POINTER(ctypes.c_int)]
        self.window = None
        self.display_state = None
        self.gpu = sensors.sample_gpu
        self.gpu.argtypes = [ctypes.c_int, ctypes.POINTER(ctypes.c_int)]
        self.gpu.restype = ctypes.c_int64
        self.identities = {}

    def check_session(self, qemu=None):
        result = subprocess.run(["pgrep", "-x", "Try Omarchy"], text=True, stdout=subprocess.PIPE)
        if result.returncode not in (0, 1):
            raise RuntimeError("Could not check for other Try VMs")
        running = {int(pid) for pid in result.stdout.split()}
        if running - {qemu}:
            raise RuntimeError("Another Try VM is running. Repeat the benchmark when it has stopped.")
        if qemu is not None and qemu not in running:
            raise RuntimeError("Could not find the benchmark VM")

    def check_display(self):
        state = {key: bool(value) if value >= 0 else None
                 for key, value in (("mac_locked", self.locked()), ("display_asleep", self.asleep()))}
        if self.display_state is not None and state != self.display_state:
            raise RuntimeError("Mac lock or display sleep state changed during measurement")
        self.display_state = state
        return state

    def check_window(self, pid, fullscreen, guest_display=None):
        sizes = (ctypes.c_int * 6)()
        covers_screen = self.geometry(pid, sizes)
        if covers_screen < 0:
            raise RuntimeError("The Try window is not on screen")
        if bool(covers_screen) != fullscreen:
            raise RuntimeError("The Try window did not reach the requested display mode")
        if fullscreen and guest_display and guest_display[:2] != sizes[4:]:
            raise RuntimeError(f"Full-screen guest size {guest_display[:2]} differs from Mac display {sizes[4:]}")
        window = {"frame_points": sizes[:2], "display_points": sizes[2:4], "display_pixels": sizes[4:]}
        if self.window is not None and window != self.window:
            raise RuntimeError("The Try window or Mac display changed size")
        self.window = window
        return window

    def snapshot(self, pids):
        device = ctypes.c_int()
        gpu = self.gpu(pids.get("qemu", pids.get("native", 0)), ctypes.byref(device))
        processes = {name: self.read(pid) for name, pid in pids.items()}
        for name, record in processes.items():
            if name != "native" and self.identities.setdefault(name, record["identity"]) != record["identity"]:
                raise RuntimeError(f"{name} restarted during the benchmark")
        return {
            "time": time.monotonic(),
            "system": self.system(),
            "gpu_ns": gpu if gpu >= 0 else None,
            "device_percent": device.value if 0 <= device.value <= 100 else None,
            "processes": processes,
        }

    def interval(self, before, after):
        seconds = after["time"] - before["time"]
        if seconds <= 0 or before["processes"].keys() != after["processes"].keys():
            raise RuntimeError("Invalid process interval")
        cpu = {}
        footprint = {}
        counters = ("disk_read_bytes", "disk_written_bytes", "interrupt_wakeups", "package_idle_wakeups", "pageins")
        totals = dict.fromkeys(counters, 0)
        for name, end in after["processes"].items():
            start = before["processes"][name]
            if start["identity"] != end["identity"]:
                raise RuntimeError(f"{name} restarted during the benchmark")
            cpu[name] = end["cpu_seconds"] - start["cpu_seconds"]
            if name in ("launcher", "native"):
                cpu[name + "_children"] = end["reaped_cpu_seconds"] - start["reaped_cpu_seconds"]
                for key in ("interrupt_wakeups", "package_idle_wakeups", "pageins"):
                    totals[key] += end["reaped_" + key] - start["reaped_" + key]
            footprint[name] = end["physical_footprint_mib"]
            for key in counters:
                totals[key] += end[key] - start[key]
        if any(value < 0 for value in (*cpu.values(), *totals.values())):
            raise RuntimeError("Host accounting counter went backwards")
        gpu_ns = difference(before["gpu_ns"], after["gpu_ns"])
        return {
            "seconds": seconds,
            "system_cpu_percent": profile.system_percent(before["system"], after["system"], self.modulus),
            "system_gpu_percent": after["device_percent"],
            "gpu_ms": gpu_ns / 1e6 if gpu_ns is not None else None,
            "cpu_ms": sum(cpu.values()) * 1000,
            "cpu_seconds_by_process": cpu,
            "footprint_mib_by_process": footprint,
            **totals,
        }


def idle(host, seconds, pids, monitor=None, vm=None):
    host.check_session(pids.get("qemu"))
    if vm:
        first = vm.desktop()
        host.check_window(pids["qemu"], vm.fullscreen, first["display"])
    intervals = []
    display = host.check_display()
    previous = host.snapshot(pids)
    started = previous["time"]
    for i in range(1, seconds + 1):
        time.sleep(max(0, started + i - time.monotonic()))
        if monitor:
            monitor.check()
        if vm:
            host.check_window(pids["qemu"], vm.fullscreen)
        host.check_display()
        current = host.snapshot(pids)
        interval = host.interval(previous, current)
        if not 0.5 < interval["seconds"] < 1.5:
            raise RuntimeError("Interrupted idle sample")
        intervals.append(interval)
        previous = current
        if i % 30 == 0 or i == seconds:
            host.check_session(pids.get("qemu"))
    result = {"intervals": intervals, **display}
    if vm:
        last = vm.desktop()
        result["mac_window"] = host.check_window(pids["qemu"], vm.fullscreen, last["display"])
        if any(first[k] != last[k] for k in GUEST_SETTINGS):
            raise RuntimeError("The guest configuration changed during sampling")
        result["guest_start"] = first
        result["guest_end"] = last
    return result


class Echo(socketserver.BaseRequestHandler):
    def handle(self):
        self.request.settimeout(10)
        self.request.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
        while True:
            data = self.request.recv(65536)
            if not data:
                return
            self.request.sendall(data)


@contextmanager
def echo_server():
    with socketserver.ThreadingTCPServer(("127.0.0.1", 0), Echo) as server:
        server.daemon_threads = True
        thread = threading.Thread(target=server.serve_forever, args=(0.1,), daemon=True)
        thread.start()
        try:
            yield server.server_address[1]
        finally:
            server.shutdown()
            thread.join()


def validate_trial(case, trial):
    wall, cpu, check, frames = (trial[k] for k in ("wall_ns", "cpu_ns", "check", "frames_ns"))
    if not (isinstance(frames, list) and len(frames) == (120 if case in GRAPHICS else 0) and
            all(type(n) is int for n in (wall, cpu, check, *frames)) and
            0 < wall <= 30e9 and 0 <= cpu <= 30e9 * 128 and 0 <= check < 2**64 and
            all(n > 0 for n in frames) and (not frames or sum(frames) == wall)):
        raise ValueError(f"Invalid {case} timing")
    if "host" in trial and not 0 < wall / 1e9 <= trial["host"]["seconds"] + 0.001:
        raise ValueError(f"{case} took longer than the host interval")
    return trial


def parse_trial(case, line):
    fields = line.split(" ")
    if len(fields) < 3 or any(not re.fullmatch(r"[0-9]{1,20}", field) for field in fields):
        raise ValueError(f"Malformed {case} trial")
    wall, cpu, check, *frames = map(int, fields)
    return validate_trial(case, {"wall_ns": wall, "cpu_ns": cpu, "check": check, "frames_ns": frames})


def workload(host, case, repeats, directory, port, pids, vm=None, monitor=None):
    operation = SHARED.get(case, case)
    args = [operation]
    if case in ("tcp", "bulk"):
        args += ["10.0.2.2" if vm else "127.0.0.1", str(port)]
    if vm:
        cwd = "/mnt/mac" if case in SHARED else HOME
        worker = f"python3 {HOME}/git-diff.py" if operation == "git" else f"{HOME}/worker " + " ".join(args)
        command = vm.user(f"cd {cwd} && exec {worker}")
    elif operation == "git":
        command = [sys.executable, HERE / "git-diff.py"]
    else:
        command = [directory / "worker", *args]
    with subprocess.Popen(command, cwd=directory, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                          bufsize=0) as worker:
        try:
            selected = pids if vm else {"native": worker.pid}
            header = reply(worker.stdout, timeout=90 if operation == "git" else 30)
            if not re.fullmatch(r"ready [a-zA-Z0-9+:.(),_ /-]{1,160}", header):
                raise ValueError(f"Invalid {case} worker header")
            trials = []
            expected = None
            for n in range(repeats + 2):
                if monitor:
                    monitor.check()
                host.check_display()
                before = host.snapshot(selected)
                worker.stdin.write(b"\n")
                trial = parse_trial(case, reply(worker.stdout))
                interval = host.interval(before, host.snapshot(selected))
                if operation == "git" and not vm:
                    interval["footprint_mib_by_process"] = {}
                if expected is not None and trial["check"] != expected:
                    raise ValueError(f"{case} changed its result between trials")
                expected = trial["check"]
                if n >= 2:
                    trials.append(validate_trial(case, {**trial, "host": interval}))
            worker.stdin.close()
            if worker.wait(timeout=30):
                raise RuntimeError(f"{case} verification failed")
            if monitor:
                monitor.check()
            host.check_display()
            return {"detail": header[6:], "trials": trials}
        finally:
            if worker.poll() is None:
                worker.kill()


def run_suite(host, label, repeats, directory, pids=None, vm=None, monitor=None):
    results = {}
    print(label, end="", flush=True)
    with echo_server() as port:
        for case in CASES:
            if case in SHARED and not vm:
                continue
            host.check_session(pids["qemu"] if vm else None)
            if vm:
                host.check_window(pids["qemu"], vm.fullscreen)
            print(f"  {case}", end="", flush=True)
            results[case] = workload(host, case, repeats, directory, port, pids, vm, monitor)
    host.check_session(pids["qemu"] if vm else None)
    if vm:
        host.check_window(pids["qemu"], vm.fullscreen)
    print(flush=True)
    return results
