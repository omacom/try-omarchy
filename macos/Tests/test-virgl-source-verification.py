#!/usr/bin/env python3
"""Check canonical tar-tree verification for the pinned virglrenderer source."""

from __future__ import annotations

import io
from pathlib import Path
import re
import subprocess
import sys
import tarfile
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[2]
VERIFIER = ROOT / "macos/verify-tar-tree.py"
BUILDER = ROOT / "macos/build-qemu-gpu-runtime.sh"


def make_archive(path: Path, mode: str, entries: list[tuple[str, str, bytes | str, int]]) -> None:
    with tarfile.open(path, mode) as tf:
        for name, kind, payload, file_mode in entries:
            info = tarfile.TarInfo(name=name)
            info.mode = file_mode
            if kind == "d":
                info.type = tarfile.DIRTYPE
                tf.addfile(info)
            elif kind == "f":
                assert isinstance(payload, bytes)
                info.type = tarfile.REGTYPE
                info.size = len(payload)
                tf.addfile(info, io.BytesIO(payload))
            elif kind == "l":
                assert isinstance(payload, str)
                info.type = tarfile.SYMTYPE
                info.linkname = payload
                tf.addfile(info)
            elif kind == "h":
                assert isinstance(payload, str)
                info.type = tarfile.LNKTYPE
                info.linkname = payload
                tf.addfile(info)
            else:
                raise AssertionError(kind)


def run_verifier(*args: str) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        [sys.executable, str(VERIFIER), *args],
        capture_output=True,
        text=True,
        check=False,
    )


class VirglSourceVerificationTests(unittest.TestCase):
    def test_builder_pins_virglrenderer_tree_hash(self) -> None:
        builder = BUILDER.read_text(encoding="utf-8")
        self.assertIn('verify_tar_tree="$native_dir/verify-tar-tree.py"', builder)
        self.assertRegex(builder, re.compile(r"^virgl_tree_sha256=[a-f0-9]{64}$", re.M))
        self.assertIn(
            'obtain_and_verify_tree "virglrenderer source" "$virgl_url" "$virgl_tree_sha256" "$virgl_archive"',
            builder,
        )
        self.assertIn(
            'tar -xf "$virgl_archive" -C "$source_parent/$virgl_source_root" --strip-components=1',
            builder,
        )

    def test_identical_tree_matches_across_root_prefix_and_compression(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            tmp = Path(directory)
            gz = tmp / "a.tar.gz"
            bz2 = tmp / "b.tar.bz2"
            make_archive(gz, "w:gz", [
                ("virglrenderer-1.3.0/", "d", b"", 0o755),
                ("virglrenderer-1.3.0/src/", "d", b"", 0o755),
                ("virglrenderer-1.3.0/src/a.c", "f", b"int main(void) { return 0; }\n", 0o644),
                ("virglrenderer-1.3.0/run.sh", "f", b"#!/bin/sh\n", 0o755),
                ("virglrenderer-1.3.0/src/link.c", "l", "a.c", 0o777),
            ])
            make_archive(bz2, "w:bz2", [
                ("virglrenderer-virglrenderer-1.3.0/", "d", b"", 0o755),
                ("virglrenderer-virglrenderer-1.3.0/run.sh", "f", b"#!/bin/sh\n", 0o755),
                ("virglrenderer-virglrenderer-1.3.0/src/", "d", b"", 0o755),
                ("virglrenderer-virglrenderer-1.3.0/src/link.c", "l", "a.c", 0o777),
                ("virglrenderer-virglrenderer-1.3.0/src/a.c", "f", b"int main(void) { return 0; }\n", 0o644),
            ])
            h_gz = run_verifier(str(gz))
            h_bz2 = run_verifier(str(bz2))
            self.assertEqual(h_gz.returncode, 0, h_gz.stderr)
            self.assertEqual(h_bz2.returncode, 0, h_bz2.stderr)
            digest = h_gz.stdout.strip()
            self.assertRegex(digest, r"^[a-f0-9]{64}$")
            self.assertEqual(digest, h_bz2.stdout.strip())
            self.assertEqual(run_verifier(str(bz2), digest).returncode, 0)

            # Tampered content, exec bit, or symlink target must mismatch.
            tampered_bytes = tmp / "tampered_bytes.tar.gz"
            make_archive(tampered_bytes, "w:gz", [
                ("virglrenderer-1.3.0/", "d", b"", 0o755),
                ("virglrenderer-1.3.0/src/", "d", b"", 0o755),
                ("virglrenderer-1.3.0/src/a.c", "f", b"int main(void) { return 1; }\n", 0o644),
                ("virglrenderer-1.3.0/run.sh", "f", b"#!/bin/sh\n", 0o755),
                ("virglrenderer-1.3.0/src/link.c", "l", "a.c", 0o777),
            ])
            self.assertNotEqual(run_verifier(str(tampered_bytes), digest).returncode, 0)

            tampered_mode = tmp / "tampered_mode.tar.gz"
            make_archive(tampered_mode, "w:gz", [
                ("virglrenderer-1.3.0/", "d", b"", 0o755),
                ("virglrenderer-1.3.0/src/", "d", b"", 0o755),
                ("virglrenderer-1.3.0/src/a.c", "f", b"int main(void) { return 0; }\n", 0o644),
                ("virglrenderer-1.3.0/run.sh", "f", b"#!/bin/sh\n", 0o644),
                ("virglrenderer-1.3.0/src/link.c", "l", "a.c", 0o777),
            ])
            self.assertNotEqual(run_verifier(str(tampered_mode), digest).returncode, 0)

            tampered_link = tmp / "tampered_link.tar.gz"
            make_archive(tampered_link, "w:gz", [
                ("virglrenderer-1.3.0/", "d", b"", 0o755),
                ("virglrenderer-1.3.0/src/", "d", b"", 0o755),
                ("virglrenderer-1.3.0/src/a.c", "f", b"int main(void) { return 0; }\n", 0o644),
                ("virglrenderer-1.3.0/run.sh", "f", b"#!/bin/sh\n", 0o755),
                ("virglrenderer-1.3.0/src/link.c", "l", "../run.sh", 0o777),
            ])
            self.assertNotEqual(run_verifier(str(tampered_link), digest).returncode, 0)

    def test_rejects_unsafe_archives(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            tmp = Path(directory)
            cases = [
                ("traversal", [("root/", "d", b"", 0o755), ("root/../evil", "f", b"x", 0o644)]),
                ("absolute", [("/etc/passwd", "f", b"x", 0o644)]),
                ("multi_root", [("a/", "d", b"", 0o755), ("a/f", "f", b"1", 0o644),
                                ("b/", "d", b"", 0o755), ("b/f", "f", b"2", 0o644)]),
                ("escaping_symlink", [("root/", "d", b"", 0o755), ("root/s", "l", "../../etc/passwd", 0o777)]),
                ("hardlink", [("root/", "d", b"", 0o755), ("root/a", "f", b"x", 0o644),
                              ("root/b", "h", "root/a", 0o644)]),
                ("duplicate", [("root/", "d", b"", 0o755), ("root/a", "f", b"1", 0o644),
                               ("root/a", "f", b"2", 0o644)]),
            ]
            for label, entries in cases:
                arc = tmp / f"{label}.tar.gz"
                make_archive(arc, "w:gz", entries)
                res = run_verifier(str(arc))
                self.assertNotEqual(res.returncode, 0, f"{label} should have been rejected")


if __name__ == "__main__":
    unittest.main()
