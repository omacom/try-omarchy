#!/usr/bin/env python3
"""Pins, cross-layer contracts, and untrusted-guest guards for Venus + KosmicKrisp."""

from __future__ import annotations

import hashlib
from pathlib import Path
import re
import unittest


ROOT = Path(__file__).resolve().parents[2]
PATCHES = ROOT / "macos/patches"
BUILDER = ROOT / "macos/build-qemu-gpu-runtime.sh"
PREPARER = ROOT / "macos/prepare-qemu-gpu-runtime.sh"
BOTTLES = ROOT / "macos/pinned-runtime-bottles.sh"
COMPAT = ROOT / "macos/verify-macos-compatibility.sh"
MANIFEST = ROOT / "macos/runtime-files.txt"
REGRESSIONS = ROOT / "macos/Tests/virgl/run-regressions.py"

QEMU_VENUS_PATCHES = (
    ("hvf_blob_subregion_patch", "qemu-hvf-virgl-blob-subregion.patch"),
    ("virtio_gpu_blob_alignment_patch", "qemu-virtio-gpu-blob-alignment.patch"),
    ("virtio_gpu_mapping_entries_patch", "qemu-virtio-gpu-mapping-entries.patch"),
    ("virt_small_high_window_patch", "qemu-virt-small-high-window.patch"),
)

VIRGL_VENUS_PATCHES = (
    ("virgl_venus_in_process_patch", "virgl-darwin-venus-in-process.patch"),
    ("virgl_stream_sockets_patch", "virgl-darwin-stream-sockets.patch"),
    ("virgl_thread_sync_patch", "virgl-darwin-thread-sync.patch"),
    ("virgl_venus_metal_patch", "virgl-darwin-venus-metal.patch"),
    ("virgl_vulkan_beside_patch", "virgl-darwin-vulkan-beside.patch"),
    ("virgl_lost_context_fences_patch", "virgl-venus-lost-context-fences.patch"),
    ("virgl_set_type_without_egl_patch", "virgl-set-type-without-egl.patch"),
    ("virgl_venus_guest_safety_patch", "virgl-venus-guest-safety.patch"),
)

MESA_PATCHES = (
    ("mesa_kosmickrisp_align_patch", "mesa-kosmickrisp-shared-align.patch"),
)


class VirGLVenusContractTests(unittest.TestCase):
    def test_builder_pins_and_applies_all_venus_and_kosmickrisp_patches(self) -> None:
        builder = BUILDER.read_text(encoding="utf-8")

        for variable, name in QEMU_VENUS_PATCHES + VIRGL_VENUS_PATCHES + MESA_PATCHES:
            patch_file = PATCHES / name
            self.assertTrue(patch_file.is_file(), name)
            self.assertIn(f'{variable}="$native_dir/patches/{name}"', builder)
            pinned = re.search(rf"^{variable}_sha256=([a-f0-9]{{64}})$", builder, re.M)
            self.assertIsNotNone(pinned, variable)
            self.assertEqual(
                hashlib.sha256(patch_file.read_bytes()).hexdigest(),
                pinned.group(1),
                name,
            )
            self.assertIn(f'"${variable}" "${variable}_sha256"', builder)

        for variable, _ in QEMU_VENUS_PATCHES:
            self.assertIn(f'patch -d "$source_dir" -p1 -f -i "${variable}"', builder)
        for variable, _ in VIRGL_VENUS_PATCHES:
            self.assertIn(f'patch -d "$virgl_source" -p1 -f -i "${variable}"', builder)
        for variable, _ in MESA_PATCHES:
            self.assertIn(f'patch -d "$mesa_source" -p1 -f -i "${variable}"', builder)

        self.assertIn("-Dvenus=true", builder)
        self.assertIn("-Drender-server-worker=thread", builder)
        self.assertIn("-Dvulkan-drivers=kosmickrisp", builder)
        self.assertIn("-Dplatforms=macos", builder)
        self.assertIn("-Dzstd=disabled", builder)
        self.assertIn("kosmickrisp_deployment_target=26.0", builder)
        self.assertIn("mesa_version=26.3.2", builder)

    def test_virgl_regressions_runner_executes_venus_tests(self) -> None:
        regressions = REGRESSIONS.read_text(encoding="utf-8")
        for test, source in (
            ("test-venus-darwin.m", "vrend_metal.m"),
            ("test-venus-sockets.c", "render_socket.c"),
        ):
            self.assertTrue(REGRESSIONS.with_name(test).is_file())
            self.assertIn(f'run_test("{Path(test).stem}", "{source}")', regressions)

    def test_bottles_and_runtime_manifest_pin_vulkan_loader_and_build_tools(self) -> None:
        manifest = MANIFEST.read_text(encoding="ascii").splitlines()
        self.assertIn("lib/libvulkan.1.dylib", manifest)
        self.assertNotIn("lib/libvulkan_kosmickrisp.dylib", manifest)

        bottles = BOTTLES.read_text(encoding="utf-8")
        self.assertRegex(
            bottles,
            re.compile(
                r"^vulkan-loader\t1\.4\.370\.0\t\$PINNED_VULKAN_LOADER_ARCHIVE\t\$PINNED_VULKAN_LOADER_ROOT\t[a-f0-9]{64}$",
                re.M,
            ),
        )
        for formula in ("llvm", "spirv-llvm-translator", "spirv-tools", "bison", "z3", "zstd"):
            self.assertRegex(
                bottles,
                re.compile(
                    rf"^{re.escape(formula)}\t[^\t]+\t\$PINNED_KK_[A-Z0-9_]+_ARCHIVE\t\$PINNED_KK_[A-Z0-9_]+_ROOT\t[a-f0-9]{{64}}$",
                    re.M,
                ),
                formula,
            )

    def test_compatibility_gate_allows_only_kosmickrisp_above_macos_15(self) -> None:
        compat = COMPAT.read_text(encoding="utf-8")
        self.assertIn("minimum_macos_version=15.0", compat)
        self.assertIn("libvulkan_kosmickrisp.dylib) printf '%s\\n' 26.0 ;;", compat)

    def test_untrusted_guest_safety_guards_present_in_venus_patches(self) -> None:
        blob_align = (PATCHES / "qemu-virtio-gpu-blob-alignment.patch").read_text(encoding="utf-8")
        self.assertIn("is not whole host pages", blob_align)
        self.assertIn("VIRTIO_GPU_F_BLOB_ALIGNMENT", blob_align)

        guest_safety = (PATCHES / "virgl-venus-guest-safety.patch").read_text(encoding="utf-8")
        self.assertIn("object_array_ids_unique", guest_safety)
        self.assertIn("vkr_context_set_fatal(ctx);", guest_safety)

        set_type = (PATCHES / "virgl-set-type-without-egl.patch").read_text(encoding="utf-8")
        self.assertIn("VIRGL_METAL_HEAP_READER_MAX_STAGING_BYTES", set_type)
        self.assertIn("staging buffer exceeds safety limit", set_type)

        metal = (PATCHES / "virgl-darwin-venus-metal.patch").read_text(encoding="utf-8")
        self.assertIn("VKR_GUEST_MAP_ALIGNMENT 4096", metal)
        self.assertIn("vkr_physical_device_linear_input_ok", metal)
        self.assertIn("GetMemoryMetalHandleEXT", metal)

        beside = (PATCHES / "virgl-darwin-vulkan-beside.patch").read_text(encoding="utf-8")
        self.assertIn("kosmickrisp_mesa_icd.json", beside)
        self.assertIn("if (major < 26)", beside)

        preparer = PREPARER.read_text(encoding="utf-8")
        self.assertIn("kosmickrisp_mesa_icd.json", preparer)
        self.assertIn("is not whole host pages", preparer)
        self.assertIn("highmem-mmio-size cannot be smaller than 1 GiB", preparer)


if __name__ == "__main__":
    unittest.main()
