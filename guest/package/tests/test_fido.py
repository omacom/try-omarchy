#!/usr/bin/env python3
import importlib.machinery
import importlib.util
import errno
import os
from pathlib import Path
import socket
import struct
import subprocess
import tempfile
import threading
from types import SimpleNamespace
import unittest
from unittest.mock import call, patch


ROOT = Path(__file__).resolve().parents[1]
HELPER = ROOT / 'try-omarchy/files/usr/lib/try-omarchy/fido-bridge'
loader = importlib.machinery.SourceFileLoader('fido_bridge', str(HELPER))
spec = importlib.util.spec_from_loader(loader.name, loader)
bridge = importlib.util.module_from_spec(spec)
loader.exec_module(bridge)
NONCE = bytes(range(16))


def read_exact(peer, count):
    result = bytearray()
    while len(result) < count:
        part = peer.recv(count - len(result))
        if not part:
            raise ConnectionError('Synthetic peer disconnected')
        result.extend(part)
    return bytes(result)


def output_event(report):
    return struct.pack('<I', 6) + report.ljust(4096, b'\0') + struct.pack('<HB', len(report), 1)


def open_event():
    return struct.pack('<I', 4)


def close_event():
    return struct.pack('<I', 5)


class FIDOFrames(unittest.TestCase):
    def test_greeting_and_every_transport_split(self):
        self.assertEqual(bridge.message(bridge.HELLO, NONCE), b'\x7eTOFD\x02\x01\0\x10' + NONCE + b'\x7f')
        packets = [(bridge.READY, NONCE), (bridge.REPORT, bytes(range(64))), (bridge.PONG, b'')]
        stream = b''.join(bridge.message(*packet) for packet in packets)
        for split in range(len(stream) + 1):
            reader = bridge.FrameReader()
            self.assertEqual(reader.feed(stream[:split]) + reader.feed(stream[split:]), packets)
            reader.finish()

    def test_invalid_headers_fail_without_waiting_for_the_payload(self):
        for value in (b'XXXX\x01\x01\0\0', b'TOFD\x02\x01\0\0', b'TOFD\x01\x07\0\0',
                      b'TOFD\x01\x03\xff\xff', b'TOFD\x01\x03\0\x3f', b'TOFD\x01\x01\0\x01'):
            with self.assertRaises(ValueError):
                bridge.FrameReader().feed(bridge.record(value))
        reader = bridge.FrameReader()
        reader.feed(b'\x7eTOFD')
        with self.assertRaises(ConnectionError):
            reader.finish()

    def test_reports_normalize_only_the_unnumbered_hid_layout(self):
        packet = bytes(range(64))
        self.assertEqual(bridge.output_report(output_event(packet)), packet)
        self.assertEqual(bridge.output_report(output_event(b'\0' + packet)), packet)
        for bad in (output_event(bytes(63)), output_event(b'\x01' + packet), output_event(packet)[:-1]):
            with self.assertRaises(ValueError):
                bridge.output_report(bad)

    def test_uhid_writes_are_complete_events(self):
        with patch.object(bridge.os, 'write', return_value=1):
            with self.assertRaisesRegex(OSError, 'Short UHID'):
                bridge.emit(12, 11, b'payload')


class FIDORelay(unittest.TestCase):
    def test_real_socket_transport_acquires_on_first_write_and_releases_on_close(self):
        host, port = socket.socketpair()
        kernel, uhid = socket.socketpair()
        host.settimeout(2)
        kernel.settimeout(2)
        port.setblocking(False)
        failures = []

        original_read = bridge.os.read

        def read_device(fd, count):
            if fd == uhid.fileno():
                header = read_exact(uhid, 4)
                kind, = struct.unpack('<I', header)
                if kind == 6:
                    return header + read_exact(uhid, 4099)
                return header
            return original_read(fd, count)

        nonces = iter([NONCE, bytes(reversed(NONCE))])

        def run():
            try:
                with patch.object(bridge.os, "read", side_effect=read_device):
                    bridge.relay(port.fileno(), uhid.fileno(), nonce=lambda: next(nonces), reacquire_cooldown=0.0)
            except BaseException as error:
                failures.append(error)

        worker = threading.Thread(target=run, daemon=True)
        worker.start()
        try:
            # Opening without writing never acquires the physical key.
            kernel.send(open_event())
            kernel.send(close_event())
            packet = bytes(range(64))
            nonce2 = bytes(reversed(NONCE))
            kernel.send(open_event())
            kernel.send(output_event(b'\0' + packet))
            self.assertEqual(read_exact(host, len(bridge.message(bridge.HELLO, NONCE))),
                             bridge.message(bridge.HELLO, NONCE))
            host.sendall(bridge.message(bridge.READY, NONCE)[:3])
            host.sendall(bridge.message(bridge.READY, NONCE)[3:])
            self.assertEqual(read_exact(host, len(bridge.message(bridge.REPORT, packet))),
                             bridge.message(bridge.REPORT, packet))
            frame = bridge.message(bridge.REPORT, packet)
            host.sendall(frame[:13])
            host.sendall(frame[13:] + frame)
            for _ in range(2):
                self.assertEqual(read_exact(kernel, 70), struct.pack('<IH', 12, 64) + packet)
            # Closing UHID releases the lease back to the Mac while keeping the virtual device.
            kernel.send(close_event())
            self.assertEqual(read_exact(host, len(bridge.message(bridge.BYE))),
                             bridge.message(bridge.BYE))
            # A second guest request uses a distinct nonce and ignores a stale READY from lease 1.
            kernel.send(output_event(packet))
            self.assertEqual(read_exact(host, len(bridge.message(bridge.HELLO, nonce2))),
                             bridge.message(bridge.HELLO, nonce2))
            host.sendall(bridge.message(bridge.READY, NONCE))
            host.sendall(bridge.message(bridge.READY, nonce2))
            self.assertEqual(read_exact(host, len(bridge.message(bridge.REPORT, packet))),
                             bridge.message(bridge.REPORT, packet))
            host.sendall(bridge.message(bridge.BYE))
            worker.join(2)
            self.assertFalse(worker.is_alive())
            self.assertEqual(len(failures), 1)
            self.assertIsInstance(failures[0], ConnectionError)
        finally:
            host.close()
            worker.join(2)
            port.close()
            kernel.close()
            uhid.close()

    def test_open_without_output_never_acquires_the_key(self):
        events = iter([open_event(), close_event(), b''])
        steps = iter([([11], [], []), ([11], [], []), ([10], [], [])])
        writes = []
        with patch.object(bridge.os, 'read', side_effect=lambda *_: next(events)), \
                patch.object(bridge.os, 'write', side_effect=lambda _, data: writes.append(bytes(data)) or len(data)):
            with self.assertRaisesRegex(ConnectionError, 'disconnected'):
                bridge.relay(10, 11, nonce=NONCE, clock=lambda: 0, wait=lambda *_: next(steps), reacquire_cooldown=0.0)
        self.assertEqual(writes, [])

    def test_close_while_acquiring_releases_immediately_once_ready_arrives(self):
        packet = bytes(range(64))
        reads = iter([output_event(packet), close_event(), bridge.message(bridge.READY, NONCE), b''])
        steps = iter([([11], [], []), ([11], [10], []), ([10], [10], []), ([10], [], [])])
        writes = []
        with patch.object(bridge.os, 'read', side_effect=lambda *_: next(reads)), \
                patch.object(bridge.os, 'write', side_effect=lambda _, data: writes.append(bytes(data)) or len(data)):
            with self.assertRaisesRegex(ConnectionError, 'disconnected'):
                bridge.relay(10, 11, nonce=NONCE, clock=lambda: 0, wait=lambda *_: next(steps), reacquire_cooldown=0.0)
        self.assertEqual(b''.join(writes), bridge.message(bridge.HELLO, NONCE) + bridge.message(bridge.BYE))

    def test_legacy_host_cooldown_holds_second_hello_until_elapsed(self):
        packet = bytes(range(64))
        now = [0.0]
        reads = iter([output_event(packet), bridge.message(bridge.READY, NONCE),
                      close_event(), output_event(packet), bridge.message(bridge.READY, NONCE),
                      bridge.message(bridge.BYE)])
        writes = []
        step = [0]

        def wait(*_):
            step[0] += 1
            if step[0] == 1:
                return [11], [], []
            if step[0] == 2:
                return [10], [10], []
            if step[0] == 3:
                now[0] = 0.2
                return [11], [10], []
            if step[0] == 4:
                now[0] = 0.3
                return [11], [10], []
            if step[0] == 5:
                now[0] = 0.8
                return [], [], []
            if step[0] == 6:
                now[0] = 1.1
                return [], [10], []
            if step[0] == 7:
                return [10], [10], []
            return [10], [10], []

        with patch.object(bridge.os, 'read', side_effect=lambda *_: next(reads)), \
                patch.object(bridge.os, 'write', side_effect=lambda _, data: writes.append((now[0], bytes(data))) or len(data)):
            with self.assertRaisesRegex(ConnectionError, 'released'):
                bridge.relay(10, 11, nonce=NONCE, clock=lambda: now[0], wait=wait,
                             reacquire_cooldown=bridge.LEGACY_REACQUIRE_COOLDOWN)
        hello_times = [t for t, chunk in writes if bridge.message(bridge.HELLO, NONCE) in chunk]
        self.assertEqual(len(hello_times), 2)
        self.assertGreaterEqual(hello_times[1] - hello_times[0], 1.05)

    def test_close_readable_alongside_ready_discards_queued_reports(self):
        packet = bytes(range(64))
        uhid_events = iter([output_event(packet), close_event()])
        port_events = iter([bridge.message(bridge.READY, NONCE), b''])
        steps = iter([([11], [], []), ([10, 11], [10], []), ([], [10], []), ([10], [], [])])
        writes = []

        def read(fd, _):
            return next(uhid_events) if fd == 11 else next(port_events)

        with patch.object(bridge.os, 'read', side_effect=read), \
                patch.object(bridge.os, 'write', side_effect=lambda _, data: writes.append(bytes(data)) or len(data)):
            with self.assertRaisesRegex(ConnectionError, 'disconnected'):
                bridge.relay(10, 11, nonce=NONCE, clock=lambda: 0, wait=lambda *_: next(steps), reacquire_cooldown=0.0)
        self.assertEqual(b''.join(writes), bridge.message(bridge.HELLO, NONCE) + bridge.message(bridge.BYE))

    def test_inactivity_releases_lease_even_when_second_reader_holds_uhid_open(self):
        packet = bytes(range(64))
        now = [0.0]
        reads = iter([
            output_event(packet),
            bridge.message(bridge.READY, NONCE),
            bridge.message(bridge.PONG),
            bridge.message(bridge.PONG),
            b'',
        ])
        step = [0]
        writes = []

        def wait(*_):
            step[0] += 1
            if step[0] == 1:
                return [11], [], []
            if step[0] == 2:
                return [10], [10], []
            if step[0] == 3:
                return [], [10], []
            if step[0] == 4:
                now[0] = 6.0
                return [10], [10], []
            if step[0] == 5:
                now[0] = 12.0
                return [10], [10], []
            if step[0] == 6:
                now[0] = 16.0
                return [], [10], []
            if step[0] == 7:
                return [], [10], []
            return [10], [10], []

        with patch.object(bridge.os, 'read', side_effect=lambda *_: next(reads)), \
                patch.object(bridge.os, 'write', side_effect=lambda _, data: writes.append(bytes(data)) or len(data)):
            with self.assertRaisesRegex(ConnectionError, 'disconnected'):
                bridge.relay(10, 11, nonce=NONCE, clock=lambda: now[0], wait=wait,
                             reacquire_cooldown=0.0, idle_timeout=15.0)
        sent = b''.join(writes)
        self.assertIn(bridge.message(bridge.PING), sent)
        self.assertIn(bridge.message(bridge.BYE), sent)

    def test_fast_reacquire_token_detection(self):
        with tempfile.TemporaryDirectory() as directory:
            cmdline = Path(directory) / 'cmdline'
            self.assertFalse(bridge.host_supports_fast_reacquire(str(cmdline)))
            cmdline.write_text('omarchy.qemu_virgl=1 tryomarchy.keyboard=ansi\n')
            self.assertFalse(bridge.host_supports_fast_reacquire(str(cmdline)))
            cmdline.write_text('omarchy.qemu_virgl=1 tryomarchy.fido_fast_reacquire=1\n')
            self.assertTrue(bridge.host_supports_fast_reacquire(str(cmdline)))

    def test_reports_before_ready_are_not_injected_into_the_kernel(self):
        reads = iter([output_event(bytes(64)), bridge.message(bridge.REPORT, bytes(64))])
        steps = iter([([11], [], []), ([10], [], []), ([10], [], [])])
        with patch.object(bridge.os, 'read', side_effect=lambda *_: next(reads)), \
                patch.object(bridge, 'emit') as emit:
            with self.assertRaisesRegex(TimeoutError, 'lease'):
                bridge.relay(10, 11, nonce=NONCE, clock=iter([0, 0, 0, 31]).__next__,
                             wait=lambda *_: next(steps), reacquire_cooldown=0.0)
            emit.assert_not_called()

    def test_stale_ready_and_reports_cannot_activate_a_restarted_guest(self):
        stale = bytes(reversed(NONCE))
        old_report, fresh_report = bytes([0x7e]) * 64, bytes([0x7f]) * 64
        reads = iter([output_event(bytes(64)),
                      bridge.message(bridge.READY, stale), bridge.message(bridge.REPORT, old_report),
                      bridge.message(bridge.PONG), bridge.message(bridge.BYE),
                      bridge.message(bridge.READY, NONCE), bridge.message(bridge.REPORT, fresh_report),
                      bridge.message(bridge.BYE)])
        steps = iter([([11], [], [])] + [([10], [], [])] * 7)
        with patch.object(bridge.os, "read", side_effect=lambda *_: next(reads)), patch.object(bridge, "emit") as emit:
            with self.assertRaisesRegex(ConnectionError, "released"):
                bridge.relay(10, 11, nonce=NONCE, clock=lambda: 0, wait=lambda *_: next(steps), reacquire_cooldown=0.0)
            self.assertEqual(emit.call_args_list, [call(11, 12, struct.pack("<H", 64) + fresh_report)])

    def test_duplicate_ready_ends_a_negotiated_guest_without_injecting_reports(self):
        reads = iter([output_event(bytes(64)), bridge.message(bridge.READY, NONCE), bridge.message(bridge.READY, NONCE)])
        steps = iter([([11], [], []), ([10], [], []), ([10], [], [])])
        with patch.object(bridge.os, "read", side_effect=lambda *_: next(reads)), patch.object(bridge, "emit") as emit:
            with self.assertRaisesRegex(ValueError, "Unexpected"):
                bridge.relay(10, 11, nonce=NONCE, clock=lambda: 0, wait=lambda *_: next(steps), reacquire_cooldown=0.0)
            emit.assert_not_called()

    def test_guest_heartbeats_and_expires_a_silent_host(self):
        now = [0.0]
        iterations = [0]
        writes = []
        packet = bytes(range(64))

        def wait(*_):
            iterations[0] += 1
            if iterations[0] == 1:
                return [11], [], []
            if iterations[0] == 2:
                return [10], [10], []
            if iterations[0] == 3:
                return [], [10], []
            now[0] = 2.1 if iterations[0] == 4 else 11.0
            return [], [10], []

        def read(fd, _):
            return output_event(packet) if fd == 11 else bridge.message(bridge.READY, NONCE)

        def write(fd, data):
            writes.append(bytes(data))
            return len(data)

        with patch.object(bridge.os, 'read', side_effect=read), \
                patch.object(bridge.os, 'write', side_effect=write):
            with self.assertRaisesRegex(TimeoutError, 'lease'):
                bridge.relay(10, 11, nonce=NONCE, clock=lambda: now[0], wait=wait, reacquire_cooldown=0.0)
        self.assertEqual(b''.join(writes),
                         bridge.message(bridge.HELLO, NONCE) + bridge.message(bridge.REPORT, packet)
                         + bridge.message(bridge.PING))

    def test_host_backpressure_is_bounded(self):
        event = output_event(bytes(64))
        reads = iter([event, bridge.message(bridge.READY, NONCE)] + [event] * 240)
        with patch.object(bridge.os, 'read', side_effect=lambda *_: next(reads)), \
                patch.object(bridge.os, 'write', side_effect=BlockingIOError(errno.EAGAIN, 'retry')):
            reads_count = [0]

            def wait(*_):
                reads_count[0] += 1
                if reads_count[0] == 1:
                    return [11], [], []
                if reads_count[0] == 2:
                    return [10], [10], []
                return [11], [10], []

            with self.assertRaises(BufferError):
                bridge.relay(10, 11, nonce=NONCE, clock=lambda: 0, wait=wait, reacquire_cooldown=0.0)


class FIDOSetup(unittest.TestCase):
    def test_setup_drops_privileges_before_handling_the_peer_and_always_releases_fds(self):
        calls = []
        identity = [0]
        account = SimpleNamespace(pw_uid=65534, pw_gid=65534)

        def setuid(uid):
            identity[0] = uid
            calls.append(('setuid', uid))

        def relay(*args):
            self.assertEqual(identity[0], 65534)
            self.assertEqual(calls, [('groups', []), ('setgid', 65534), ('setuid', 65534), ('wait', 11), ('create', 12)])
            raise ConnectionError('synthetic end')

        with patch.object(bridge.os, 'geteuid', side_effect=lambda: identity[0]), \
                patch.object(bridge.os, 'getuid', side_effect=lambda: identity[0]), \
                patch.object(bridge.pwd, 'getpwnam', return_value=account), \
                patch.object(bridge.os, 'open', side_effect=[11, 12]), \
                patch.object(bridge, 'create_device', side_effect=lambda fd: calls.append(('create', fd))), \
                patch.object(bridge, 'wait_for_host', side_effect=lambda fd: calls.append(('wait', fd))), \
                patch.object(bridge.os, 'setgroups', side_effect=lambda groups: calls.append(('groups', groups))), \
                patch.object(bridge.os, 'setgid', side_effect=lambda gid: calls.append(('setgid', gid))), \
                patch.object(bridge.os, 'setuid', side_effect=setuid), \
                patch.object(bridge, 'relay', side_effect=relay), \
                patch.object(bridge.os, 'write') as write, patch.object(bridge.os, 'close') as close:
            with self.assertRaises(ConnectionError):
                bridge.main()
            write.assert_not_called()
            self.assertEqual([call.args[0] for call in close.call_args_list], [12, 11])

    def test_upgrade_activates_updated_fido_helper_without_changing_enablement(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            calls = root / "calls"
            state_file = root / "state"
            installed_helper = root / "installed-helper"
            running_helper = root / "running-helper"
            unit_file = root / "fido.service"
            runtime = root / "run"
            marker = runtime / "fido-unit-present"
            (root / "systemctl").write_text(
                "#!/bin/bash\nprintf \"%s\\n\" \"$*\" >>\"$FIDO_TEST_CALLS\"\n"
                "if [[ $1 == preset && $* == *omarchy-native-fido-bridge.service* ]]; then\n"
                "  [[ $(cat \"$FIDO_TEST_STATE_FILE\") == masked ]] || echo enabled >\"$FIDO_TEST_STATE_FILE\"\n"
                "elif [[ ($1 == restart || $1 == try-restart) && $* == *omarchy-native-fido-bridge.service* ]]; then cp \"$FIDO_TEST_INSTALLED_HELPER\" \"$FIDO_TEST_RUNNING_HELPER\";\n"
                "elif [[ $1 == stop && $* == *omarchy-native-fido-bridge.service* ]]; then : >\"$FIDO_TEST_RUNNING_HELPER\";\n"
                "elif [[ $1 == is-enabled && $* == *omarchy-native-fido-bridge.service* ]]; then cat \"$FIDO_TEST_STATE_FILE\";\n"
                "elif [[ $1 == --global && $2 == is-enabled ]]; then echo disabled; fi\nexit 0\n")
            (root / "vercmp").write_text(
                "#!/bin/bash\na=${1##*-}; b=${2##*-}\n"
                "if (( a < b )); then echo -1; elif (( a > b )); then echo 1; else echo 0; fi\n")
            for program in ("systemctl", "vercmp"):
                (root / program).chmod(0o755)
            source = (ROOT / "try-omarchy/try-omarchy.install").read_text()
            source = source.replace("/run/try-omarchy", str(runtime)).replace(
                "/usr/lib/systemd/system/omarchy-native-fido-bridge.service", str(unit_file))
            install = root / "install"
            install.write_text(source)
            env = {**os.environ, "PATH": str(root) + os.pathsep + os.environ["PATH"],
                   "FIDO_TEST_CALLS": str(calls), "FIDO_TEST_STATE_FILE": str(state_file),
                   "FIDO_TEST_INSTALLED_HELPER": str(installed_helper),
                   "FIDO_TEST_RUNNING_HELPER": str(running_helper)}
            upgrades = ([(63, old) for old in (30, 49, 50, 51, 58, 62)] + [(62, 61), (64, 63)])
            for new_release, old_release in upgrades:
                new, old = f"0.1.0-{new_release}", f"0.1.0-{old_release}"
                for present in (False, True):
                    for state in ("enabled", "disabled", "masked"):
                        with self.subTest(new=new, old=old, present=present, state=state):
                            calls.write_text("")
                            state_file.write_text(state)
                            installed_helper.write_text(old)
                            running_helper.write_text(old)
                            unit_file.unlink(missing_ok=True)
                            marker.unlink(missing_ok=True)
                            if present:
                                unit_file.touch()
                            subprocess.run(["/bin/bash", "-c", "source \"$1\"; declare -F pre_upgrade >/dev/null && pre_upgrade \"$2\" \"$3\"; :",
                                            "bash", str(install), new, old], check=True, capture_output=True, env=env)
                            unit_file.touch()
                            installed_helper.write_text(new)
                            subprocess.run(["/bin/bash", "-c", "source \"$1\"; post_upgrade \"$2\" \"$3\"",
                                            "bash", str(install), new, old], check=True, capture_output=True, env=env)
                            fido_calls = [line for line in calls.read_text().splitlines()
                                          if "omarchy-native-fido-bridge.service" in line]
                            expected = []
                            final_state = state
                            final_helper = old
                            if old_release < 51:
                                if not present:
                                    expected.append("preset omarchy-native-fido-bridge.service")
                                    if state != "masked":
                                        final_state = "enabled"
                                expected.append("is-enabled omarchy-native-fido-bridge.service")
                                if final_state == "enabled":
                                    expected.append("restart --no-block omarchy-native-fido-bridge.service")
                                    final_helper = new
                                else:
                                    expected.append("stop --no-block omarchy-native-fido-bridge.service")
                                    final_helper = ""
                            elif new_release >= 63 and old_release < 63:
                                expected.append("is-enabled omarchy-native-fido-bridge.service")
                                if final_state == "enabled":
                                    expected.append("try-restart --no-block omarchy-native-fido-bridge.service")
                                    final_helper = new
                            self.assertEqual(state_file.read_text().strip(), final_state)
                            self.assertEqual(running_helper.read_text(), final_helper)
                            self.assertEqual(fido_calls, expected)
                            operations = calls.read_text().splitlines()
                            if old_release < 51 or (new_release >= 63 and old_release < 63):
                                self.assertLess(operations.index("daemon-reload"),
                                                operations.index(fido_calls[0]))
                            else:
                                self.assertNotIn("daemon-reload", operations)
                            self.assertFalse(marker.exists())

    def test_fido_service_requires_its_optional_port_before_loading_uhid_or_starting(self):
        service = HELPER.parents[1] / 'systemd/system/omarchy-native-fido-bridge.service'
        lines = service.read_text().splitlines()
        self.assertIn('ConditionPathExists=' + bridge.PORT, lines)
        self.assertIn('After=try-omarchy-host-config.service', lines)
        rules = HELPER.parents[1] / 'udev/rules.d/70-try-omarchy-fido.rules'
        self.assertEqual(bridge.PORT, '/dev/virtio-ports/dev.tryomarchy.fido.v2')
        self.assertIn('ATTR{name}=="dev.tryomarchy.fido.v2", OWNER="root", GROUP="root", MODE="0600"',
                      rules.read_text())

    def test_missing_version_two_port_cannot_fall_back_to_an_active_legacy_channel(self):
        with patch.object(bridge.os, 'geteuid', return_value=0), \
                patch.object(bridge.pwd, 'getpwnam', return_value=SimpleNamespace(pw_uid=65534)), \
                patch.object(bridge.os, 'open', side_effect=FileNotFoundError()) as opened, \
                patch.object(bridge.os, 'write') as written:
            with self.assertRaises(FileNotFoundError):
                bridge.main()
            self.assertEqual([call.args[0] for call in opened.call_args_list], [bridge.PORT])
            written.assert_not_called()

    def test_absent_host_is_awaited_with_bounded_backoff_before_the_device_exists(self):
        reads = iter([b'', b'', b'', b'', bridge.message(bridge.BYE)])

        def read(fd, _):
            self.assertEqual(fd, 11)
            value = next(reads)
            if isinstance(value, BaseException):
                raise value
            return value

        sleeps = []
        with patch.object(bridge.os, 'read', side_effect=read):
            bridge.wait_for_host(11, sleep=sleeps.append)
        self.assertEqual(sleeps, [1, 2, 2, 2])
        with patch.object(bridge.os, 'read', side_effect=BlockingIOError(errno.EAGAIN, 'connected')):
            bridge.wait_for_host(11, sleep=sleeps.append)
        self.assertEqual(len(sleeps), 4)

    def test_unprivileged_invocation_does_not_open_a_device(self):
        with patch.object(bridge.os, 'geteuid', return_value=1000), patch.object(bridge.os, 'open') as opened:
            with self.assertRaises(PermissionError):
                bridge.main()
            opened.assert_not_called()


class FIDOTransientIO(unittest.TestCase):
    def run_session(self, read, write, wait, *, clock=lambda: 0, failure=ConnectionError, reason='released'):
        original_relay = bridge.relay

        with patch.object(bridge.os, 'geteuid', return_value=0), \
                patch.object(bridge.pwd, 'getpwnam', return_value=SimpleNamespace(pw_uid=65534)), \
                patch.object(bridge.os, 'open', side_effect=[11, 12]) as opened, \
                patch.object(bridge, 'create_device') as created, patch.object(bridge, 'drop_privileges'), patch.object(bridge, 'wait_for_host'), \
                patch.object(bridge.os, 'read', side_effect=read), \
                patch.object(bridge.os, 'write', side_effect=write), \
                patch.object(bridge.os, 'close') as closed, patch.object(bridge, 'emit') as emitted:
            def wait_while_open(*args):
                created.assert_called_once_with(12)
                closed.assert_not_called()
                return wait(*args)

            with patch.object(bridge, 'relay', side_effect=lambda p, u: original_relay(
                    p, u, clock=clock, wait=wait_while_open, nonce=NONCE, reacquire_cooldown=0.0)):
                with self.assertRaisesRegex(failure, reason):
                    bridge.main()
            self.assertEqual(opened.call_count, 2)
            self.assertEqual(closed.call_args_list, [call(12), call(11)])
        return emitted.call_args_list

    def test_temporary_reads_preserve_the_negotiated_device_and_partial_frame(self):
        packet = bytes([0x7d, 0x7e, 0x7f, 0]) * 16
        frame = bridge.message(bridge.REPORT, packet)
        for error in (BlockingIOError(errno.EAGAIN, 'retry'), InterruptedError(errno.EINTR, 'retry')):
            with self.subTest(error=type(error).__name__):
                reads = iter([output_event(packet), bridge.message(bridge.READY, NONCE), frame[:10], error,
                              frame[10:], bridge.message(bridge.BYE)])
                steps = iter([([12], [], [])] + [([11], [11], [])] * 6)

                def read(fd, _):
                    value = next(reads)
                    if isinstance(value, BaseException):
                        raise value
                    return value

                emitted = self.run_session(read, lambda _, data: len(data),
                                           lambda *_: next(steps))
                self.assertEqual(emitted, [call(12, 12, struct.pack('<H', 64) + packet)])

    def test_partial_writes_retry_the_same_bytes_without_recreating_the_device(self):
        packet = bytes([0x7e, 0x7f, 0x7d, 1]) * 16
        frame = bridge.message(bridge.REPORT, packet)
        reads = iter([output_event(packet), bridge.message(bridge.READY, NONCE),
                      bridge.message(bridge.REPORT, packet), bridge.message(bridge.BYE)])
        steps = iter([([12], [], []), ([], [11], []), ([11], [], [])] + [([], [11], [])] * 4
                     + [([11], [], []), ([11], [], [])])
        results = iter([len(bridge.message(bridge.HELLO, NONCE)), 5,
                        BlockingIOError(errno.EAGAIN, 'retry'), InterruptedError(errno.EINTR, 'retry'),
                        len(frame) - 5])
        wire = bytearray()
        attempts = []

        def write(fd, data):
            self.assertEqual(fd, 11)
            attempts.append(bytes(data))
            result = next(results)
            if isinstance(result, BaseException):
                raise result
            wire.extend(data[:result])
            return result

        emitted = self.run_session(lambda *_: next(reads), write, lambda *_: next(steps))
        self.assertEqual(attempts, [bridge.message(bridge.HELLO, NONCE), frame] + [frame[5:]] * 3)
        self.assertEqual(bytes(wire), bridge.message(bridge.HELLO, NONCE) + frame)
        self.assertEqual(bridge.FrameReader().feed(wire), [(bridge.HELLO, NONCE), (bridge.REPORT, packet)])
        self.assertEqual(emitted, [call(12, 12, struct.pack('<H', 64) + packet)])

    def test_persistent_temporary_errors_do_not_renew_the_lease(self):
        for operation in ('read', 'write'):
            with self.subTest(operation=operation):
                now = [0]
                iterations = [0]

                def wait(readable, writable, *rest):
                    iterations[0] += 1
                    self.assertLess(iterations[0], 20)
                    if iterations[0] == 1:
                        return [12], [], []
                    if iterations[0] == 2:
                        return [11], writable, []
                    now[0] += 1
                    return ([11] if operation == 'read' else []), writable, []

                def read(fd, _):
                    if fd == 12:
                        return output_event(bytes(64))
                    if iterations[0] == 2:
                        return bridge.message(bridge.READY, NONCE)
                    raise BlockingIOError(errno.EAGAIN, 'retry')

                def write(_, data):
                    if iterations[0] == 2 or operation == 'read':
                        return len(data)
                    raise BlockingIOError(errno.EAGAIN, 'retry')

                self.run_session(read, write, wait, clock=lambda: now[0], failure=TimeoutError, reason='lease')
                self.assertEqual(now[0], 10)

    def test_terminal_port_errors_close_the_device(self):
        for terminal in ('eof', 'malformed', 'broken-pipe', 'zero-write'):
            with self.subTest(terminal=terminal):
                reads = iter([output_event(bytes(64)), bridge.message(bridge.READY, NONCE),
                              b'\x7ebad\x7f' if terminal == 'malformed' else b''])
                step = [0]

                def wait(readable, writable, *rest):
                    step[0] += 1
                    if step[0] == 1:
                        return [12], [], []
                    return [11], writable, []

                def write(_, data):
                    if terminal == 'broken-pipe':
                        raise BrokenPipeError(errno.EPIPE, 'closed')
                    return 0 if terminal == 'zero-write' else len(data)

                failure = ValueError if terminal == 'malformed' else OSError
                self.run_session(lambda *_: next(reads), write, wait, failure=failure, reason='')


class FIDOShutdown(unittest.TestCase):
    def stopped_stream(self, cut, *, stop='interrupt', close_error=False):
        packet = bytes([1, 2, 3, 4, 0x90, 0, 200]) + bytes(range(57))
        wire = bytearray()
        iterations = 0
        writes = 0
        original_relay = bridge.relay
        failure = (KeyboardInterrupt if stop in ('interrupt', 'during-write') else
                   BufferError if stop == 'backpressure' else OSError)
        if cut == 0 and stop != 'during-write':
            failure = ConnectionError
        if close_error:
            failure = OSError

        def wait(*_):
            nonlocal iterations
            iterations += 1
            if iterations == 1:
                return [12], [], []
            if iterations == 2:
                return [], [11], []
            if iterations == 3:
                return [11], [], []
            if iterations == 4 or stop == 'broken-pipe':
                return [], [11], []
            if stop == 'backpressure':
                self.assertLess(iterations, 300)
                return [12], [], []
            raise KeyboardInterrupt('Synthetic service stop')

        def write(fd, data):
            nonlocal writes
            self.assertEqual(fd, 11)
            writes += 1
            if writes == 3 and stop == 'broken-pipe':
                raise BrokenPipeError(bridge.errno.EPIPE, 'Synthetic transport failure')
            count = cut if writes == 2 else len(data)
            wire.extend(bytes(data[:count]))
            if writes == 2 and stop == 'during-write':
                raise KeyboardInterrupt('Stop after the transport accepted bytes')
            return count

        def close(fd):
            if fd == 12 and close_error:
                raise OSError('Synthetic UHID close failure')

        with patch.object(bridge.os, 'geteuid', return_value=0), \
                patch.object(bridge.pwd, 'getpwnam', return_value=SimpleNamespace(pw_uid=65534)), \
                patch.object(bridge.os, 'open', side_effect=[11, 12]), \
                patch.object(bridge, 'create_device'), patch.object(bridge, 'drop_privileges'), patch.object(bridge, 'wait_for_host'), \
                patch.object(bridge.os, 'read', side_effect=lambda fd, _: bridge.message(bridge.READY, NONCE)
                             if fd == 11 else output_event(packet)), \
                patch.object(bridge.os, 'write', side_effect=write), \
                patch.object(bridge.os, 'close', side_effect=close) as closed, \
                patch.object(bridge, 'relay', side_effect=lambda p, u: original_relay(
                    p, u, clock=lambda: 0, wait=wait, nonce=NONCE, reacquire_cooldown=0.0)):
            with self.assertRaises(failure):
                bridge.main()
            self.assertEqual([call.args[0] for call in closed.call_args_list], [12, 11])
        return bytes(wire), packet

    def assert_safe_stream(self, wire, packet, cut):
        reader = bridge.FrameReader()
        frames = reader.feed(wire)
        reports = [payload for kind, payload in frames if kind == bridge.REPORT]
        self.assertEqual(reports, [packet] if cut == len(bridge.message(bridge.REPORT, packet)) else [])
        self.assertEqual(wire, bridge.message(bridge.HELLO, NONCE) + bridge.message(bridge.REPORT, packet)[:cut])
        if cut in (0, len(bridge.message(bridge.REPORT, packet))):
            reader.finish()
        else:
            with self.assertRaises(ConnectionError):
                reader.finish()

    def test_service_stop_cannot_complete_or_corrupt_a_partial_report(self):
        for cut in range(75):
            with self.subTest(cut=cut):
                wire, packet = self.stopped_stream(cut)
                self.assert_safe_stream(wire, packet, cut)

    def test_signal_after_transport_accepts_bytes_cannot_corrupt_a_report(self):
        for cut in (0, 1, 8, 64, 73, 74):
            with self.subTest(cut=cut):
                wire, packet = self.stopped_stream(cut, stop='during-write')
                self.assert_safe_stream(wire, packet, cut)

    def test_failed_writes_and_backpressure_cannot_append_bytes_on_cleanup(self):
        for stop in ('broken-pipe', 'backpressure'):
            with self.subTest(stop=stop):
                wire, packet = self.stopped_stream(64, stop=stop)
                self.assert_safe_stream(wire, packet, 64)

    def test_uhid_close_failure_still_closes_the_transport_without_writing(self):
        wire, packet = self.stopped_stream(64, close_error=True)
        self.assert_safe_stream(wire, packet, 64)


if __name__ == '__main__':
    unittest.main()
