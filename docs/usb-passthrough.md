# USB device passthrough

Try Omarchy shares one explicitly selected Mac USB device with Omarchy over QEMU's `usb-redir` channel, running the USB device handler outside QEMU so devices attach and detach live without restarting or stalling the VM.

## Architecture

QEMU creates one `usb-redir` device attached to its xHCI controller (`omarchy-usb.0`), backed by a private Unix socket (`usb-redir.sock`) in the launch run directory. The guest sees a standard USB device with no custom Linux drivers or guest package changes.

A dedicated host bridge (`omarchy-vm-helper --bridge-native-usb`) watches three inputs:

- the live control file (`usb-control.json`) written by the launcher and running settings window;
- IOKit `IOUSBHostDevice` arrival and removal notifications;
- macOS system sleep and wake notifications (`IORegisterForSystemPower`).

When a chosen device is present and safe, the bridge spawns `omarchy-usb-server` (built against `usbredir 0.15.0` and `libusb 1.0.30`) against the pre-connected QEMU socket:

1. **Driverless devices** (debug probes, SDRs, custom boards, microcontrollers) attach immediately through the unprivileged `omarchy-usb-server` fast path, with no system approval required.
2. **macOS-managed devices** (USB flash drives, external SSDs, serial adapters, audio interfaces, webcams, phones) return `STATUS:NEEDS_HELPER` on the unprivileged path and route through the optional `SMAppService` USB helper daemon (`dev.tryomarchy.usb`, or `dev.tryomarchy.kit.usb` in the kit).

## Privileged USB helper

The USB helper follows the same trust model as the bridged networking daemon:

- `omarchy-usb-daemon` is compiled after signing `omarchy-usb-client` and `omarchy-usb-server` and pins the client's code-signing `CDHash` and the server's SHA-256 digest.
- `omarchy-usb-server` links `libusb-1.0.a`, `libusbredirhost.a`, and `libusbredirparser.a` statically so root execution loads no runtime library paths from the bundle.
- `omarchy-usb-client` connects to QEMU's `usb-redir.sock` unprivileged, verifies `LOCAL_PEERPID` matches the VM's QEMU process, and passes the connected descriptor over XPC. The root daemon verifies the active console user, the app and bridge process chain, the QEMU executable path, and `LOCAL_PEERPID` on the received socket before staging a SHA-256-verified copy of `omarchy-usb-server`.
- Before seizing a mass-storage device, `omarchy-usb-server` cleanly unmounts its macOS volumes through DiskArbitration (`kDADiskUnmountOptionWhole`, never Eject so macOS does not power the drive down). If a volume is busy on macOS, attach stops and reports the volume name instead of force-unmounting. On detach or failed attach, DiskArbitration and kernel driver reattachment return the volumes to macOS.

## Safety and identity

- **Blocklist:** USB hubs, built-in Mac devices, non-removable devices, the disk holding macOS (`/`), and the disk holding the active Omarchy VM workspace are blocked in both the Swift picker/bridge and the C server/daemon.
- **Identity:** A device with a unique valid serial number is saved by vendor ID, product ID, and serial number so it follows across USB ports. Devices without a valid serial (or with duplicate connected serials) are pinned to their exact IOKit `locationID` (controller bus and contiguous port chain). If two connected devices ever share a saved serial number, forwarding locks out until the user explicitly chooses a device again.
- **Disposable VMs:** Ephemeral launches keep their USB selection in memory for that session and never modify the persistent workspace's saved device.
- **Sleep and wake:** Before macOS sleeps, the bridge synchronously terminates and reaps the active USB server (allowing up to 16 seconds, covering libusb Darwin's 10-second re-enumeration window) so the device is cleanly released back to macOS before `IOAllowPowerChange`. Eject or unmount drives inside Omarchy before detaching or sleeping so Linux flushes pending writes before macOS remounts them. After wake, the bridge waits 1.5 seconds for USB re-enumeration before reattaching.

## Legacy developer override

Setting `OMARCHY_QEMU_GPU_USB_HOST` bypasses the `usb-redir` channel and passes the validated filter directly to QEMU's `usb-host` device for low-level debugging. `OMARCHY_QEMU_GPU_USB_DEVICE` and `OMARCHY_QEMU_GPU_USB_HOST` are mutually exclusive.
