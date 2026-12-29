#!/usr/bin/env python3
"""Verify QEMU's live usb-redir Unix socket accepts a usbredir hello handshake."""

from __future__ import annotations

import json
import socket
import struct
import sys

USB_REDIR_HELLO = 0
HEADER_32BIT_FMT = "<III"
HEADER_32BIT_SIZE = struct.calcsize(HEADER_32BIT_FMT)


def recv_exact(sock: socket.socket, count: int) -> bytes:
    buf = bytearray()
    while len(buf) < count:
        chunk = sock.recv(count - len(buf))
        if not chunk:
            raise RuntimeError(f"unexpected EOF after {len(buf)} of {count} bytes")
        buf.extend(chunk)
    return bytes(buf)


def check_eject_socket(eject_sock_path: str) -> None:
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as sock:
        sock.settimeout(5.0)
        sock.connect(eject_sock_path)
        sock.sendall(b'{"id":1,"op":"ping"}\n')
        buf = bytearray()
        while len(buf) < 4096:
            chunk = sock.recv(256)
            if not chunk:
                raise RuntimeError("unexpected EOF on usb-eject socket")
            buf.extend(chunk)
            if b"\n" in buf:
                break
        line = bytes(buf).split(b"\n", 1)[0].decode("utf-8", errors="replace")
        reply = json.loads(line)
        if reply != {"id": 1, "status": "ready", "version": 1}:
            raise RuntimeError(f"unexpected usb-eject reply: {reply!r}")
        print("usb-eject handshake ok: ready v1")


def main() -> int:
    if len(sys.argv) not in (2, 3):
        print("usage: usb-redir-check.py SOCKET_PATH [EJECT_SOCKET_PATH]", file=sys.stderr)
        return 64
    sock_path = sys.argv[1]
    version = b"omarchy-e2e-usb-redir".ljust(64, b"\x00")
    caps = struct.pack("<I", 0)
    payload = version + caps
    hello = struct.pack(HEADER_32BIT_FMT, USB_REDIR_HELLO, len(payload), 0) + payload

    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as sock:
        sock.settimeout(5.0)
        sock.connect(sock_path)
        sock.sendall(hello)
        raw_header = recv_exact(sock, HEADER_32BIT_SIZE)
        pkt_type, pkt_len, _pkt_id = struct.unpack(HEADER_32BIT_FMT, raw_header)
        if pkt_type != USB_REDIR_HELLO:
            raise RuntimeError(f"expected usb_redir_hello (0), got packet type {pkt_type}")
        if pkt_len < 64 or pkt_len > 4096:
            raise RuntimeError(f"unexpected hello length {pkt_len}")
        body = recv_exact(sock, pkt_len)
        peer_version = body[:64].split(b"\x00", 1)[0].decode("utf-8", errors="replace")
        if "qemu" not in peer_version.lower():
            raise RuntimeError(f"unexpected peer version: {peer_version!r}")
        print(f"usb-redir handshake ok: {peer_version}")

    if len(sys.argv) == 3:
        check_eject_socket(sys.argv[2])
    return 0


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except Exception as exc:
        print(f"usb-redir check failed: {exc}", file=sys.stderr)
        raise SystemExit(1)
