# USB security keys

Try Omarchy can share a Mac-connected USB FIDO security key with Omarchy on demand. Only the key's FIDO interface is forwarded, and Omarchy acquires it only while a Linux app is actively using it. While Omarchy is idle, your Mac can still use the same key for SSH, passkeys and browsers.

Use a guest you trust with the key's FIDO interface. The bridge forwards HID reports without logging them and does not restrict the guest to browser authentication.

## Enable in the launcher

1. Open Try Omarchy and go to **Sharing**.
2. Next to **Security Key**, click **Choose…**.
3. Plug in your USB security key (the list updates automatically), select it, and click **Save**.
4. Start Omarchy (or restart it if it is already running).

Once enabled, the selection is saved for that VM:

- **Keys with a serial number** work on any USB port and reconnect automatically when unplugged and plugged back in. USB serial numbers are device-reported identifiers rather than cryptographic identities; if two attached keys ever report the same serial number, automatic forwarding pauses until you reselect explicitly.
- **Keys without a serial number** authorize that specific physical USB port (matching only a serial-less key of the same model at that port) so an identical twin on another port or a serial-bearing key is never substituted.
- Disposable (`--ephemeral`) VMs do not inherit the persistent VM's saved security key.
- You can launch Omarchy without the key plugged in and plug it in later; the virtual key appears in Omarchy within a couple of seconds and disappears as soon as you unplug it.
- Other interfaces on a composite key (such as OTP or smart-card CCID) stay on macOS and are not forwarded.
- You cannot select the exact same physical key for both **Security Key** and **USB Device** passthrough at the same time; unrelated USB devices can be used alongside a security key.

Only USB FIDO interfaces using unnumbered 64-byte reports are supported. Keys with another HID report layout are shown as unsupported in the picker and are never opened.

## Sharing between macOS and Omarchy

Omarchy acquires the physical FIDO interface when a Linux program writes a FIDO request (for example a browser passkey prompt, `ssh`, or `fido2-token`) and releases it as soon as that program closes the device or after 60 seconds of complete FIDO inactivity. If macOS is already using the key at the exact same moment, the guest request fails and forwarding resumes once macOS finishes.

When the Mac sleeps, the bridge attempts a bounded release of any active guest lease before sleep, pauses new acquisitions until wake, and resumes on demand after wake.

Note: On-demand sharing and fast hotplug require guest package `0.1.0-59` or newer; older protocol-2 guest packages (`0.1.0-51`–`0.1.0-58`) still work with this app, but hold the key for the whole session until released and may take up to 30 seconds to detect a newly plugged key.

## Command-line override

For scripted or development launches, list connected FIDO interfaces and pass either a stable `selector` or an exact one-session `id` in `OMARCHY_QEMU_GPU_FIDO_DEVICE`:

```sh
app="/Applications/Try Omarchy.app"
"$app/Contents/MacOS/omarchy-vm-helper" --list-fido-devices
open -n --env "OMARCHY_QEMU_GPU_FIDO_DEVICE=vid=1050,pid=0407,serial=..." "$app"
```

When `OMARCHY_QEMU_GPU_FIDO_DEVICE` is set in the environment, it overrides the launcher's saved key for that session. A raw `0x...` IORegistry ID applies only to that single attachment and will not reconnect after unplugging.

## Compatibility

Security key forwarding uses protocol 2 (`dev.tryomarchy.fido.v2`), introduced in guest package `0.1.0-51`, with on-demand leasing added in `0.1.0-59`. The app offers its bundled package at boot as usual, and newer and older versions of the app and package remain interoperable. See [FIDO bridge design](../docs/fido.md) for protocol details and hardware notes.
