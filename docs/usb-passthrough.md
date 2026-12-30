# USB device passthrough

Try Omarchy shares one explicitly selected Mac USB device with Omarchy over QEMU's `usb-redir` channel, running the USB device handler outside QEMU so devices attach and detach live without restarting or stalling the VM.

## Architecture

QEMU creates one `usb-redir` device attached to its xHCI controller (`omarchy-usb.0`), backed by a private Unix socket (`usb-redir.sock`) in the launch run directory, plus a root-only virtio-serial port (`dev.tryomarchy.usb`, backed by `usb-eject.sock`) for cleanly flushing and unmounting USB storage in Omarchy before host detach. Non-storage devices need no guest agent; USB mass-storage devices require `try-omarchy-usb-eject.service` to confirm a clean unmount before detaching.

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
- Before seizing a mass-storage device, `omarchy-usb-server` snapshots only the volumes currently mounted on macOS (`kDADiskDescriptionVolumePathKey`), unmounts each individually deepest-first without Eject (so macOS does not power the drive down), and emits `STATUS:UNMOUNTING` progress heartbeats so multi-volume unmounts do not trip startup timeouts. If a volume is busy on macOS, attach stops and reports the volume name instead of force-unmounting. On failed attach, rollback remounts only the volumes that were previously mounted and reports any remount refusal or timeout.

The privileged USB server and the app use the same root-owned session lock across app versions and Mac logins. The daemon takes the lock before starting a server, and the server keeps it until exit. Removal and repair hold it through unregister, even when the previous daemon rejects the updated client’s signature. An enabled helper must establish the lock before removal. A registration still awaiting approval can be removed without starting the daemon if the lock file does not exist.

## Safety and identity

- **Blocklist:** USB hubs, built-in Mac devices, non-removable devices, the disk holding macOS (`/`), and the disk holding the active Omarchy VM workspace are blocked in both the Swift picker/bridge and the C server/daemon. Both layers fail closed and block sharing if protected disk lookup fails.
- **Identity:** A device with a unique valid serial number is saved by vendor ID, product ID, and serial number so it follows across USB ports. Devices without a valid serial (or with duplicate connected serials) are pinned to their exact IOKit `locationID` (controller bus and contiguous port chain). If two connected devices ever share a saved serial number, forwarding locks out until the user explicitly chooses a device again.
- **Safe guest storage eject:** Before attaching a USB mass-storage device, the bridge checks that `try-omarchy-usb-eject.service` responds on `dev.tryomarchy.usb`. Before detaching storage on turn-off, device switching, or Mac sleep, the bridge asks the guest agent to disable swap on the drive, cleanly `umount` every partition (never `-f`/`-l`), confirm no active holders or raw block writers remain, flush block buffers (`blockdev --flushbufs` and `sync`), and remove the SCSI disk cleanly so `udisksd` cannot remount it before teardown. If files are open in Omarchy, the agent reports the busy mount path and the bridge keeps the drive attached instead of handing a dirty filesystem to macOS, retrying automatically until the files are closed or the drive is ejected in Omarchy.
- **Incomplete eject:** A guest error can mean that a disk is still read-only or that only some disks were removed. The bridge keeps the warning across busy retries until the guest confirms a clean eject or the session ends.
- **Disposable VMs:** Ephemeral launches keep their USB selection in memory for that session and never modify the persistent workspace's saved device.
- **Sleep and wake:** Before macOS sleeps, the bridge asks the guest to cleanly eject attached storage (if any) and then synchronously terminates and reaps the active USB server (within a 22-second sleep budget covering guest eject plus libusb Darwin's 10-second re-enumeration window) before `IOAllowPowerChange`. If files remain open on a USB drive inside Omarchy, the bridge leaves the drive claimed across sleep rather than returning a dirty filesystem to macOS. After wake, the bridge waits 1.5 seconds for USB re-enumeration before reattaching.

## Legacy developer override

Setting `OMARCHY_QEMU_GPU_USB_HOST` bypasses the `usb-redir` channel and passes the validated filter directly to QEMU's `usb-host` device for low-level debugging. `OMARCHY_QEMU_GPU_USB_DEVICE` and `OMARCHY_QEMU_GPU_USB_HOST` are mutually exclusive.
