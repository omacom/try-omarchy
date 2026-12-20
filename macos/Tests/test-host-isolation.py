#!/usr/bin/env python3
"""Build patched libslirp and run the host-isolation packet tests."""
import hashlib
import os
from pathlib import Path
import re
import shutil
import subprocess
import tarfile
import tempfile
import unittest
import urllib.request

NATIVE = Path(__file__).resolve().parents[1]
ROOT = NATIVE.parent
PATCH = NATIVE / "patches/libslirp-host-isolation.patch"
DOWNLOADS = ROOT / ".build/downloads"
SLIRP_COMMIT = "ce12dcddf710a71dc0de6450ec95edbadf8e9f66"
SLIRP_ARCHIVE = f"libslirp-{SLIRP_COMMIT}.tar.gz"
SLIRP_URL = (
    "https://gitlab.com/qemu-project/libslirp/-/archive/"
    f"{SLIRP_COMMIT}/{SLIRP_ARCHIVE}"
)
SLIRP_SHA256 = "8980b037e16d9964b87945298568d4266bf6b8b7ea5a6eb28ce1b09112a38056"
SLIRP_PATCHES = (
    "libslirp-darwin-icmp-matching.patch",
    "libslirp-ipv4-udp-translation.patch",
    "libslirp-darwin-async-close.patch",
    "libslirp-host-isolation.patch",
)


def sha256(path):
    return hashlib.sha256(Path(path).read_bytes()).hexdigest()


def added_file(name):
    lines = PATCH.read_text().splitlines(keepends=True)
    start = next(
        i for i, line in enumerate(lines) if line.startswith(f"+++ b/{name}")
    ) + 1
    result = []
    for line in lines[start:]:
        if line.startswith("--- ") or line.startswith("diff "):
            break
        if line.startswith("@@"):
            continue
        if not line.startswith("+"):
            raise AssertionError(f"expected wholly added file {name}: {line!r}")
        result.append(line[1:])
    return "".join(result)


def obtain_slirp_archive(directory):
    cached = DOWNLOADS / SLIRP_ARCHIVE
    target = Path(directory) / SLIRP_ARCHIVE
    if cached.is_file() and sha256(cached) == SLIRP_SHA256:
        shutil.copy2(cached, target)
        return target
    urllib.request.urlretrieve(SLIRP_URL, target)
    if sha256(target) != SLIRP_SHA256:
        raise AssertionError("libslirp source checksum mismatch")
    return target


def glib_flags():
    pkg = subprocess.run(
        ["pkg-config", "--cflags", "--libs", "glib-2.0"],
        check=False, capture_output=True, text=True,
    )
    if pkg.returncode == 0 and pkg.stdout.strip():
        libdir = subprocess.run(
            ["pkg-config", "--variable=libdir", "glib-2.0"],
            check=True, capture_output=True, text=True,
        ).stdout.strip()
        return pkg.stdout.split(), libdir
    raise AssertionError("glib-2.0 is required to run the host-isolation packet tests")


class HostIsolationPatchTests(unittest.TestCase):
    def test_patch_checksum_pins(self):
        script = (NATIVE / "build-qemu-gpu-runtime.sh").read_text()
        for variable, filename in (
            ("host_isolation_patch_sha256", "libslirp-host-isolation.patch"),
            ("qemu_host_isolation_patch_sha256", "qemu-slirp-host-isolation.patch"),
        ):
            with self.subTest(patch=filename):
                patch = NATIVE / "patches" / filename
                pin = re.search(rf"^{variable}=([0-9a-f]{{64}})$", script, re.M)
                self.assertIsNotNone(pin)
                self.assertEqual(pin.group(1), sha256(patch))

    def test_qemu_patch_exposes_netdev_options(self):
        patch = (NATIVE / "patches/qemu-slirp-host-isolation.patch").read_text()
        self.assertIn("host-isolation", patch)
        self.assertIn("hostallow", patch)

    def test_packet_paths_block_and_allow_host_traffic(self):
        source = added_file("test/host-isolation-test.c")
        self.assertIn("slirp_input", source)
        self.assertIn("blocked UDP reached the host", source)
        self.assertIn("allowed TCP did not reach the host", source)
        self.assertIn("virtual nameserver DNS was blocked", source)
        self.assertIn("host forward did not reach the guest", source)

        glib_cflags, glib_libdir = glib_flags()
        with tempfile.TemporaryDirectory(prefix="omarchy-host-isolation-") as temporary:
            root = Path(temporary)
            archive = obtain_slirp_archive(root)
            with tarfile.open(archive) as tar:
                tar.extractall(root)
            src = root / f"libslirp-{SLIRP_COMMIT}"
            for name in SLIRP_PATCHES:
                subprocess.run(
                    ["patch", "-d", str(src), "-p1", "-f", "-i",
                     str(NATIVE / "patches" / name)],
                    check=True, stdout=subprocess.DEVNULL,
                )
            build = src / "build"
            build.mkdir()
            (build / "libslirp-version.h").write_text(
                "#ifndef LIBSLIRP_VERSION_H_\n"
                "#define LIBSLIRP_VERSION_H_\n"
                "#define SLIRP_MAJOR_VERSION 4\n"
                "#define SLIRP_MINOR_VERSION 9\n"
                "#define SLIRP_MICRO_VERSION 7\n"
                '#define SLIRP_VERSION_STRING "4.9.7"\n'
                "#define SLIRP_CHECK_VERSION(major,minor,micro) 1\n"
                "#endif\n"
            )
            dylib = root / "libslirp.0.dylib"
            sources = sorted(str(path) for path in (src / "src").glob("*.c"))
            subprocess.run(
                ["cc", "-std=gnu99", "-fPIC", "-dynamiclib",
                 f"-I{src / 'src'}", f"-I{build}", *glib_cflags, "-lresolv",
                 *sources, "-o", str(dylib)],
                check=True,
            )
            binary = root / "host-isolation-test"
            test_c = root / "host-isolation-test.c"
            test_c.write_text(source)
            subprocess.run(
                ["cc", "-std=gnu99", "-Wall", "-Wextra", "-Werror",
                 f"-I{src / 'src'}", f"-I{build}", str(test_c), str(dylib),
                 "-o", str(binary)],
                check=True,
            )
            env = os.environ.copy()
            env["DYLD_LIBRARY_PATH"] = f"{root}:{glib_libdir}"
            subprocess.run([str(binary)], check=True, env=env)


if __name__ == "__main__":
    unittest.main()
