# USB redirection runtime

Try Omarchy forwards arbitrary host USB devices out of process using QEMU's `usb-redir` device and `usbredir` 0.15.0 (`libusbredirparser` and `libusbredirhost`, LGPL-2.1-or-later). Running USB capture outside QEMU keeps libusb re-enumeration off QEMU's main thread and lets Omarchy attach, detach, and switch USB devices while the VM runs.

## Two execution paths

- **Driverless devices (unprivileged):** Devices with no bound macOS kernel driver run `omarchy-usb-server` directly as the current Mac user without requiring daemon approval.
- **macOS-driven devices (privileged helper):** Devices claimed by macOS drivers (external storage, serial adapters, webcams, audio interfaces, phones) run `omarchy-usb-server` through `omarchy-usb-daemon`, registered once via `SMAppService` under `dev.tryomarchy.usb` (or `dev.tryomarchy.kit.usb` in `TryOmarchyKit`).

## Security and safety boundaries

- `omarchy-usb-daemon` accepts only the bundled `omarchy-usb-client` with the exact build-time `CDHash`, from the active console user, launched from the `omarchy-vm-helper` beside the daemon.
- The server holds a system-wide session lock for its lifetime. The app must acquire the same lock to unregister an enabled helper, so repair works across client signature changes without interrupting an active session.
- The unprivileged client opens QEMU's private `usb-redir.sock`, verifies `LOCAL_PEERPID` matches the bundled QEMU process, and transfers the connected socket descriptor over XPC; the daemon never opens caller-supplied paths in `/tmp`.
- Both the daemon and `omarchy-usb-server` independently verify the target device in IOKit and refuse USB hubs, built-in and non-removable Mac devices, the disk backing macOS (`/`), and any USB disk backing the VM workspace.
- Before capturing storage devices, `omarchy-usb-server` unmounts mounted volumes cleanly via `DiskArbitration` (`DADiskUnmount` with `kDADiskUnmountOptionWhole`, never `DADiskEject` and never force-unmount). If files are open, capture stops cleanly and asks the user to close them.
- On disconnect, device switch, Mac sleep, or app/QEMU exit, `omarchy-usb-server` closes `usbredirhost`, reattaching macOS kernel drivers so Finder automatically remounts storage volumes.
