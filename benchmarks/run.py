#!/usr/bin/env python3
"""Compare the same work on macOS and a fresh Try Omarchy desktop."""

import argparse
import datetime
import hashlib
import json
import os
from pathlib import Path
import platform
import plistlib
import shutil
import signal
import subprocess
import sys
import tempfile
import time

from measure import Host, compile_native, idle, profile, run_suite
from report import combined_markdown, compare, markdown, summarize
from vm import HERE, ROOT, VM, WORKERS, processes


def build_digest(contents):
    digest = hashlib.sha256()
    for folder in ("MacOS", "Resources/runtime", "Resources/scripts", "Resources/firmware", "Resources/guest-packages"):
        for path in sorted((contents / folder).rglob("*")):
            if path.is_file():
                digest.update(bytes(path.relative_to(contents)) + b"\0")
                digest.update(hashlib.sha256(path.read_bytes()).digest())
    return digest.hexdigest()


def environment(directory, app):
    sources = [HERE / name for name in WORKERS]
    harness = [HERE / name for name in ("run.py", "measure.py", "vm.py", "guest.py", "gpu.m")]
    harness.append(ROOT / "scripts/profile-process.py")
    host = {
        "chip": subprocess.check_output(["sysctl", "-n", "machdep.cpu.brand_string"], text=True).strip(),
        "macos": platform.mac_ver()[0],
        "cpus": os.cpu_count(),
        "memory_mib": int(subprocess.check_output(["sysctl", "-n", "hw.memsize"])) // 2**20,
        "free_disk_mib": shutil.disk_usage(directory).free // 2**20,
        "compiler": subprocess.check_output(["cc", "--version"], text=True).splitlines()[0],
    }
    info = {"host": host, "workload_sha256": hashlib.sha256(b"".join(s.read_bytes() for s in sources)).hexdigest()}
    info["harness_sha256"] = hashlib.sha256(b"".join(s.read_bytes() for s in harness)).hexdigest()
    if app:
        plist = plistlib.loads((app / "Contents/Info.plist").read_bytes())
        factory = json.loads((app / "Contents/Resources/guest/factory.json").read_text())
        info["app"] = plist.get("TryOmarchyBuildDescribe", plist["CFBundleShortVersionString"])
        info["build_sha256"] = build_digest(app / "Contents")
        info["factory_sha256"] = factory["compressed"]["sha256"]
    return info


def collect(args, directory):
    host_info = environment(directory, None if args.native_only else args.app)
    compile_native(directory)
    host = Host(directory)
    host.check_session()
    if not args.native_only:
        display = host.check_display()
        if args.fullscreen and (display["mac_locked"] is not False or display["display_asleep"] is not False):
            raise RuntimeError("Unlock the Mac and keep its display awake before running in full screen")
        if display["mac_locked"]:
            print("Mac locked. Measuring a background session.")
        print("Preparing a disposable VM and building the guest worker on first boot")
        vm = VM(args.app.resolve(), directory, args.fullscreen)
        with vm.boot():
            vm.prepare()
    result = {
        "format": 1,
        "started_utc": datetime.datetime.now(datetime.timezone.utc).isoformat(),
        "trials": 0 if args.idle_only else args.trials,
        "settle_seconds": args.settle,
        "idle_seconds": args.seconds,
        "fullscreen": args.fullscreen,
        **host_info,
    }
    if not args.idle_only:
        print(f"Sampling macOS with Try stopped ({args.seconds}s)")
        result["mac_idle"] = idle(host, args.seconds, {})
        result["before"] = run_suite(host, "Native macOS", args.trials, directory)
        if args.native_only:
            return result

    print("Starting the provisioned VM")
    with vm.boot():
        result["boot_seconds"] = vm.boot_seconds
        with profile.QMPStatus(vm.qmp) as monitor:
            print(f"Settling the desktop ({args.settle}s)")
            time.sleep(args.settle)
            monitor.check()
            pids = processes(vm.helper_pid, vm.qmp)
            print(f"Sampling Try idle ({args.seconds}s)")
            result["try_idle"] = idle(host, args.seconds, pids, monitor, vm)
            if args.idle_only:
                monitor.check()
                return result
            result["try"] = run_suite(host, "Try Omarchy", args.trials, directory, pids, vm, monitor)
            print(f"Settling and sampling after work ({args.settle}s + {args.seconds}s)")
            time.sleep(args.settle)
            result["try_after"] = idle(host, args.seconds, pids, monitor, vm)
            monitor.check()
    print(f"Sampling macOS again with Try stopped ({args.seconds}s)")
    result["mac_after"] = idle(host, args.seconds, {})
    result["after"] = run_suite(host, "Native macOS again", args.trials, directory)
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--compare", nargs=2, type=Path, metavar=("BEFORE", "AFTER"),
                      help="compare two results.json files without starting Try")
    mode.add_argument("--combine", nargs="+", type=Path, metavar="RUN",
                      help="pool repeated runs on the same setup and show the observed range")
    mode.add_argument("--idle-only", action="store_true", help="measure just the settled Try desktop")
    mode.add_argument("--native-only", action="store_true", help="run just the Mac half without Docker or Try")
    parser.add_argument("--app", type=Path, default=ROOT / "dist/app.noindex/Try Omarchy.app")
    parser.add_argument("--fullscreen", action="store_true", help="open Try in immersive full screen")
    parser.add_argument("--quick", action="store_true", help="smoke test with three trials and short idle windows")
    parser.add_argument("--trials", type=int, default=12, help="timed trials per phase (default 12)")
    parser.add_argument("--seconds", type=int, default=60, help="seconds per idle window (default 60)")
    parser.add_argument("--settle", type=int, default=60, help="seconds to leave the VM alone before sampling")
    parser.add_argument("--out", type=Path, help="new report directory (default dist/benchmarks/<UTC>)")
    args = parser.parse_args()
    if args.compare or args.combine:
        try:
            runs = [json.loads(path.read_text()) for path in args.compare or args.combine]
            print(compare(*runs) if args.compare else combined_markdown(runs))
        except (ValueError, KeyError, TypeError, ArithmeticError, IndexError, AttributeError) as error:
            parser.error(f"cannot analyze reports ({error})")
        return
    if args.quick:
        args.trials, args.seconds, args.settle = 3, 5, 10
    if not (3 <= args.trials <= 100 and 3 <= args.seconds <= 3600 and 1 <= args.settle <= 3600):
        parser.error("expected 3–100 trials, 3–3600 sample seconds and 1–3600 settle seconds")
    if (platform.system(), platform.machine()) != ("Darwin", "arm64"):
        parser.error("run on an Apple Silicon Mac")
    if not args.native_only and not args.app.is_dir():
        parser.error("build a development app with make app first")
    stamp = datetime.datetime.now(datetime.timezone.utc).strftime("%Y%m%d-%H%M%SZ")
    out = args.out or ROOT / "dist/benchmarks" / stamp
    if out.exists():
        parser.error(f"{out} already exists")
    (ROOT / ".build").mkdir(exist_ok=True)
    with subprocess.Popen(["/usr/bin/caffeinate", "-di", "-w", str(os.getpid())]) as awake:
        try:
            with tempfile.TemporaryDirectory(prefix="benchmark-", dir=ROOT / ".build") as directory:
                result = collect(args, Path(directory))
            if not args.native_only and build_digest(args.app / "Contents") != result["build_sha256"]:
                raise RuntimeError("The app build changed during the benchmark")
            if awake.poll() is not None:
                raise RuntimeError("Could not keep the Mac awake")
        finally:
            awake.terminate()
    result["summary"] = summarize(result)
    report = markdown(result)
    out.mkdir(mode=0o700, parents=True)
    (out / "results.json").write_text(json.dumps(result, indent=2, allow_nan=False) + "\n")
    (out / "results.md").write_text(report)
    print(f"\n{report}\nResults in {out}")


if __name__ == "__main__":
    signal.signal(signal.SIGTERM, signal.default_int_handler)
    try:
        main()
    except (OSError, RuntimeError, ValueError, subprocess.SubprocessError) as error:
        sys.exit(f"benchmark: {error}")
