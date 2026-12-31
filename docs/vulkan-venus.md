# Vulkan GPU acceleration (Venus and KosmicKrisp)

By default (`OMARCHY_QEMU_GPU_VULKAN=0`), the VM exposes VirGL OpenGL without Vulkan. Turning on **Virtual Machine → Vulkan GPU** (Beta) in the launcher sets `OMARCHY_QEMU_GPU_VULKAN=1` and forwards guest Vulkan graphics and GPU compute over virtio-gpu Venus to Apple Silicon through Mesa's KosmicKrisp Vulkan-on-Metal 4 driver.

## Requirements

- **macOS 26 or newer** on Apple Silicon. KosmicKrisp targets Metal 4 (`minos 26.0`) and is loaded on demand by the bundled Vulkan loader only when Vulkan GPU acceleration is enabled. All linked runtime binaries keep their macOS 15.0 deployment target so macOS 15 builds and VirGL OpenGL keep working unchanged.
- **Guest `vulkan-virtio` driver.** New factory images install `vulkan-virtio` from `try-omarchy`'s `optdepends`. Existing VMs created from earlier factories can install it with `sudo pacman -S vulkan-virtio`.

## How it works

1. The launcher verifies that the host is running macOS 26 or newer and that the app bundles `libvulkan.1.dylib`, `libvulkan_kosmickrisp.dylib`, and `share/vulkan/icd.d/kosmickrisp_mesa_icd.json`.
2. It queries Apple's Hypervisor Framework (`hv_vm_config_get_max_ipa_size`) for the chip's physical address width and sizes the `virtio-gpu-gl-pci` `hostmem` BAR accordingly (4–16 GiB on 40-bit IPA chips such as M3–M5; on 36-bit IPA chips such as M1/M2 it shrinks QEMU's highmem PCIe MMIO window via `highmem-mmio-size` so `hostmem` fits inside the 64 GiB address space).
3. It sets `VK_DRIVER_FILES` to the bundled KosmicKrisp ICD manifest, clears `VK_ICD_FILENAMES`, and starts `virtio-gpu-gl-pci` with `venus=true,blob=true,hostmem=<size>`.
4. Inside QEMU, `virglrenderer` runs the Venus render server in-process as a thread (`-Drender-server-worker=thread`) over framed Darwin `SOCK_STREAM` sockets and FIFO-backed `eventfd` signaling, because Metal heaps are process-local.
5. Guest Vulkan applications talk to Mesa's `vulkan-virtio` ICD, which serializes Vulkan commands over Venus to `libvulkan_kosmickrisp.dylib` on the Mac's GPU.
6. Hyprland, Quickshell, and Chromium stay on VirGL OpenGL. When a Vulkan Wayland client shares a surface with Hyprland, `virglrenderer` reads back the validated subrange of its placement Metal heap into the GL texture instead of failing `PIPE_RESOURCE_SET_TYPE`.

## Coexistence and isolation

- **VideoToolbox video acceleration:** `OMARCHY_QEMU_GPU_VIDEO=1` and `OMARCHY_QEMU_GPU_VULKAN=1` can be enabled together on `virtio-gpu-gl-pci`.
- **No host Vulkan leaks:** the runtime ships its own pinned `vulkan-loader` and source-built Mesa 26.3.2 KosmicKrisp with system-only dynamic dependencies and never searches `/opt/homebrew` or system ICD paths.
- **Untrusted guest checks:** QEMU advertises 16 KiB host-page blob alignment (`VIRTIO_GPU_F_BLOB_ALIGNMENT`) and refuses unaligned blob mappings; `virglrenderer` rejects duplicate Venus object IDs and unsupported semaphore resource IDs, caps private Metal heap readback staging buffers at 128 MiB, clamps `minMemoryMapAlignment` to 4096 bytes for 4 KiB Linux guests, and retires pending fences when a Venus context is lost.
