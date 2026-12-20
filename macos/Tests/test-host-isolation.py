#!/usr/bin/env python3
"""Pin the host-isolation runtime patches."""
import hashlib
from pathlib import Path
import re
import unittest

NATIVE = Path(__file__).resolve().parents[1]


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
                self.assertEqual(pin.group(1), hashlib.sha256(patch.read_bytes()).hexdigest())

    def test_libslirp_patch_blocks_host_sockets(self):
        patch = (NATIVE / "patches/libslirp-host-isolation.patch").read_text()
        self.assertIn("host_isolation_blocks", patch)
        self.assertIn("slirp_set_host_isolation", patch)
        self.assertIn("slirp_add_host_allow", patch)
        self.assertIn("src/ip_icmp.c", patch)
        self.assertIn("src/ip6_icmp.c", patch)
        self.assertIn("vnameserver_addr", patch)
        self.assertNotIn("vhost_addr.s_addr)) {\n+            return false;", patch)
        self.assertIn("slirp_input", patch)
        self.assertIn("blocked UDP reached the host", patch)

    def test_qemu_patch_exposes_netdev_options(self):
        patch = (NATIVE / "patches/qemu-slirp-host-isolation.patch").read_text()
        self.assertIn("host-isolation", patch)
        self.assertIn("hostallow", patch)


if __name__ == "__main__":
    unittest.main()
