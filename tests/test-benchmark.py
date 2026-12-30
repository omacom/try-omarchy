#!/usr/bin/env python3
"""Exercise the actual worker, measurement boundaries and report math without a VM."""

from copy import deepcopy
import json
import os
from pathlib import Path
import platform
import plistlib
import resource
import socket
import subprocess
import sys
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import Mock, patch

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "benchmarks"))
import measure
import report
import run as driver
import vm

DESKTOP = {
    "cpus": 8, "display": [1920, 1080, 1, 60.0], "stay_awake": True, "kernel": "7.3.8-37-omarchy",
    "ticks": [10, 0, 2, 88, 0, 0, 0, 0], "total_mib": 7905, "used_mib": 1234, "swap_mib": 0,
    "omarchy": "4.6.0.r9882-1", "package": "0.1.0-58", "compiler": "16.1.1", "mesa": "1:26.3.3-2",
}


class WorkerTests(unittest.TestCase):
    def test_driver_loads_and_shell_parses(self):
        subprocess.run(["bash", "-n", ROOT / "tests/e2e/run.sh"], check=True)
        subprocess.run([sys.executable, vm.HERE / "run.py", "--help"], check=True, stdout=subprocess.PIPE)
        compile((vm.HERE / "guest.py").read_text(), "guest.py", "exec")

    @unittest.skipUnless((platform.system(), platform.machine()) == ("Darwin", "arm64"), "Mac VM harness")
    def test_prepare_creates_private_state_and_refuses_reuse(self):
        with tempfile.TemporaryDirectory() as scratch:
            root = Path(scratch)
            work = root / "new vm"
            commands = {
                "docker": "exit 0",
                "ssh-keygen": 'touch "$9.pub"',
                "Contents/MacOS/omarchy-vm-helper": "exit 1",
                "Contents/Resources/scripts/run-qemu-gpu.sh": """
test "$OMARCHY_QEMU_GPU_DRY_RUN" = 1 || exit 1
mkdir -p "$OMARCHY_QEMU_GPU_STATE_ROOT/shell"
touch "$OMARCHY_QEMU_GPU_STATE_ROOT/shell/disk.img"
""",
            }
            for name, body in commands.items():
                command = root / name
                command.parent.mkdir(parents=True, exist_ok=True)
                command.write_text("#!/bin/sh\n" + body + "\n")
                command.chmod(0o700)
            args = [ROOT / "tests/e2e/run.sh", "--app", root, "--out", root / "logs", "--prepare-in", work]
            env = dict(os.environ, PATH=str(root) + ":" + os.environ["PATH"])
            subprocess.run(args, env=env, capture_output=True, check=True)
            self.assertEqual(work.stat().st_mode & 0o777, 0o700)
            disk = work / "state/shell/disk.img"
            disk.write_text("existing")
            self.assertNotEqual(subprocess.run(args, env=env, capture_output=True).returncode, 0)
            self.assertEqual(disk.read_text(), "existing")

    @unittest.skipUnless(platform.machine() in ("arm64", "aarch64"), "the CPU kernel uses AArch64")
    def test_workloads(self):
        expected = {
            "cpu": 20397177137931417, "parallel": 498224669599865573, "archive": 16 * 2**20,
            "copy": 1375731729, "chase": 18688187, "sqlite": 16250325000, "files": 31316,
            "write": 64 * 2**20, "read": 146395, "tcp": 16000, "bulk": 32 * 2**20,
        }
        self.assertEqual(set(expected) | measure.GRAPHICS | set(measure.SHARED) | {"git"}, set(measure.CASES))
        with tempfile.TemporaryDirectory() as scratch, measure.echo_server() as port:
            directory = Path(scratch)
            worker = directory / "worker"
            if sys.platform == "darwin":
                measure.compile_native(directory)
                host = measure.Host(directory)
                self.assertIn(host.locked(), (-1, 0, 1))
                self.assertIn(host.asleep(), (-1, 0, 1))
                with self.assertRaisesRegex(RuntimeError, "not on screen"):
                    host.check_window(-1, False)
                before = host.snapshot({"launcher": os.getpid()})
            else:
                subprocess.run([*vm.CFLAGS, "-lEGL", "-lGL", "-o", worker], cwd=vm.HERE, check=True)
            for case, check in expected.items():
                with self.subTest(case=case):
                    args = ["127.0.0.1", str(port)] if case in ("tcp", "bulk") else []
                    if sys.platform == "darwin" and case == "cpu":
                        start = resource.getrusage(resource.RUSAGE_CHILDREN)
                        reaped = host.read(os.getpid())["reaped_cpu_seconds"]
                    output = subprocess.check_output([worker, case, *args], input="\n", text=True,
                                                     cwd=directory, timeout=60)
                    if sys.platform == "darwin" and case == "cpu":
                        end = resource.getrusage(resource.RUSAGE_CHILDREN)
                        cpu = end.ru_utime + end.ru_stime - start.ru_utime - start.ru_stime
                        self.assertGreater(cpu, 0)
                        self.assertAlmostEqual(host.read(os.getpid())["reaped_cpu_seconds"] - reaped, cpu, delta=0.01)
                    header, line = output.splitlines()
                    self.assertTrue(header.startswith("ready "))
                    self.assertEqual(measure.parse_trial(case, line)["check"], check)
            if sys.platform == "darwin":
                interval = host.interval(before, host.snapshot({"launcher": os.getpid()}))
                self.assertGreater(interval["cpu_seconds_by_process"]["launcher_children"], 0)
                self.assertGreater(interval["footprint_mib_by_process"]["launcher"], 0)

    def test_git_finds_the_same_edits_without_using_the_callers_repository(self):
        with tempfile.TemporaryDirectory() as scratch:
            env = dict(os.environ, GIT_DIR=scratch + "/must-not-touch", GIT_CONFIG_GLOBAL="/missing/config")
            output = subprocess.check_output([sys.executable, vm.HERE / "git-diff.py"], input="\n\n",
                                             text=True, cwd=scratch, env=env, timeout=90)
            header, first, second = output.splitlines()
            self.assertTrue(header.startswith("ready git version "))
            for line in (first, second):
                result = measure.parse_trial("git", line)
                self.assertEqual(result["check"], 16)
                self.assertGreater(result["cpu_ns"], 0)
            self.assertEqual(os.listdir(scratch), [])

    def test_rejects_bad_timings_and_incomplete_frames(self):
        valid = "120 40 3" + " 1" * 120
        self.assertEqual(len(measure.parse_trial("draw", valid)["frames_ns"]), 120)
        for case, line in (("draw", "1 2 3"), ("upload", valid.replace("120", "119")),
                           ("cpu", valid), ("cpu", "0 1 1"), ("cpu", "nan 1 1"), ("cpu", "1 -1 1"),
                           ("cpu", "1 1 18446744073709551616"), ("cpu", "1 2 3\n4 5 6")):
            with self.subTest(line=line), self.assertRaises(ValueError):
                measure.parse_trial(case, line)

    def test_detects_sleep_even_when_the_mac_stays_unlocked(self):
        host = measure.Host.__new__(measure.Host)
        host.display_state = None
        host.locked = lambda: 0
        host.asleep = lambda: 0
        self.assertEqual(host.check_display(), {"mac_locked": False, "display_asleep": False})
        host.asleep = lambda: 1
        with self.assertRaisesRegex(RuntimeError, "display sleep"):
            host.check_display()

    def test_full_screen_requires_a_verified_unlocked_and_awake_display(self):
        args = SimpleNamespace(app=None, native_only=False, fullscreen=True)
        with patch.object(driver, "environment"), patch.object(driver, "compile_native"), \
                patch.object(driver, "Host") as host, patch.object(driver, "VM") as session:
            for locked, asleep in ((True, False), (False, True), (None, False), (False, None)):
                host.return_value.check_display.return_value = {"mac_locked": locked, "display_asleep": asleep}
                with self.assertRaisesRegex(RuntimeError, "Unlock"):
                    driver.collect(args, None)
            session.assert_not_called()

    def test_another_vm_invalidates_both_the_baseline_and_the_guest_run(self):
        host = measure.Host.__new__(measure.Host)
        with patch("measure.subprocess.run") as pgrep:
            pgrep.return_value = SimpleNamespace(returncode=1, stdout="")
            host.check_session()
            with self.assertRaisesRegex(RuntimeError, "benchmark VM"):
                host.check_session(17)
            pgrep.return_value = SimpleNamespace(returncode=0, stdout="17\n")
            host.check_session(17)
            with self.assertRaisesRegex(RuntimeError, "Another Try VM"):
                host.check_session()
            pgrep.return_value.stdout += "18\n"
            with self.assertRaisesRegex(RuntimeError, "Another Try VM"):
                host.check_session(17)
            pgrep.return_value = SimpleNamespace(returncode=2, stdout="")
            with self.assertRaisesRegex(RuntimeError, "Could not check"):
                host.check_session()

    def test_rebuilt_app_invalidates_the_run_before_publication(self):
        with tempfile.TemporaryDirectory() as scratch:
            root = Path(scratch)
            output = root / "report"
            helper = root / "Contents/MacOS/omarchy-vm-helper"
            helper.parent.mkdir(parents=True)
            helper.write_bytes(b"first")
            result = {"build_sha256": driver.build_digest(root / "Contents")}
            helper.write_bytes(b"second")
            args = ["run.py", "--app", scratch, "--out", str(output)]
            with patch.object(driver, "ROOT", root), patch.object(sys, "argv", args), \
                    patch("platform.system", return_value="Darwin"), patch("platform.machine", return_value="arm64"), \
                    patch("run.subprocess.Popen"), patch.object(driver, "collect", return_value=result):
                with self.assertRaisesRegex(RuntimeError, "app build changed"):
                    driver.main()
            self.assertFalse(output.exists())

    def test_idle_only_samples_one_settled_window_and_closes_the_vm(self):
        args = SimpleNamespace(app=ROOT, native_only=False, idle_only=True, fullscreen=False,
                               trials=12, settle=30, seconds=600)
        with patch.object(driver, "environment", return_value={}), patch.object(driver, "compile_native"), \
                patch.object(driver, "Host") as host, patch.object(driver, "VM") as session, \
                patch.object(driver, "processes", return_value={"qemu": 42}), \
                patch.object(driver.profile, "QMPStatus") as guard, patch("run.time.sleep") as settle, \
                patch.object(driver, "idle") as sample, patch.object(driver, "run_suite") as workloads, \
                patch("run.print"):
            host.return_value.check_display.return_value = {"mac_locked": False, "display_asleep": False}
            result = driver.collect(args, ROOT)
            settle.assert_called_once_with(30)
            sample.assert_called_once_with(host.return_value, 600, {"qemu": 42},
                                           guard.return_value.__enter__.return_value, session.return_value)
            workloads.assert_not_called()
            self.assertEqual(result["trials"], 0)
            self.assertEqual(session.return_value.boot.return_value.__exit__.call_count, 2)

    def test_checks_real_window_bounds_and_guest_pixels_in_full_screen(self):
        host = measure.Host.__new__(measure.Host)
        host.window = None

        def geometry(pid, sizes):
            sizes[:] = [1512, 982, 1512, 982, 3024, 1964]
            return 1

        host.geometry = geometry
        self.assertEqual(host.check_window(42, True, [3024, 1964, 2, 60])["display_points"], [1512, 982])
        with self.assertRaisesRegex(RuntimeError, "differs from Mac"):
            host.check_window(42, True, DESKTOP["display"])
        with self.assertRaisesRegex(RuntimeError, "requested display mode"):
            host.check_window(42, False)
        host.geometry = lambda pid, sizes: 0
        with self.assertRaisesRegex(RuntimeError, "requested display mode"):
            host.check_window(42, True)
        with self.assertRaisesRegex(RuntimeError, "changed size"):
            host.check_window(42, False)

    def test_worker_must_reply_within_limits(self):
        for message in (b"x" * 129 + b"\n", b"incomplete", b""):
            read, write = os.pipe()
            with os.fdopen(read, "rb") as stream, os.fdopen(write, "wb", buffering=0) as writer:
                writer.write(message)
                with self.assertRaises(RuntimeError):
                    vm.reply(stream, limit=128, timeout=0.01)

    def test_guest_report_is_a_fixed_schema(self):
        self.assertEqual(vm.check_desktop(DESKTOP), DESKTOP)
        for change in ({"cpus": True}, {"stay_awake": False}, {"stay_awake": 1}, {"ticks": [1]},
                       {"compiler": "16\nhello"}, {"unknown": 1},
                       {"display": [1, 1, 1, float("nan")]}, {"used_mib": 9000}, {"swap_mib": -1}):
            with self.subTest(change=change), self.assertRaises(ValueError):
                vm.check_desktop({**DESKTOP, **change})

    def test_idle_sampling_stops_if_try_leaves_the_screen(self):
        guest = SimpleNamespace(desktop=lambda: DESKTOP, fullscreen=True)
        host = Mock()
        host.check_window.side_effect = [None, None, RuntimeError("off screen")]
        host.snapshot.return_value = {"time": 0}
        host.interval.return_value = {"seconds": 1}
        with patch("measure.time.sleep"), self.assertRaisesRegex(RuntimeError, "off screen"):
            measure.idle(host, 5, {"qemu": 42}, vm=guest)
        host.check_window.assert_called_with(42, True)
        self.assertEqual(host.interval.call_count, 1)

    def test_only_the_test_launcher_and_its_bridges_are_sampled(self):
        with tempfile.TemporaryDirectory() as scratch:
            directory = Path(scratch)
            (directory / ".qemu.pid").write_text("90")
            (directory / ".run-qemu-gpu.owner").write_text("run-qemu-gpu:v2:89")
            rows = [f"{i} /App Name/omarchy-vm-helper --bridge-{name} 90 /tmp/socket"
                    for i, name in enumerate(vm.BRIDGES + ["native-audio", "guest-status"], 91)]
            rows.append("111 /App Name/omarchy-vm-helper --bridge-camera 900 /tmp/other")
            rows.append("112 /App Name/omarchy-vm-helper --wait-for-session-event 90 91")
            rows.append("113 /App Name/omarchy-vm-helper --wait-for-session-event 900 91")
            with patch("vm.subprocess.check_output", side_effect=["89", "90 91 112", "\n".join(rows)]):
                pids = vm.processes(88, directory / "qmp.sock")
            self.assertEqual((pids["helper"], pids["launcher"], pids["qemu"], pids["session-waiter"]), (88, 89, 90, 112))
            self.assertNotIn(111, pids.values())
            self.assertNotIn(113, pids.values())
            with patch("vm.subprocess.check_output", return_value="42"), self.assertRaises(RuntimeError):
                vm.processes(88, directory / "qmp.sock")

    def test_missing_children_identify_the_lost_process(self):
        with tempfile.TemporaryDirectory() as scratch:
            directory = Path(scratch)
            (directory / ".qemu.pid").write_text("90")
            (directory / ".run-qemu-gpu.owner").write_text("run-qemu-gpu:v2:89")
            for parent, replies, missing in ((88, [], "launcher"), (89, ["89"], "QEMU")):
                error = subprocess.CalledProcessError(1, ["pgrep", "-P", str(parent)])
                with self.subTest(parent=parent), patch("vm.subprocess.check_output", side_effect=[*replies, error]):
                    with self.assertRaisesRegex(RuntimeError, missing):
                        vm.processes(88, directory / "qmp.sock")
            error = subprocess.CalledProcessError(2, ["pgrep", "-P", "88"])
            with patch("vm.subprocess.check_output", side_effect=error), self.assertRaises(subprocess.CalledProcessError):
                vm.processes(88, directory / "qmp.sock")

    def fake_vm(self, root, exit_event=True):
        helper = root / "Contents/MacOS/omarchy-vm-helper"
        helper.parent.mkdir(parents=True)
        helper.write_text("""#!/bin/sh
read config
echo '[qemu-gpu] Ready. QMP: /tmp/omarchy-qemu-gpu.abc123/qmp.sock' >&2
echo "$OMARCHY_QEMU_GPU_PORT_FORWARDS" > "$OMARCHY_QEMU_GPU_STATE_ROOT/forward"
printf '%s' "$config" > "$OMARCHY_QEMU_GPU_STATE_ROOT/config"
cat >/dev/null
touch "$OMARCHY_QEMU_GPU_STATE_ROOT/closed"
""" + ("""echo '{"event":"exited","status":0}'\n""" if exit_event else ""))
        helper.chmod(0o700)
        with patch.dict(os.environ, OMARCHY_QEMU_GPU_STATE_ROOT="/unused", OMARCHY_QEMU_GPU_USB_HOST="other"):
            with patch("vm.subprocess.run") as prepare:
                session = vm.VM(root, root, False)
                self.assertIn("--prepare-in", prepare.call_args.args[0])
        state = session.work / "state"
        state.mkdir(parents=True)
        self.assertNotIn("OMARCHY_QEMU_GPU_USB_HOST", session.env)
        session.ssh = ["sh", "-c", 'test -s "$1"', "probe", str(state / "config"), *session.ssh]
        return session, state

    def test_boot_uses_a_free_port_even_if_the_previous_port_was_taken(self):
        with tempfile.TemporaryDirectory() as scratch, socket.socket() as other:
            session, state = self.fake_vm(Path(scratch))
            for attempt in range(2):
                with session.boot():
                    command = session.user("true")
                    port = int(command[command.index("-p") + 1])
                    self.assertIn("HostKeyAlias=try-omarchy-benchmark", command)
                    self.assertIn(f'UserKnownHostsFile="{session.work}/known_hosts"', command)
                    self.assertEqual((state / "forward").read_text().strip(), f"tcp:{port}:22")
                if attempt == 0:
                    other.bind(("127.0.0.1", port))
                    other.listen()
                    (state / "config").unlink()
            self.assertNotEqual(port, other.getsockname()[1])

    def test_failed_measurement_still_closes_the_disposable_session(self):
        with tempfile.TemporaryDirectory() as scratch:
            session, state = self.fake_vm(Path(scratch))
            with self.assertRaisesRegex(RuntimeError, "measurement aborted"):
                with session.boot():
                    self.assertEqual(json.loads((state / "config").read_text())["storageRoot"], str(state))
                    raise RuntimeError("measurement aborted")
            self.assertTrue((state / "closed").is_file())

    def test_missing_exit_event_is_an_unclean_shutdown(self):
        with tempfile.TemporaryDirectory() as scratch:
            session, _ = self.fake_vm(Path(scratch), exit_event=False)
            with self.assertRaisesRegex(RuntimeError, "Unclean exit"):
                with session.boot():
                    pass


def trial(ms):
    return {"check": 42, "wall_ns": ms * 1000000, "cpu_ns": ms * 500000, "frames_ns": [],
            "host": {"seconds": 1, "cpu_ms": ms, "gpu_ms": None, "footprint_mib_by_process": {"worker": 12}}}


def run_fixture():
    run = {
        "format": 1, "trials": 3, "workload_sha256": "a" * 64, "factory_sha256": "b" * 64,
        "started_utc": "2026-01-01T10:00:00+00:00",
        "app": "dev", "build_sha256": "c" * 64, "harness_sha256": "d" * 64, "boot_seconds": 9, "fullscreen": False,
        "idle_seconds": 5, "settle_seconds": 10,
        "host": {"cpus": 8, "chip": "Test", "macos": "15", "memory_mib": 16384, "compiler": "clang"},
    }
    for key, times in (("before", [8, 10, 60]), ("after", [9, 12, 100]), ("try", [21, 22, 23])):
        run[key] = {}
        for case in measure.CASES:
            if key != "try" and case in measure.SHARED:
                continue
            trials = [trial(ms) for ms in times]
            if key != "try" and case == "git":
                for t in trials:
                    t["host"]["footprint_mib_by_process"] = {}
            if case in measure.GRAPHICS:
                for t in trials:
                    interval, remainder = divmod(t["wall_ns"], 120)
                    t["frames_ns"] = [interval] * 119 + [interval + remainder]
            run[key][case] = {"detail": "GPU", "trials": trials}
    interval = {
        "seconds": 1, "system_cpu_percent": 7, "system_gpu_percent": None,
        "cpu_ms": 100, "gpu_ms": None, "footprint_mib_by_process": {"qemu": 800},
        "cpu_seconds_by_process": {"qemu": 0.1}, "interrupt_wakeups": 8, "package_idle_wakeups": 2,
        "pageins": 1, "disk_read_bytes": 4, "disk_written_bytes": 3,
    }
    for window in ("mac_idle", "mac_after", "try_idle", "try_after"):
        run[window] = {"intervals": [interval] * run["idle_seconds"], "mac_locked": False, "display_asleep": False}
        if window.startswith("try"):
            run[window]["mac_window"] = {"frame_points": [1920, 1112], "display_points": [2560, 1440],
                                         "display_pixels": [2560, 1440]}
            run[window].update(guest_start=DESKTOP, guest_end=dict(DESKTOP, ticks=[11, 0, 2, 97, 0, 0, 0, 0]))
    return run


class ReportTests(unittest.TestCase):
    def test_different_builds_with_the_same_dirty_version_cannot_be_pooled(self):
        first, second = run_fixture(), run_fixture()
        second["started_utc"] = "2026-01-02T10:00:00+00:00"
        with tempfile.TemporaryDirectory() as scratch:
            app = Path(scratch)
            contents = app / "Contents"
            factory = contents / "Resources/guest/factory.json"
            factory.parent.mkdir(parents=True)
            factory.write_text(json.dumps({"compressed": {"sha256": "b" * 64}}))
            (contents / "Info.plist").write_bytes(plistlib.dumps({
                "CFBundleShortVersionString": "0.0.0", "TryOmarchyBuildDescribe": "abc-dirty"}))
            for name in ("MacOS/omarchy-vm-helper", "Resources/runtime/bin/Try Omarchy", "Resources/scripts/run-qemu-gpu.sh"):
                path = contents / name
                path.parent.mkdir(parents=True, exist_ok=True)
                for run, data in ((first, b"one"), (second, b"two")):
                    path.write_bytes(data)
                    with patch("run.subprocess.check_output", side_effect=["Test", "1234", "cc"]):
                        run.update(driver.environment(app, app))
                with self.subTest(name=name):
                    self.assertIn("build", report.compare(first, second))
                    with self.assertRaisesRegex(ValueError, "build"):
                        report.combine([first, second])
        for run in (first, second):
            del run["build_sha256"]
        self.assertIn("unknown", report.compare(first, second))
        with self.assertRaisesRegex(ValueError, "unknown"):
            report.combine([first, second])

    def test_idle_gpu_precision_and_pooled_process_costs(self):
        first = run_fixture()
        second = run_fixture()
        second["started_utc"] = "2026-01-02T10:00:00+00:00"
        for run, gpu in ((first, 0.016), (second, 0.022)):
            for sample in run["try_idle"]["intervals"]:
                sample["gpu_ms"] = gpu
            run["summary"] = report.summarize(run)
        self.assertIn("| 0.016 |", report.markdown(first))
        self.assertIn("| QEMU GPU, ms/s | 0.016 | 0.022 | +0.006 |", report.compare(first, second))
        combined = report.combined_markdown([first, second])
        self.assertIn("| Idle | 10.00 | 800.00 | 0.019 |", combined)
        self.assertIn("| QEMU | 10.00 | 800.00 |", combined)
        self.assertEqual(report.number(.0001, 3), "<0.001")

    def test_idle_only_reports_compare_and_pool_without_inventing_baselines(self):
        first = run_fixture()
        for key in ("before", "after", "try", "mac_idle", "mac_after", "try_after"):
            del first[key]
        first["trials"] = 0
        first["idle_seconds"] = 120
        first["try_idle"]["intervals"] *= 24
        first["summary"] = report.summarize(first)
        text = report.markdown(first)
        self.assertIn("Idle only", text)
        self.assertIn("61–120", text)
        for missing in ("Before Try", "After work", "Time for equal work", "Short run"):
            self.assertNotIn(missing, text)
        second = deepcopy(first)
        second["started_utc"] = "2026-01-02T10:00:00+00:00"
        for sample in second["try_idle"]["intervals"]:
            sample["footprint_mib_by_process"]["qemu"] = 1000
        self.assertIn("| Footprint, MiB | 800.00 | 1000.00 | +200.00 |", report.compare(first, second))
        combined = report.combined_markdown([first, second])
        self.assertIn("| Idle | 10.00 | 900.00 | — |", combined)
        self.assertNotIn("native trials", combined)
        with self.assertRaisesRegex(ValueError, "cannot mix"):
            report.compare(first, run_fixture())
        with self.assertRaisesRegex(ValueError, "Unexpected workload"):
            report.summarize(dict(run_fixture(), trials=0))

    def test_idle_timeline_distinguishes_bursts_from_sustained_writes(self):
        run = run_fixture()
        self.assertEqual(report.idle_by_minute(run), [])
        run["idle_seconds"] = 121
        for key in ("mac_idle", "try_idle", "try_after", "mac_after"):
            sample = run[key]["intervals"][0]
            run[key]["intervals"] = [dict(sample, disk_written_bytes=0) for _ in range(121)]
        for index, mib in ((0, 3), (59, 9), (60, 2), (120, 1)):
            run["try_idle"]["intervals"][index]["disk_written_bytes"] = mib * 2**20
        run["summary"] = report.summarize(run)
        text = report.markdown(run)
        self.assertIn("| Idle | 1–60 | 10.00 | 800.00 | — | 12.00 | 9.00 |", text)
        self.assertIn("| Idle | 61–120 | 10.00 | 800.00 | — | 2.00 | 2.00 |", text)
        self.assertIn("| Idle | 121 | 10.00 | 800.00 | — | 1.00 | 1.00 |", text)
        self.assertIn("| After work | 1–60 | 10.00 | 800.00 | — | 0.00 | 0.00 |", text)

    def test_pools_bracketing_runs_and_compares_durations(self):
        result = report.summarize(run_fixture())["work"]
        self.assertEqual(result["cpu"]["native"]["median_ms"], 11)
        self.assertEqual(result["cpu"]["try"]["median_ms"], 22)
        self.assertEqual(result["cpu"]["time_ratio"], 2)
        self.assertEqual(result["cpu"]["extra_time_percent"], 100)
        self.assertEqual(result["cpu"]["throughput_percent_of_native"], 50)
        self.assertAlmostEqual(result["cpu"]["drift_percent"], 20)
        self.assertEqual(result["shared"], result["files"])
        self.assertEqual(result["git_shared"], result["git"])
        self.assertIsNone(result["git"]["native"]["host_footprint_mib"])
        self.assertEqual(result["draw"]["native"]["frame_p95_ms"], 0.833333)
        self.assertIsNone(result["cpu"]["native"]["host_gpu_ms"])
        json.dumps(result, allow_nan=False)

    def test_incomplete_or_different_work_cannot_be_compared(self):
        for key in ("before", "after", "try"):
            run = run_fixture()
            run[key]["cpu"]["trials"][0]["check"] = 43
            with self.assertRaises(ValueError):
                report.summarize(run)
            run[key]["cpu"]["trials"].pop(0)
            with self.assertRaises(ValueError):
                report.summarize(run)

    def test_native_report_can_stand_alone(self):
        run = run_fixture()
        del run["try"], run["after"]
        del run["try_idle"], run["try_after"], run["mac_after"]
        run["summary"] = report.summarize(run)
        text = report.markdown(run)
        self.assertIn("Short run", text)
        self.assertIn("7.00%", text)
        self.assertNotIn("Extra time", text)
        self.assertNotIn("shared", run["summary"]["work"])
        self.assertNotIn("git_shared", run["summary"]["work"])

    def test_compare_reports_separates_native_and_try_changes(self):
        baseline = run_fixture()
        baseline["summary"] = report.summarize(baseline)
        self.assertIn("Native medians shifted", report.markdown(baseline))
        self.assertIn("| 10.00 / 12.00 | 2.20× | 1.83× |", report.markdown(baseline))
        self.assertIn("Native MiB | Try MiB", report.markdown(baseline))
        current = deepcopy(baseline)
        current["fullscreen"] = True
        for key in ("try_idle", "try_after"):
            current[key]["mac_window"] = dict.fromkeys(("frame_points", "display_points", "display_pixels"), [1920, 1080])
        current["try"]["sqlite"]["detail"] = "3.55.0"
        for sample in current["try"]["cpu"]["trials"]:
            sample["wall_ns"] //= 2
        with tempfile.TemporaryDirectory() as scratch:
            paths = [Path(scratch) / name for name in ("before.json", "after.json")]
            for path, run in zip(paths, (baseline, current)):
                path.write_text(json.dumps(run))
            text = subprocess.check_output([sys.executable, vm.HERE / "run.py", "--compare", *paths], text=True)
            self.assertIn("Conditions changed", text)
            self.assertIn("guest sqlite backend", text)
            self.assertIn("| +0.0% | -50.0% | 2.00× | 1.00× |", text)
        current["workload_sha256"] = "d" * 64
        with self.assertRaisesRegex(ValueError, "sources differ"):
            report.compare(baseline, current)

    def test_compare_refuses_corrupt_samples(self):
        baseline = run_fixture()
        current = deepcopy(baseline)
        current["try"]["cpu"]["trials"][0]["host"]["seconds"] = 0.001
        with self.assertRaisesRegex(ValueError, "host interval"):
            report.compare(baseline, current)
        current = deepcopy(baseline)
        current["after"]["draw"]["detail"] = "another GPU"
        with self.assertRaisesRegex(ValueError, "native backend"):
            report.compare(baseline, current)
        current = deepcopy(baseline)
        current["try_idle"]["intervals"].pop()
        with self.assertRaisesRegex(ValueError, "Incomplete"):
            report.compare(baseline, current)
        for value in (0, -1, float("nan"), True):
            current = deepcopy(baseline)
            current["try"]["cpu"]["trials"][0]["wall_ns"] = value
            with self.subTest(value=value), self.assertRaisesRegex(ValueError, "Invalid"):
                report.compare(baseline, current)
        current = deepcopy(baseline)
        for phase in ("before", "after", "try"):
            for sample in current[phase]["cpu"]["trials"]:
                sample["check"] += 1
        with self.assertRaisesRegex(ValueError, "different results"):
            report.compare(baseline, current)

    def test_combine_pools_raw_trials_and_brackets_each_session_separately(self):
        first = run_fixture()
        second = run_fixture()
        second["started_utc"] = "2026-01-01T11:00:00+00:00"
        second["mac_after"]["intervals"] = [dict(i, system_cpu_percent=28)
                                            for i in second["mac_after"]["intervals"]]
        for sample in second["try"]["cpu"]["trials"]:
            sample["wall_ns"] *= 2
        with tempfile.TemporaryDirectory() as scratch:
            paths = [Path(scratch) / name for name in ("first.json", "second.json")]
            for path, run in zip(paths, (first, second)):
                path.write_text(json.dumps(run))
            text = subprocess.check_output([sys.executable, vm.HERE / "run.py", "--combine", *paths], text=True)
            self.assertIn("Mac unlocked, display awake", text)
            self.assertIn("Stay Awake on", text)
            self.assertIn("windowed, 1920×1080", text)
            self.assertIn("| 2026-01-01 11:00:00 | 7.00 / 28.00 | 10.00 | 800.00 |", text)
            self.assertIn("6 Try trials and 12 native trials", text)
            self.assertIn("| 11.00 | 32.50 | 2.95× | 1.83–4.40× | 2/2 |", text)
        with self.assertRaisesRegex(ValueError, "duplicate"):
            report.combine([first, first])
        second["harness_sha256"] = "e" * 64
        with self.assertRaisesRegex(ValueError, "harness"):
            report.combine([first, second])
        self.assertIn("harness", report.compare(first, second))
        second["harness_sha256"] = first["harness_sha256"]
        second["fullscreen"] = True
        with self.assertRaisesRegex(ValueError, "fullscreen"):
            report.combine([first, second])

    def test_conditions_must_stay_stable_within_a_run(self):
        run = run_fixture()
        for key in ("try_idle", "try_after"):
            del run[key]["mac_window"]
        with self.assertRaisesRegex(ValueError, "Mac window"):
            report.summarize(run)
        run = run_fixture()
        run["try_idle"]["guest_start"] = dict(DESKTOP, stay_awake=False)
        with self.assertRaisesRegex(ValueError, "Stay Awake"):
            report.summarize(run)
        run = run_fixture()
        run["fullscreen"] = True
        window = {"frame_points": [1920, 1080], "display_points": [1920, 1080], "display_pixels": [1920, 1080]}
        run["try_idle"]["mac_window"] = window
        with self.assertRaisesRegex(ValueError, "Mac window"):
            report.summarize(run)
        run["try_after"]["mac_window"] = window
        report.summarize(run)
        window["display_pixels"] = [3840, 2160]
        with self.assertRaisesRegex(ValueError, "Full-screen measurements"):
            report.summarize(run)
        run = run_fixture()
        run["mac_after"]["mac_locked"] = True
        with self.assertRaisesRegex(ValueError, "lock state"):
            report.summarize(run)
        run = run_fixture()
        run["try_after"]["display_asleep"] = True
        with self.assertRaisesRegex(ValueError, "display sleep"):
            report.summarize(run)
        run = run_fixture()
        run["try_after"]["guest_end"]["display"] = [1280, 720, 1, 60]
        with self.assertRaisesRegex(ValueError, "configuration"):
            report.summarize(run)

    def test_idle_uses_deltas_and_keeps_guest_and_host_separate(self):
        process = {"identity": 7, "cpu_seconds": 1, "reaped_cpu_seconds": 2, "physical_footprint_mib": 500,
                   "disk_read_bytes": 4, "disk_written_bytes": 0, "interrupt_wakeups": 0,
                   "package_idle_wakeups": 0, "pageins": 1, "reaped_interrupt_wakeups": 10,
                   "reaped_package_idle_wakeups": 0, "reaped_pageins": 0}
        first = {"time": 0, "processes": {"launcher": process, "qemu": process.copy()},
                 "system": ([0, 0, 0, 0], 0), "gpu_ns": 10, "device_percent": 30}
        last = deepcopy(first)
        last.update(time=2, system=([0, 1, 3, 0], 3), gpu_ns=4000010)
        last["processes"]["launcher"].update(cpu_seconds=1.125, reaped_cpu_seconds=2.25, reaped_interrupt_wakeups=14)
        last["processes"]["qemu"].update(cpu_seconds=1.125, disk_read_bytes=14, reaped_cpu_seconds=10)
        host = measure.Host.__new__(measure.Host)
        host.modulus = 2**32
        interval = host.interval(first, last)
        end = dict(DESKTOP, ticks=[11, 0, 2, 97, 0, 0, 0, 0])
        summary = report.idle_summary({"intervals": [interval], "guest_start": DESKTOP, "guest_end": end})
        self.assertEqual(summary["cpu_one_core_percent"], 25)
        self.assertEqual(summary["system_cpu_percent"], 25)
        self.assertEqual(summary["system_gpu_percent"], 30)
        self.assertEqual(summary["gpu_ms_per_s"], 2)
        self.assertEqual(summary["footprint_mib"], 1000)
        self.assertEqual(summary["disk_read_bytes_per_s"], 5)
        self.assertEqual(summary["interrupt_wakeups_per_s"], 2)
        self.assertAlmostEqual(summary["guest_cpu_percent"], 10)
        self.assertEqual(summary["guest_used_mib"], 1234)
        last["gpu_ns"] = 9
        self.assertIsNone(host.interval(first, last)["gpu_ms"])
        last["processes"]["qemu"]["identity"] = 8
        with self.assertRaises(RuntimeError):
            host.interval(first, last)


if __name__ == "__main__":
    unittest.main()
