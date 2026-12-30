#!/usr/bin/env python3
"""Drive a simulated Mac FIDO peer against the live guest fido-bridge over QEMU's Unix socket.

Verifies on-demand leasing in a real VM without needing a physical key attached:
1. Before host connect, no virtual FIDO device exists.
2. Connecting the host socket makes the guest create its UHID FIDO device without sending HELLO.
3. Writing a CTAPHID packet to /dev/hidraw* triggers HELLO, READY, REPORT round-trip.
4. Closing /dev/hidraw* sends BYE immediately so the Mac can use the key again.
5. A second immediate open+write re-acquires quickly (< 0.8 s after BYE, proving fast re-acquire).
6. Disconnecting the host socket destroys the guest virtual device cleanly.
"""

import select
import socket
import subprocess
import sys
import textwrap
import time


HELLO, READY, REPORT, PING, PONG, BYE = range(1, 7)


def record(payload):
    wire = bytearray([0x7e])
    for byte in payload:
        wire.extend((0x7d, byte ^ 0x20) if byte in (0x7d, 0x7e, 0x7f) else (byte,))
    wire.append(0x7f)
    return bytes(wire)


def message(kind, payload=b""):
    return record(b"TOFD" + bytes([2, kind]) + len(payload).to_bytes(2, "big") + payload)


class FrameReader:
    def __init__(self):
        self.buffer = bytearray()
        self.started = False
        self.escaped = False

    def feed(self, chunk):
        frames = []
        for byte in chunk:
            if byte == 0x7e:
                self.buffer.clear()
                self.started = True
                self.escaped = False
                continue
            if not self.started:
                continue
            if byte == 0x7f:
                if self.escaped or len(self.buffer) < 8 or len(self.buffer) != 8 + self.buffer[7]:
                    raise ValueError("Incomplete FIDO record")
                frames.append((self.buffer[5], bytes(self.buffer[8:])))
                self.buffer.clear()
                self.started = False
                continue
            if byte == 0x7d and not self.escaped:
                self.escaped = True
                continue
            self.buffer.append(byte ^ 0x20 if self.escaped else byte)
            self.escaped = False
        return frames


def ssh_run(ssh_cmd, remote_cmd, *, stdin_text=None):
    return subprocess.run(
        ssh_cmd + [remote_cmd],
        input=stdin_text,
        capture_output=True,
        text=True,
        timeout=30,
    )


def find_fido_hidraw(ssh_cmd):
    probe = (
        "for d in /sys/class/hidraw/hidraw*; do "
        "[ -e \"$d/device/uevent\" ] || continue; "
        "grep -q 'HID_NAME=Mac FIDO key' \"$d/device/uevent\" && echo \"FOUND:/dev/${d##*/}\" && exit 0; "
        "done; echo NONE"
    )
    result = ssh_run(ssh_cmd, probe)
    if result.returncode != 0:
        raise RuntimeError(f"SSH probe failed (rc={result.returncode}): {result.stderr.strip()}")
    line = result.stdout.strip()
    if line == "NONE":
        return None
    if line.startswith("FOUND:"):
        return line[len("FOUND:"):]
    raise RuntimeError(f"Unexpected SSH probe output: {line!r}")


def wait_for(predicate, timeout_s):
    deadline = time.monotonic() + timeout_s
    while time.monotonic() < deadline:
        value = predicate()
        if value:
            return value
        time.sleep(0.25)
    return None


def main():
    if len(sys.argv) < 4:
        print("Usage: fido-check.py SOCKET_PATH GUEST_USER SSH_CMD...", file=sys.stderr)
        sys.exit(64)

    socket_path = sys.argv[1]
    guest_user = sys.argv[2]
    ssh_cmd = sys.argv[3:]

    try:
        initial = find_fido_hidraw(ssh_cmd)
    except RuntimeError as error:
        print(f"FAIL could not probe guest hidraw before host connect: {error}", flush=True)
        sys.exit(1)
    if initial is not None:
        print(f"FAIL FIDO virtual device {initial} existed before the Mac connected", flush=True)
        sys.exit(1)
    print("ok   no virtual FIDO device exists while the selected key is absent", flush=True)

    sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    sock.connect(socket_path)
    sock.setblocking(False)
    reader = FrameReader()
    try:
        dev = wait_for(lambda: find_fido_hidraw(ssh_cmd), 15)
        if not dev:
            print("FAIL guest did not create Mac FIDO key after host connected", flush=True)
            sys.exit(1)
        print(f"ok   guest created virtual FIDO device {dev}", flush=True)

        udev = ssh_run(ssh_cmd, f"udevadm info --query=property --name={dev}")
        if udev.returncode == 0 and "ID_FIDO_TOKEN=1" in udev.stdout and "uaccess" in udev.stdout:
            print("ok   udev tagged the virtual FIDO device with ID_FIDO_TOKEN and uaccess", flush=True)
        else:
            print(f"FAIL unexpected udev properties for {dev} (rc={udev.returncode})", flush=True)
            sys.exit(1)

        time.sleep(0.5)
        readable, _, _ = select.select([sock], [], [], 0.1)
        if readable:
            data = sock.recv(4096)
            if reader.feed(data):
                print("FAIL guest acquired the FIDO key while idle", flush=True)
                sys.exit(1)
        print("ok   guest leaves the FIDO key unacquired while idle", flush=True)

        guest_program = textwrap.dedent(f"""\
            import os, select
            for tag in (0x11, 0x22):
                fd = os.open({dev!r}, os.O_RDWR)
                pkt = bytes([0xff, 0xff, 0xff, 0xff, 0x86, 0, 8, tag, 1, 2, 3, 4, 5, 6, 7]) + bytes(49)
                assert os.write(fd, b"\\x00" + pkt) == 65
                assert select.select([fd], [], [], 5)[0]
                got = os.read(fd, 64)
                assert got == pkt, (got[:16], pkt[:16])
                os.close(fd)
            print("ROUNDTRIP_OK")
        """)
        proc = subprocess.Popen(
            ssh_cmd + [f"runuser -u {guest_user} -- python3 -"],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
        )
        proc.stdin.write(guest_program)
        proc.stdin.close()
        proc.stdin = None

        sequence = []
        hello_times = []
        bye_times = []
        nonces = []
        deadline = time.monotonic() + 15
        while time.monotonic() < deadline:
            readable, _, _ = select.select([sock], [], [], 0.05)
            if readable:
                chunk = sock.recv(4096)
                if not chunk:
                    break
                now = time.monotonic()
                for kind, payload in reader.feed(chunk):
                    if kind == HELLO:
                        sequence.append("HELLO")
                        hello_times.append(now)
                        nonces.append(payload)
                        sock.sendall(message(READY, payload))
                    elif kind == REPORT:
                        sequence.append("REPORT")
                        sock.sendall(message(REPORT, payload))
                    elif kind == PING:
                        sock.sendall(message(PONG))
                    elif kind == BYE:
                        sequence.append("BYE")
                        bye_times.append(now)
            if proc.poll() is not None and len(bye_times) >= 2:
                break

        try:
            stdout, stderr = proc.communicate(timeout=5)
        except subprocess.TimeoutExpired:
            proc.kill()
            stdout, stderr = proc.communicate()
            print(f"FAIL FIDO guest roundtrip timed out (seq={sequence}, err={stderr.strip()})", flush=True)
            sys.exit(1)
        expected_sequence = ["HELLO", "REPORT", "BYE", "HELLO", "REPORT", "BYE"]
        distinct_nonces = len(nonces) == 2 and nonces[0] != nonces[1]
        reacquire_gap = (hello_times[1] - bye_times[0]) if len(hello_times) >= 2 and len(bye_times) >= 1 else 999.0
        if proc.returncode != 0 or "ROUNDTRIP_OK" not in stdout or sequence != expected_sequence or not distinct_nonces:
            print(
                f"FAIL FIDO on-demand roundtrip failed (rc={proc.returncode}, seq={sequence}, "
                f"distinct_nonces={distinct_nonces}, err={stderr.strip()})",
                flush=True,
            )
            sys.exit(1)
        if reacquire_gap >= 0.8:
            print(f"FAIL FIDO fast re-acquire took {reacquire_gap:.3f}s (expected < 0.8s)", flush=True)
            sys.exit(1)
        print(
            f"ok   FIDO on-demand acquire, report round-trip, immediate release, and fast re-acquire work ({reacquire_gap * 1000:.0f} ms gap)",
            flush=True,
        )
    finally:
        sock.close()

    try:
        vanished = wait_for(lambda: find_fido_hidraw(ssh_cmd) is None, 10)
    except RuntimeError as error:
        print(f"FAIL could not verify virtual FIDO removal: {error}", flush=True)
        sys.exit(1)
    if not vanished:
        print("FAIL virtual FIDO device remained after host disconnected", flush=True)
        sys.exit(1)
    print("ok   virtual FIDO device disappears when the Mac key disconnects", flush=True)


if __name__ == "__main__":
    main()
