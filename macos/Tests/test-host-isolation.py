#!/usr/bin/env python3
"""Build patched libslirp and run the host-isolation packet tests."""
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import tarfile
import tempfile
import unittest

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
BOTTLES = (
    ("glib", "glib--2.88.3.arm64_sequoia.bottle.1.tar.gz",
     "ca168ac34920f6ee13187d8e88af7d55c50b582fa78a5511e15fe9dd875e8b40",
     "glib/2.88.3"),
    ("gettext", "gettext--1.0.arm64_sequoia.bottle.1.tar.gz",
     "dde3cd0db0d7549fadf762b901f8c548dae99e3c592a6e6d41f60e1436253e5e",
     "gettext/1.0"),
    ("pcre2", "pcre2--10.47_1.arm64_sequoia.bottle.tar.gz",
     "bef2e718b92e5e819a51723157e60eceb76acc4efb0894a10c315cd36abca13c",
     "pcre2/10.47_1"),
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


def obtain_cached(name, expected, directory, fetch):
    cached = DOWNLOADS / name
    target = Path(directory) / name
    if cached.is_file() and sha256(cached) == expected:
        shutil.copy2(cached, target)
        return target
    fetch(target)
    if sha256(target) != expected:
        raise AssertionError(f"{name} checksum mismatch")
    return target


def curl(url, output=None, headers=()):
    command = [
        "curl", "--fail", "--location", "--silent", "--show-error",
        "--proto", "=https", "--proto-redir", "=https", "--tlsv1.2",
        "--retry", "3", "--connect-timeout", "20", "--max-time", "120",
    ]
    for header in headers:
        command.extend(["--header", header])
    if output is None:
        command.append(url)
        return subprocess.run(command, check=True, stdout=subprocess.PIPE).stdout
    command.extend(["--output", str(output), url])
    subprocess.run(command, check=True)


def obtain_slirp_archive(directory):
    def fetch(target):
        curl(SLIRP_URL, target)

    return obtain_cached(SLIRP_ARCHIVE, SLIRP_SHA256, directory, fetch)


def obtain_bottle(formula, name, expected, directory):
    def fetch(target):
        token = json.loads(curl(
            "https://ghcr.io/token?service=ghcr.io"
            f"&scope=repository:homebrew/core/{formula}:pull"
        ))["token"]
        curl(
            f"https://ghcr.io/v2/homebrew/core/{formula}/blobs/sha256:{expected}",
            target,
            headers=(f"Authorization: Bearer {token}",),
        )

    return obtain_cached(name, expected, directory, fetch)


def relocate(dylib, replacements):
    subprocess.run(["install_name_tool", "-id", str(dylib), str(dylib)],
                   check=True, timeout=30, stderr=subprocess.DEVNULL)
    for old, new in replacements:
        subprocess.run(["install_name_tool", "-change", old, str(new), str(dylib)],
                       check=True, timeout=30, stderr=subprocess.DEVNULL)
    subprocess.run(["codesign", "--force", "--sign", "-", str(dylib)],
                   check=True, timeout=30, stderr=subprocess.DEVNULL)


def supply_glib(directory):
    root = Path(directory)
    root.mkdir()
    paths = {}
    for formula, name, expected, prefix in BOTTLES:
        archive = obtain_bottle(formula, name, expected, root)
        with tarfile.open(archive) as tar:
            tar.extractall(root)
        paths[formula] = root / prefix
    glib = paths["glib"]
    gettext = paths["gettext"]
    pcre2 = paths["pcre2"]
    relocate(gettext / "lib/libintl.8.dylib", ())
    relocate(pcre2 / "lib/libpcre2-8.0.dylib", ())
    relocate(glib / "lib/libglib-2.0.0.dylib", (
        ("@@HOMEBREW_PREFIX@@/opt/gettext/lib/libintl.8.dylib",
         gettext / "lib/libintl.8.dylib"),
        ("@@HOMEBREW_PREFIX@@/opt/pcre2/lib/libpcre2-8.0.dylib",
         pcre2 / "lib/libpcre2-8.0.dylib"),
    ))
    cflags = [
        f"-I{glib / 'include/glib-2.0'}",
        f"-I{glib / 'lib/glib-2.0/include'}",
        f"-I{pcre2 / 'include'}",
        f"-I{gettext / 'include'}",
        f"-L{glib / 'lib'}", "-lglib-2.0",
        f"-L{gettext / 'lib'}", "-lintl",
        f"-L{pcre2 / 'lib'}", "-lpcre2-8",
    ]
    libdirs = [glib / "lib", gettext / "lib", pcre2 / "lib"]
    return cflags, libdirs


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

        with tempfile.TemporaryDirectory(prefix="omarchy-host-isolation-") as temporary:
            root = Path(temporary)
            glib_cflags, glib_libdirs = supply_glib(root / "bottles")
            archive = obtain_slirp_archive(root)
            with tarfile.open(archive) as tar:
                tar.extractall(root)
            src = root / f"libslirp-{SLIRP_COMMIT}"
            for name in SLIRP_PATCHES:
                subprocess.run(
                    ["patch", "-d", str(src), "-p1", "-f", "-i",
                     str(NATIVE / "patches" / name)],
                    check=True, timeout=30, stdout=subprocess.DEVNULL,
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
                check=True, timeout=60,
            )
            binary = root / "host-isolation-test"
            test_c = root / "host-isolation-test.c"
            test_c.write_text(source)
            subprocess.run(
                ["cc", "-std=gnu99", "-Wall", "-Wextra", "-Werror",
                 f"-I{src / 'src'}", f"-I{build}", str(test_c), str(dylib),
                 "-o", str(binary)],
                check=True, timeout=30,
            )
            env = os.environ.copy()
            env["DYLD_LIBRARY_PATH"] = ":".join(
                [str(root), *(str(path) for path in glib_libdirs)]
            )
            subprocess.run([str(binary)], check=True, timeout=30, env=env)


if __name__ == "__main__":
    unittest.main()
