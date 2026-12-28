#!/usr/bin/env python3
"""Verify a gzipped tar archive's canonical source-tree SHA-256 before extraction.

GitLab archive endpoints re-pack the same commit with different top-level directory
prefixes or gzip headers across server upgrades. Hashing every entry's normalized
relative path, type, executable bit, symlink target, and file bytes pins the exact
source tree while ignoring volatile archive wrappers.
"""

from __future__ import annotations

import hashlib
import os
import posixpath
import sys
import tarfile


def tree_sha256(archive_path: str) -> str:
    entries: dict[str, tuple[str, int, bytes]] = {}
    root_name: str | None = None

    with tarfile.open(archive_path, "r:*") as tf:
        for member in tf.getmembers():
            raw = member.name
            if "\x00" in raw:
                raise ValueError(f"archive member contains NUL byte: {raw!r}")
            while raw.startswith("./"):
                raw = raw[2:]
            raw = raw.rstrip("/")
            if not raw:
                continue
            if raw.startswith("/"):
                raise ValueError(f"archive member has absolute path: {member.name!r}")

            parts = raw.split("/")
            if any(part in ("", ".", "..") for part in parts):
                raise ValueError(f"archive member has unsafe path: {member.name!r}")

            if root_name is None:
                root_name = parts[0]
            elif parts[0] != root_name:
                raise ValueError(
                    f"archive has multiple top-level roots: {root_name!r} and {parts[0]!r}"
                )

            if len(parts) == 1:
                if not member.isdir():
                    raise ValueError(f"top-level archive entry is not a directory: {member.name!r}")
                continue

            rel = "/".join(parts[1:])
            if rel in entries:
                raise ValueError(f"duplicate archive member: {rel!r}")

            if member.isdir():
                entries[rel] = ("d", 0, b"")
            elif member.isreg():
                extracted = tf.extractfile(member)
                if extracted is None:
                    raise ValueError(f"unreadable regular file in archive: {rel!r}")
                file_hash = hashlib.sha256()
                while True:
                    chunk = extracted.read(65536)
                    if not chunk:
                        break
                    file_hash.update(chunk)
                exec_bit = 1 if (member.mode & 0o111) else 0
                entries[rel] = ("f", exec_bit, file_hash.digest())
            elif member.issym():
                target = member.linkname
                if "\x00" in target or target.startswith("/"):
                    raise ValueError(f"unsafe symlink target in archive: {rel!r} -> {target!r}")
                parent = posixpath.dirname(rel)
                resolved = posixpath.normpath(posixpath.join(parent, target))
                if resolved == ".." or resolved.startswith("../"):
                    raise ValueError(f"symlink escapes archive root: {rel!r} -> {target!r}")
                entries[rel] = ("l", 0, target.encode("utf-8"))
            else:
                raise ValueError(f"unsupported archive member type for {rel!r}")

    if root_name is None or not entries:
        raise ValueError("archive contains no source files")

    digest = hashlib.sha256()
    for rel in sorted(entries):
        kind, exec_bit, payload = entries[rel]
        rel_bytes = rel.encode("utf-8")
        digest.update(f"{kind}:{exec_bit}:{len(rel_bytes)}:".encode("ascii"))
        digest.update(rel_bytes)
        digest.update(f":{len(payload)}:".encode("ascii"))
        digest.update(payload)
        digest.update(b"\n")
    return digest.hexdigest()


def main(argv: list[str]) -> int:
    if len(argv) not in (2, 3):
        print(f"usage: {os.path.basename(argv[0])} ARCHIVE [EXPECTED_SHA256]", file=sys.stderr)
        return 64

    try:
        actual = tree_sha256(argv[1])
    except (OSError, tarfile.TarError, ValueError) as exc:
        print(f"verify-tar-tree: {exc}", file=sys.stderr)
        return 1

    if len(argv) == 2:
        print(actual)
        return 0

    expected = argv[2]
    if actual != expected:
        print(
            f"verify-tar-tree: source tree checksum mismatch: expected {expected}, got {actual}",
            file=sys.stderr,
        )
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
