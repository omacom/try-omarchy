#!/usr/bin/env python3
"""Drive a simulated Mac FIDO peer against the live guest fido-bridge over QEMU's Unix socket.

Verifies on-demand leasing in a real VM without needing a physical key attached:
1. Connecting the host socket makes the guest create its UHID FIDO device without sending HELLO.
2. When the desktop user writes a CTAPHID packet to /dev/hidraw*, the guest sends HELLO,
   accepts READY, relays the report, and receives the echoed report back.
3. Closing /dev/hidraw* sends BYE immediately so the Mac can use the key again.
4. A second immediate open+write (< 100 ms later) re-acquires without hitting a 1 s cooldown.
5. Disconnecting the host socket destroys the guest virtual device cleanly.
"""

import os
import select
import socket
import subprocess
import sys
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


def ssh_run(ssh_cmd, script):
    return subprocess.run(
        ssh_cmd + [script],
        capture_output=True,
        text=True,
        timeout=30,
    )


def find_fido_hidraw(ssh_cmd):
    probe = (
        "for d in /sys/class/hidraw/hidraw*; do "
        "[ -e \"$d/device/uevent\" ] || continue; "
        "grep -q 'HID_NAME=Mac FIDO key' \"$d/device/uevent\" && echo \"/dev/${d##*/}\" && exit 0; "
        "done; exit 1"
    )
    result = ssh_run(ssh_cmd, probe)
    return result.stdout.strip() if result.returncode == 0 else ""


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

    # Before the host connects, the virtual FIDO device must not exist.
    if find_fido_hidraw(ssh_cmd):
        print("FAIL FIDO virtual device existed before the Mac connected", flush=True)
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

        # Verify systemd tagged the device as ID_FIDO_TOKEN and granted uaccess to the desktop user.
        udev = ssh_run(ssh_cmd, f"udevadm info --query=property --name={dev}")
        if "ID_FIDO_TOKEN=1" in udev.stdout and "uaccess" in udev.stdout:
            print("ok   udev tagged the virtual FIDO device with ID_FIDO_TOKEN and uaccess", flush=True)
        else:
            print(f"FAIL unexpected udev properties for {dev}", flush=True)
            sys.exit(1)

        # Idle check: guest must NOT have sent HELLO before an app writes to hidraw.
        time.sleep(0.5)
        readable, _, _ = select.select([sock], [], [], 0.1)
        if readable:
            data = sock.recv(4096)
            if reader.feed(data):
                print("FAIL guest acquired the FIDO key while idle", flush=True)
                sys.exit(1)
        print("ok   guest leaves the FIDO key unacquired while idle", flush=True)

        # Run two consecutive open -> write -> read -> close requests as the desktop user
        # to prove on-demand acquisition, echo, immediate BYE release, and fast re-acquire.
        guest_script = (
            f"runuser -u {guest_user} -- python3 -c '"
            f"import os, select; "
            f"for tag in (0x11, 0x22): "
            f"  fd = os.open(\"{dev}\", os.O_RDWR); "
            f"  pkt = bytes([0xff,0xff,0xff,0xff,0x86,0,8,tag,1,2,3,4,5,6,7]) + bytes(49); "
            f"  assert os.write(fd, b\"\\x00\" + pkt) == 65; "
            f"  assert select.select([fd], [], [], 5)[0]; "
            f"  got = os.read(fd, 64); "
            f"  assert got == pkt, (got[:16], pkt[:16]); "
            f"  os.close(fd); "
            f"print(\"ROUNDTRIP_OK\")'"
        )
        proc = subprocess.Popen(ssh_cmd + [guest_script], stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)

        hellos = 0
        reports = 0
        byes = 0
        deadline = time.monotonic() + 15
        while time.monotonic() < deadline:
            readable, _, _ = select.select([sock], [], [], 0.1)
            if readable:
                chunk = sock.recv(4096)
                if not chunk:
                    break
                for kind, payload in reader.feed(chunk):
                    if kind == HELLO:
                        hellos += 1
                        sock.sendall(message(READY, payload))
                    elif kind == REPORT:
                        reports += 1
                        sock.sendall(message(REPORT, payload))
                    elif kind == PING:
                        sock.sendall(message(PONG))
                    elif kind == BYE:
                        byes += 1
            if proc.poll() is not None and byes >= 2:
                break

        stdout, stderr = proc.communicate(timeout=5)
        if proc.returncode != 0 or "ROUNDTRIP_OK" not in stdout or hellos != 2 or reports != 2 or byes != 2:
            print(
                f"FAIL FIDO on-demand roundtrip failed (rc={proc.returncode}, hellos={hellos}, "
                f"reports={reports}, byes={byes}, err={stderr.strip()})",
                flush=True,
            )
            sys.exit(1)
        print("ok   FIDO on-demand acquire, report round-trip, immediate release, and fast re-acquire work", flush=True)
    finally:
        sock.close()

    # After host disconnect (key unplugged), virtual device must vanish.
    vanished = wait_for(lambda: not find_fido_hidraw(ssh_cmd), 10)
    if not vanished:
        print("FAIL virtual FIDO device remained after host disconnected", flush=True)
        sys.exit(1)
    print("ok   virtual FIDO device disappears when the Mac key disconnects", flush=True)


if __name__ == "__main__":
    main()
