#!/usr/bin/env python3
"""Contract tests for the try-omarchy USB safe-eject guest agent."""

import importlib.machinery
import importlib.util
import json
import os
from pathlib import Path
import socket
import subprocess
import tempfile
import threading
from types import SimpleNamespace
import unittest

ROOT = Path(__file__).resolve().parents[1]
AGENT_PATH = ROOT / "try-omarchy/files/usr/lib/try-omarchy/usb-eject-agent"
loader = importlib.machinery.SourceFileLoader("usb_eject_agent", str(AGENT_PATH))
spec = importlib.util.spec_from_loader(loader.name, loader)
agent = importlib.util.module_from_spec(spec)
loader.exec_module(agent)


class USBEjectAgentTests(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp())
        self.sys_usb = self.tmp / "sys/bus/usb/devices"
        self.sys_block = self.tmp / "sys/class/block"
        self.dev_root = self.tmp / "dev"
        self.proc_root = self.tmp / "proc"
        self.mountinfo = self.tmp / "mountinfo"
        self.swaps = self.tmp / "swaps"
        for d in (self.sys_usb, self.sys_block, self.dev_root, self.proc_root):
            d.mkdir(parents=True)
        self.mountinfo.write_text("", encoding="utf-8")
        self.swaps.write_text("Filename\tType\tSize\tUsed\tPriority\n", encoding="utf-8")

    def add_usb_disk(self, name, vid, pid, disk_name, partitions=(), serial=None, with_delete=True):
        usb_dir = self.sys_usb / name
        usb_dir.mkdir(parents=True)
        (usb_dir / "idVendor").write_text(f"{vid:04x}\n", encoding="utf-8")
        (usb_dir / "idProduct").write_text(f"{pid:04x}\n", encoding="utf-8")
        if serial is not None:
            (usb_dir / "serial").write_text(f"{serial}\n", encoding="utf-8")
        scsi_dir = usb_dir / f"{name}:1.0/host0/target0:0:0/0:0:0:0"
        disk_dir = scsi_dir / "block" / disk_name
        disk_dir.mkdir(parents=True)
        if with_delete:
            (scsi_dir / "delete").write_text("", encoding="utf-8")
        (disk_dir / "dev").write_text("8:0\n", encoding="utf-8")
        (self.dev_root / disk_name).write_text("", encoding="utf-8")
        (self.sys_block / disk_name / "holders").mkdir(parents=True)
        for idx, part in enumerate(partitions, start=1):
            pdir = disk_dir / part
            pdir.mkdir(parents=True)
            (pdir / "dev").write_text(f"8:{idx}\n", encoding="utf-8")
            (self.dev_root / part).write_text("", encoding="utf-8")
            (self.sys_block / part / "holders").mkdir(parents=True)
        return scsi_dir / "delete"

    def eject(self, vid, pid, serial=None, *, timeout_seconds=None, runner):
        return agent.eject_usb_device(
            vid, pid, serial,
            timeout_seconds=timeout_seconds,
            sys_usb_root=self.sys_usb,
            sys_block_root=self.sys_block,
            mountinfo_path=self.mountinfo,
            swaps_path=self.swaps,
            proc_root=self.proc_root,
            dev_root=self.dev_root,
            runner=runner,
        )

    def test_clean_eject_unmounts_deepest_first_flushes_and_deletes_scsi(self):
        delete_file = self.add_usb_disk("1-1", 0x0781, 0x5581, "sda", partitions=("sda1", "sda2"), serial="SER12345")
        lines = [
            f"10 1 8:1 / /run/media/user/My\\040Drive rw - ext4 {self.dev_root}/sda1 rw",
            f"11 10 0:42 / /run/media/user/My\\040Drive/sub rw - fuseblk {self.dev_root}/sda2 rw",
            "12 1 259:1 / / rw - btrfs /dev/vda2 rw",
        ]
        self.mountinfo.write_text("\n".join(lines) + "\n", encoding="utf-8")
        calls = []

        def fake_runner(args, timeout=10):
            calls.append(args)
            if args[0] == "umount":
                target_escaped = args[2].replace(" ", "\\040")
                current = self.mountinfo.read_text(encoding="utf-8").splitlines()
                for idx, entry in enumerate(current):
                    if f" {target_escaped} " in entry:
                        del current[idx]
                        break
                self.mountinfo.write_text("\n".join(current) + "\n", encoding="utf-8")
            return SimpleNamespace(returncode=0, stdout="", stderr="")

        result = self.eject(0x0781, 0x5581, "SER12345", runner=fake_runner)
        self.assertEqual(result, {"status": "ok"})
        self.assertEqual(delete_file.read_text(encoding="utf-8"), "1\n")
        umount_calls = [c for c in calls if c[0] == "umount"]
        self.assertEqual(umount_calls, [
            ["umount", "--", "/run/media/user/My Drive/sub"],
            ["umount", "--", "/run/media/user/My Drive"],
        ])
        flush_calls = [c for c in calls if c[0] == "blockdev"]
        self.assertEqual(flush_calls, [
            ["blockdev", "--setro", str(self.dev_root / "sda")],
            ["blockdev", "--flushbufs", str(self.dev_root / "sda1")],
            ["blockdev", "--flushbufs", str(self.dev_root / "sda2")],
            ["blockdev", "--flushbufs", str(self.dev_root / "sda")],
        ])
        self.assertEqual(calls[0], ["sync"])
        self.assertEqual(calls[-1], ["sync"])

    def test_nbsp_in_mount_path_and_serial_are_preserved(self):
        # Linux emits U+00A0 verbatim in mountinfo; eject must not split on it,
        # and ASCII-only serial trimming must distinguish "\u00a0AB" from "AB".
        del_plain = self.add_usb_disk("1-1", 0x0781, 0x5581, "sda", partitions=("sda1",), serial="AB")
        del_nbsp = self.add_usb_disk("1-2", 0x0781, 0x5581, "sdb", partitions=("sdb1",), serial="\u00a0AB")
        # Fix distinct device numbers on sdb so mount matching is unambiguous.
        (self.sys_usb / "1-2/1-2:1.0/host0/target0:0:0/0:0:0:0/block/sdb/dev").write_text("8:16\n", encoding="utf-8")
        (self.sys_usb / "1-2/1-2:1.0/host0/target0:0:0/0:0:0:0/block/sdb/sdb1/dev").write_text("8:17\n", encoding="utf-8")
        nbsp_mount = "/run/media/user/My\u00a0Drive"
        self.mountinfo.write_text(
            f"10 1 8:1 / {nbsp_mount} rw - ext4 {self.dev_root}/sda1 rw\n",
            encoding="utf-8",
        )
        umounts = []

        def fake_runner(args, timeout=10):
            if args[0] == "umount":
                umounts.append(args[2])
                self.mountinfo.write_text("", encoding="utf-8")
            return SimpleNamespace(returncode=0, stdout="", stderr="")

        result = self.eject(0x0781, 0x5581, "AB", runner=fake_runner)
        self.assertEqual(result, {"status": "ok"})
        self.assertEqual(umounts, [nbsp_mount])
        self.assertEqual(del_plain.read_text(encoding="utf-8"), "1\n")
        self.assertEqual(del_nbsp.read_text(encoding="utf-8"), "")

    def test_timeout_aborts_before_scsi_delete_and_restores_rw(self):
        delete_file = self.add_usb_disk("1-1", 0x0781, 0x5581, "sda", partitions=("sda1",))
        calls = []

        def fake_runner(args, timeout=10):
            calls.append(args)
            if args == ["blockdev", "--flushbufs", str(self.dev_root / "sda1")]:
                raise subprocess.TimeoutExpired(args, timeout)
            return SimpleNamespace(returncode=0, stdout="", stderr="")

        result = self.eject(0x0781, 0x5581, timeout_seconds=1.0, runner=fake_runner)
        self.assertEqual(result["status"], "busy")
        self.assertEqual(delete_file.read_text(encoding="utf-8"), "")
        self.assertIn(["blockdev", "--setro", str(self.dev_root / "sda")], calls)
        self.assertIn(["blockdev", "--setrw", str(self.dev_root / "sda")], calls)

    def test_late_holder_after_setro_aborts_and_restores_rw(self):
        delete_file = self.add_usb_disk("1-1", 0x0781, 0x5581, "sda", partitions=("sda1",))
        calls = []

        def fake_runner(args, timeout=10):
            calls.append(args)
            if args == ["blockdev", "--setro", str(self.dev_root / "sda")]:
                # Simulate a holder appearing right before --setro completed.
                (self.sys_block / "sda1/holders/dm-1").mkdir(parents=True)
            return SimpleNamespace(returncode=0, stdout="", stderr="")

        result = self.eject(0x0781, 0x5581, runner=fake_runner)
        self.assertEqual(result, {"status": "busy", "mount": "/dev/dm-1"})
        self.assertEqual(delete_file.read_text(encoding="utf-8"), "")
        self.assertIn(["blockdev", "--setrw", str(self.dev_root / "sda")], calls)

    def test_originally_readonly_disk_stays_readonly_on_busy_rollback(self):
        delete_file = self.add_usb_disk("1-1", 0x0781, 0x5581, "sda", partitions=("sda1",))
        (self.sys_block / "sda/ro").write_text("1\n", encoding="utf-8")
        calls = []

        def fake_runner(args, timeout=10):
            calls.append(args)
            if args == ["blockdev", "--flushbufs", str(self.dev_root / "sda1")]:
                raise subprocess.TimeoutExpired(args, timeout)
            return SimpleNamespace(returncode=0, stdout="", stderr="")

        result = self.eject(0x0781, 0x5581, timeout_seconds=1.0, runner=fake_runner)
        self.assertEqual(result["status"], "busy")
        self.assertEqual(delete_file.read_text(encoding="utf-8"), "")
        self.assertNotIn(["blockdev", "--setro", str(self.dev_root / "sda")], calls)
        self.assertNotIn(["blockdev", "--setrw", str(self.dev_root / "sda")], calls)

    def test_failed_setrw_rollback_reports_error_naming_readonly_disk(self):
        delete_file = self.add_usb_disk("1-1", 0x0781, 0x5581, "sda", partitions=("sda1",))

        def fake_runner(args, timeout=10):
            if args == ["blockdev", "--flushbufs", str(self.dev_root / "sda1")]:
                raise subprocess.TimeoutExpired(args, timeout)
            if args == ["blockdev", "--setrw", str(self.dev_root / "sda")]:
                return SimpleNamespace(returncode=1, stdout="", stderr="failed")
            return SimpleNamespace(returncode=0, stdout="", stderr="")

        result = self.eject(0x0781, 0x5581, timeout_seconds=1.0, runner=fake_runner)
        self.assertEqual(result["status"], "error")
        self.assertIn(str(self.dev_root / "sda"), result["detail"])
        self.assertIn("read-write", result["detail"])
        self.assertEqual(delete_file.read_text(encoding="utf-8"), "")

    def test_partial_multi_lun_removal_reports_partial_instead_of_busy(self):
        # Two SCSI disks on the same USB device; deadline expires right after the first disk is removed.
        del_a = self.add_usb_disk("1-1", 0x0781, 0x5581, "sda", partitions=("sda1",))
        scsi_b = self.sys_usb / "1-1/1-1:1.0/host0/target0:0:0/0:0:0:1"
        disk_b = scsi_b / "block/sdb"
        disk_b.mkdir(parents=True)
        del_b = scsi_b / "delete"
        del_b.write_text("", encoding="utf-8")
        (disk_b / "dev").write_text("8:16\n", encoding="utf-8")
        (self.dev_root / "sdb").write_text("", encoding="utf-8")
        (self.sys_block / "sdb/holders").mkdir(parents=True)

        orig_monotonic = agent.time.monotonic
        try:
            def clock_expiring_after_first_delete():
                if del_a.read_text(encoding="utf-8") == "1\n" or del_b.read_text(encoding="utf-8") == "1\n":
                    return 5.0
                return 0.0

            agent.time.monotonic = clock_expiring_after_first_delete
            result = self.eject(
                0x0781, 0x5581,
                timeout_seconds=1.0,
                runner=lambda args, timeout=10: SimpleNamespace(returncode=0, stdout="", stderr=""),
            )
        finally:
            agent.time.monotonic = orig_monotonic

        self.assertEqual(result["status"], "partial")
        deleted_count = sum(1 for p in (del_a, del_b) if p.read_text(encoding="utf-8") == "1\n")
        self.assertEqual(deleted_count, 1)

    def test_stacked_mounts_at_same_path_are_both_unmounted(self):
        delete_file = self.add_usb_disk("1-1", 0x0781, 0x5581, "sda", partitions=("sda1", "sda2"))
        self.mountinfo.write_text(
            f"10 1 8:1 / /mnt/usb rw - ext4 {self.dev_root}/sda1 rw\n"
            f"11 10 8:2 / /mnt/usb rw - vfat {self.dev_root}/sda2 rw\n",
            encoding="utf-8",
        )
        umounts = []

        def fake_runner(args, timeout=10):
            if args[0] == "umount":
                umounts.append(args[2])
                current = self.mountinfo.read_text(encoding="utf-8").splitlines()
                current.pop()
                self.mountinfo.write_text("\n".join(current) + ("\n" if current else ""), encoding="utf-8")
            return SimpleNamespace(returncode=0, stdout="", stderr="")

        result = self.eject(0x0781, 0x5581, runner=fake_runner)
        self.assertEqual(result, {"status": "ok"})
        self.assertEqual(umounts, ["/mnt/usb", "/mnt/usb"])
        self.assertEqual(delete_file.read_text(encoding="utf-8"), "1\n")

    def test_unrelated_mount_covering_usb_mount_reports_busy_without_unmounting_it(self):
        delete_file = self.add_usb_disk("1-1", 0x0781, 0x5581, "sda", partitions=("sda1",))
        self.mountinfo.write_text(
            f"10 1 8:1 / /mnt/usb rw - ext4 {self.dev_root}/sda1 rw\n"
            "11 10 0:55 / /mnt/usb rw - tmpfs tmpfs rw\n",
            encoding="utf-8",
        )
        umounts = []

        def fake_runner(args, timeout=10):
            if args[0] == "umount":
                umounts.append(args[2])
            return SimpleNamespace(returncode=0, stdout="", stderr="")

        result = self.eject(0x0781, 0x5581, runner=fake_runner)
        self.assertEqual(result, {"status": "busy", "mount": "/mnt/usb"})
        self.assertEqual(umounts, [])
        self.assertEqual(delete_file.read_text(encoding="utf-8"), "")

    def test_malformed_usb_sysfs_ids_fail_closed(self):
        bad_dir = self.sys_usb / "1-9"
        bad_dir.mkdir(parents=True)
        (bad_dir / "idVendor").write_text("not-hex\n", encoding="utf-8")
        (bad_dir / "idProduct").write_text("5581\n", encoding="utf-8")
        result = self.eject(
            0x0781, 0x5581,
            runner=lambda args, timeout=10: SimpleNamespace(returncode=0, stdout="", stderr=""),
        )
        self.assertEqual(result["status"], "error")

    def test_busy_mount_aborts_cleanly_without_deleting_scsi_device(self):
        delete_file = self.add_usb_disk("1-1", 0x0781, 0x5581, "sda", partitions=("sda1",))
        self.mountinfo.write_text(
            f"10 1 8:1 / /run/media/user/USB rw - vfat {self.dev_root}/sda1 rw\n",
            encoding="utf-8",
        )

        def fake_runner(args, timeout=10):
            if args[0] == "umount":
                return SimpleNamespace(returncode=32, stdout="", stderr="target is busy")
            return SimpleNamespace(returncode=0, stdout="", stderr="")

        result = self.eject(0x0781, 0x5581, runner=fake_runner)
        self.assertEqual(result, {"status": "busy", "mount": "/run/media/user/USB"})
        self.assertEqual(delete_file.read_text(encoding="utf-8"), "")

    def test_active_dm_holder_reports_busy(self):
        delete_file = self.add_usb_disk("1-1", 0x0781, 0x5581, "sda", partitions=("sda1",))
        (self.sys_block / "sda1/holders/dm-0").mkdir(parents=True)
        (self.sys_block / "dm-0/holders").mkdir(parents=True)
        (self.sys_block / "dm-0/dev").write_text("253:0\n", encoding="utf-8")

        result = self.eject(
            0x0781, 0x5581,
            runner=lambda args, timeout=10: SimpleNamespace(returncode=0, stdout="", stderr=""),
        )
        self.assertEqual(result, {"status": "busy", "mount": "/dev/dm-0"})
        self.assertEqual(delete_file.read_text(encoding="utf-8"), "")

    def test_serial_mismatch_fails_closed_instead_of_reporting_ok(self):
        delete_file = self.add_usb_disk("1-1", 0x0781, 0x5581, "sda", partitions=("sda1",), serial="OTHER999")
        calls = []

        def fake_runner(args, timeout=10):
            calls.append(args)
            return SimpleNamespace(returncode=0, stdout="", stderr="")

        result = self.eject(0x0781, 0x5581, "WANTED123", runner=fake_runner)
        self.assertEqual(result["status"], "error")
        self.assertEqual(calls, [])
        self.assertEqual(delete_file.read_text(encoding="utf-8"), "")

    def test_unreadable_mountinfo_and_failed_flush_or_delete_fail_closed(self):
        self.add_usb_disk("1-1", 0x0781, 0x5581, "sda", partitions=("sda1",), with_delete=True)
        self.mountinfo.unlink()
        res_missing_mountinfo = self.eject(
            0x0781, 0x5581,
            runner=lambda args, timeout=10: SimpleNamespace(returncode=0, stdout="", stderr=""),
        )
        self.assertEqual(res_missing_mountinfo["status"], "error")

        self.mountinfo.write_text("", encoding="utf-8")
        res_failed_flush = self.eject(
            0x0781, 0x5581,
            runner=lambda args, timeout=10: SimpleNamespace(
                returncode=1 if args[0] == "blockdev" else 0, stdout="", stderr=""
            ),
        )
        self.assertEqual(res_failed_flush["status"], "error")

        res_failed_sync = self.eject(
            0x0781, 0x5581,
            runner=lambda args, timeout=10: SimpleNamespace(
                returncode=1 if args[0] == "sync" else 0, stdout="", stderr=""
            ),
        )
        self.assertEqual(res_failed_sync["status"], "error")

        (self.sys_usb / "1-1/1-1:1.0/host0/target0:0:0/0:0:0:0/delete").unlink()
        res_missing_delete = self.eject(
            0x0781, 0x5581,
            runner=lambda args, timeout=10: SimpleNamespace(returncode=0, stdout="", stderr=""),
        )
        self.assertEqual(res_missing_delete["status"], "error")

    def test_swap_partition_disabled_before_eject(self):
        delete_file = self.add_usb_disk("1-1", 0x0781, 0x5581, "sda", partitions=("sda2",))
        self.swaps.write_text(
            f"Filename\tType\tSize\tUsed\tPriority\n{self.dev_root}/sda2\tpartition\t1024\t0\t-2\n",
            encoding="utf-8",
        )
        calls = []

        def fake_runner(args, timeout=10):
            calls.append(args)
            return SimpleNamespace(returncode=0, stdout="", stderr="")

        result = self.eject(0x0781, 0x5581, runner=fake_runner)
        self.assertEqual(result, {"status": "ok"})
        self.assertEqual(calls[0], ["swapoff", "--", str(self.dev_root / "sda2")])
        self.assertEqual(delete_file.read_text(encoding="utf-8"), "1\n")

    def test_socket_protocol_ping_eject_and_oversized_rejection(self):
        host, guest = socket.socketpair()
        guest.setblocking(False)
        host.settimeout(3.0)
        stop = threading.Event()
        thread = threading.Thread(
            target=agent.serve_fd,
            args=(guest.fileno(),),
            kwargs={
                "stop_flag": stop.is_set,
                "eject_fn": lambda vid, pid, serial: {"status": "ok"} if vid == 1 else {"status": "busy", "mount": "/mnt/usb"},
            },
            daemon=True,
        )
        thread.start()
        try:
            host.sendall(b'{"id":7,"op":"ping"}\n')
            reader = host.makefile("r", encoding="utf-8")
            self.assertEqual(json.loads(reader.readline()), {"id": 7, "status": "ready", "version": 1})

            host.sendall(b'{"id":8,"op":"eject","vid":1,"pid":2}\n')
            self.assertEqual(json.loads(reader.readline()), {"id": 8, "status": "ok"})

            host.sendall(b'{"id":9,"op":"eject","vid":2,"pid":3}\n')
            self.assertEqual(json.loads(reader.readline()), {"id": 9, "mount": "/mnt/usb", "status": "busy"})

            host.sendall(b"x" * 5000 + b"\n")
            self.assertEqual(json.loads(reader.readline())["status"], "error")

            host.sendall(b'{"id":10,"op":"ping"}\n')
            self.assertEqual(json.loads(reader.readline()), {"id": 10, "status": "ready", "version": 1})
            reader.close()
        finally:
            stop.set()
            host.close()
            thread.join(timeout=3.0)
            guest.close()

    def test_unit_and_udev_rule_enforce_root_only_port(self):
        service = (ROOT / "try-omarchy/files/usr/lib/systemd/system/try-omarchy-usb-eject.service").read_text()
        self.assertIn("ConditionPathExists=/dev/virtio-ports/dev.tryomarchy.usb", service.splitlines())
        rule = (ROOT / "try-omarchy/files/usr/lib/udev/rules.d/70-try-omarchy-usb.rules").read_text()
        self.assertIn('ATTR{name}=="dev.tryomarchy.usb", OWNER="root", GROUP="root", MODE="0600"', rule)

    def test_upgrade_enables_and_starts_usb_eject_once(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            calls = root / "calls"
            state_file = root / "state"
            unit_file = root / "usb-eject.service"
            runtime = root / "run"
            marker = runtime / "usb-eject-unit-present"
            (root / "systemctl").write_text(
                "#!/bin/bash\nprintf \"%s\\n\" \"$*\" >>\"$USB_TEST_CALLS\"\n"
                "if [[ $1 == preset ]]; then\n"
                "  [[ $(cat \"$USB_TEST_STATE\") == masked ]] || echo enabled >\"$USB_TEST_STATE\"\n"
                "elif [[ $1 == is-enabled ]]; then cat \"$USB_TEST_STATE\";\n"
                "elif [[ $1 == --global && $2 == is-enabled ]]; then echo disabled; fi\nexit 0\n"
            )
            (root / "vercmp").write_text(
                "#!/bin/bash\na=${1##*-}; b=${2##*-}\n"
                "if (( a < b )); then echo -1; elif (( a > b )); then echo 1; else echo 0; fi\n"
            )
            for program in ("systemctl", "vercmp"):
                (root / program).chmod(0o755)
            source = (ROOT / "try-omarchy/try-omarchy.install").read_text()
            source = source.replace("/run/try-omarchy", str(runtime)).replace(
                "/usr/lib/systemd/system/try-omarchy-usb-eject.service", str(unit_file)
            )
            install = root / "install"
            install.write_text(source)
            env = {
                **os.environ,
                "PATH": str(root) + os.pathsep + os.environ["PATH"],
                "USB_TEST_CALLS": str(calls),
                "USB_TEST_STATE": str(state_file),
            }
            for new_v, old_v, state, expect_preset in (
                ("0.1.0-63", "0.1.0-62", "disabled", True),
                ("0.1.0-63", "0.1.0-62", "masked", True),
                ("0.1.0-64", "0.1.0-63", "enabled", False),
            ):
                calls.write_text("")
                state_file.write_text(state)
                unit_file.unlink(missing_ok=True)
                marker.unlink(missing_ok=True)
                subprocess.run(
                    ["/bin/bash", "-c", 'source "$1"; pre_upgrade "$2" "$3"; post_upgrade "$2" "$3"',
                     "bash", str(install), new_v, old_v],
                    check=True, capture_output=True, env=env,
                )
                usb_calls = [line for line in calls.read_text().splitlines() if "try-omarchy-usb-eject.service" in line]
                if expect_preset:
                    self.assertIn("preset try-omarchy-usb-eject.service", usb_calls)
                    if state != "masked":
                        self.assertIn("restart --no-block try-omarchy-usb-eject.service", usb_calls)
                    else:
                        self.assertNotIn("restart --no-block try-omarchy-usb-eject.service", usb_calls)
                else:
                    self.assertEqual(usb_calls, [])
                self.assertFalse(marker.exists())


if __name__ == "__main__":
    unittest.main()
