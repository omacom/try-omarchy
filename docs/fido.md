# USB FIDO keys

The FIDO bridge shares one explicitly selected USB FIDO interface with one Try Omarchy VM on demand. It is off unless a key is chosen in **Sharing → Security Key** (persisted in `settings.json`) or `OMARCHY_QEMU_GPU_FIDO_DEVICE` names a selector from `omarchy-vm-helper --list-fido-devices`. Discovery uses the USB transport, FIDO usage page `0xf1d0`, usage `1`, and a validated HID descriptor. The bridge supports unnumbered 64-byte input and output reports. Other layouts are listed as unsupported and are never opened.

Saved keys use a stable selector: `vid=<hex>,pid=<hex>,serial=<hex-utf8>` when the key exposes a unique non-placeholder USB serial number (surviving reboots, replugs, and moving USB ports), or `vid=<hex>,pid=<hex>,location=0x<hex>` (plus optional `,serial=<hex-utf8>` on duplicate-serial fallback) when pinned to a physical USB port. A port selector without a serial only matches devices that also lack a valid serial, and a serial selector pauses automatic forwarding for the remainder of the VM run if duplicate serials are ever observed. USB serial numbers are device-reported identifiers rather than cryptographic identities. Raw `0x<hex>` IORegistry entry IDs remain supported on the command line for one-session pinning; they never reconnect after replug. Disposable VMs never inherit the persistent VM's saved security-key authorization. Security key forwarding and whole-device USB passthrough may run together for unrelated devices, but never when both filters could match the same physical USB device.

Each saved serial selection has its own ID. If two keys match, the launcher and bridge block that selection until the user chooses a connected key again. A retry from an earlier run cannot lock a newer selection. If the VM folder cannot be written, the Mac remembers the blocked ID and retries the save when the folder is writable. Disposable sessions use the same ID across QEMU restarts and discard it when the session ends.

## Ownership and transport

The host bridge runs as the Mac user via `NativeFIDOSupervisor`. It watches IOKit (`IOHIDManager` on a dispatch queue) for the selected key's physical attachment. While the key is absent, the host bridge stays waiting without connecting to the guest virtio socket, so no virtual device exists in Omarchy and no bridge restarts are consumed. When the key is attached, the supervisor connects to QEMU's private Unix socket (`dev.tryomarchy.fido.v2`) without seizing the physical interface yet.

The guest helper opens the root-only virtio port and `/dev/uhid`, drops supplementary groups, GID and UID to `nobody` before reading the host stream, waits for the Mac side to connect (backing off to one check every two seconds), and creates one temporary UHID device (`Mac FIDO key`). systemd's FIDO udev rule recognises the virtual device by its descriptor and grants it to the active local session. Closing the retained UHID descriptor destroys the virtual device.

The guest helper acquires the physical FIDO interface **on demand**:

- Opening `/dev/hidraw*` without writing (such as udev probes or an idle browser) does not acquire the key, so macOS keeps using it.
- When a Linux application writes its first output report (`UHID_OUTPUT`), the guest buffers the report and sends `HELLO`. The host opens the physical interface with `IOHIDDeviceOpen(..., kIOHIDOptionsTypeSeizeDevice)` using an event-driven `IOHIDDeviceSetDispatchQueue` + wake-pipe loop (no polling delay), replies `READY`, and relays reports.
- When the last Linux application closes `/dev/hidraw*` (`UHID_CLOSE`), or after 60 seconds of complete FIDO inactivity (so an idle second reader or dropped kernel event cannot hold the key forever while still allowing PIN entry and touch keepalives), the guest discards unsent application reports, immediately sends `BYE`, and returns to idle. The host invalidates callbacks from the closed lease generation, unlocks tracked CTAPHID locks, attempts `CTAPHID_CANCEL` and `CTAPHID_INIT` channel resynchronization for any pending requests, and closes the physical interface so macOS can use the key right away.
- If the physical key is busy on macOS (`kIOReturnExclusiveAccess`) when the guest requests it, the host supervisor closes the socket without exiting and retries after a short backoff, so transient contention never consumes the launcher's five bridge restarts.
- If the physical key is unplugged while idle or active, the host releases any lease and closes the socket so the guest destroys the virtual device immediately, then waits for the key to be plugged back in.

The opted-in guest can send FIDO commands while it holds a lease; the bridge does not restrict access to a browser or interpret relying-party consent. It does not forward OTP, smart-card or other interfaces.

The launcher adds `dev.tryomarchy.fido.v2` only for an explicit selection and sets `tryomarchy.fido_fast_reacquire=1` in the `tryomarchy.host` SMBIOS credential. Its host endpoint is a private Unix socket in the existing owned per-run directory. The bridge uses the existing QEMU process identity and optional-bridge supervision. It creates no TCP listener or shared pairing secret.

Upgrades from before `0.1.0-51` reload the unit definition and replace an enabled helper with the installed version. The preset applies only when the unit was absent before the upgrade. Upgrades from `0.1.0-51` through `0.1.0-58` reload the unit and `try-restart` an enabled service so on-demand leasing activates cleanly without changing disabled or masked choices. The service skips startup when the app exposes no version-2 port.

## Protocol 2

Each record starts with `0x7e` and ends with `0x7f`. Inside a record, bytes `0x7d`, `0x7e` and `0x7f` are escaped as `0x7d` followed by the byte XOR `0x20`. A new start marker discards any unfinished record, including a pending escape. Bytes outside records are discarded while waiting for the next start marker; they do not renew a lease. A marker can never occur unescaped in report data.

The decoded frame has an eight-byte header: ASCII `TOFD`, version `2`, a one-byte kind, and a two-byte unsigned big-endian payload length. Report frames carry exactly 64 bytes. Hello and ready carry the same fresh 16-byte guest nonce; other kinds have an empty payload. Unknown versions, kinds, lengths and escapes end the session. Decoded storage is limited to one 72-byte frame, and transport reads to 4 KiB.

| Kind | Direction | Meaning |
| --- | --- | --- |
| 1 | Guest to host | Hello with a fresh nonce; the host may acquire the selected interface |
| 2 | Host to guest | Ready with the matching nonce; report forwarding may begin |
| 3 | Both | One unnumbered HID report |
| 4 | Guest to host | Lease heartbeat |
| 5 | Host to guest | Heartbeat reply |
| 6 | Both | Release the session |

The nonce identifies a handshake, not permission to use the key. Permission comes from the private endpoint and explicit device selection. While idle or awaiting ready, the guest ignores stale reports, lease replies, release messages and ready replies for another nonce. It neither injects them into UHID nor extends the handshake deadline. Wrong-direction messages still fail. A duplicate ready while active also fails.

The guest's handshake has a 30-second timeout. The host holds no key while idle and waits for a hello without a deadline. While active, the guest sends a heartbeat every two seconds and both sides require peer activity within ten seconds. Queues are limited to 16 KiB. A missing or incompatible guest never authorizes opening a physical key.

Temporary guest-port read and write errors retain the virtual device, partial frame and queued bytes for a later retry. Retries do not extend the handshake or lease deadline. A disconnected port, malformed frame, expired lease or full queue still ends the session.

Protocol 1 builds used a different port, `dev.tryomarchy.fido`. The version-2 host and guest use only `dev.tryomarchy.fido.v2`. Compatibility between older and newer protocol-2 versions is preserved:

- **New app + older guest package (`0.1.0-51`–`0.1.0-58`):** The older guest sends `HELLO` eagerly at connect and holds the lease until disconnect, which the new host accepts unchanged.
- **Older app + new guest package (`0.1.0-59`+):** When `tryomarchy.fido_fast_reacquire=1` is absent from `/run/try-omarchy/cmdline`, the guest throttles subsequent `HELLO` frames to 1.05 s after the previous `HELLO` so it never triggers an older app's 1-second reconnect guard. With a current app, the guest re-acquires immediately after `BYE`, while the host bounds clean acquisitions with a 20-per-5-second burst limit and keeps the 1-second guard against unclean preemption.

A guest release (`BYE`), a new guest hello, lease expiry and normal Mac sleep release (`IORegisterForSystemPower` `kIOMessageSystemWillSleep`, pausing new acquisitions until `kIOMessageSystemHasPoweredOn` or `kIOMessageSystemWillNotSleep`) end the lease while keeping the host connection open for a fresh `HELLO` after wake. If a stalled HID or cancellation write prevents clean release within the two-second pre-sleep grace window, the host attempts a bounded force-close of the physical HID interface, shuts down the peer socket, and detaches the stalled worker before acknowledging sleep so a wedged driver close cannot hang power change and the supervisor opens a fresh connection after wake. On host-initiated release, the host sends `BYE` so an active guest restarts cleanly. Exceeding the clean burst limit (20 acquisitions in 5 seconds) is handled as recoverable busy contention with backoff rather than consuming a bridge restart; malformed input and unclean rapid preemption still end the connection, bounded by the launcher's five bridge restarts.

When the guest helper stops or fails, it closes the virtual device and transport without flushing queued reports or appending a release record. If the guest stops without restarting while holding a lease, the host ten-second lease bounds physical release. Host shutdown likewise does not flush partially transmitted reports.

## Acceptance

Synthetic tests cover descriptor and exact-device selection (including serial and port selectors and same-device USB conflict checks), fragmented and malformed frames, queue limits, negotiation before acquisition, on-demand acquire/release cycles, legacy cooldown compatibility, supervisor presence/replug/busy recovery, guest privilege-drop ordering, and pending-response cleanup.

The `make test-fido-simulated` target runs the focused suites without a key or VM. See [the generated cases and their limits](fido-simulated-tests.md). `make e2e` also runs `tests/e2e/fido-check.py` against a live disposable VM on the second boot to verify absent-key cleanliness, UHID creation, systemd `ID_FIDO_TOKEN`/`uaccess` ACLs, idle non-acquisition, on-demand report round-trip, immediate `BYE` on close, fast re-acquire, and virtual-device removal on disconnect.

For physical hardware validation across target vendors and browsers, record this matrix using disposable test credentials and a disposable VM:

- Register and authenticate in the guest browser with the original key and at least one other vendor. Include normal touch and PIN flows.
- Use the key on macOS (`ssh` or browser passkey) while Omarchy is running and idle, then use it in Omarchy, then back on macOS.
- Cancel a browser request while the key awaits touch, kill a CLI request mid-touch, and let another request time out. Verify the next request succeeds immediately.
- Unplug and replug a key with a serial number on another USB port, and a key without a serial number on the same port. Verify automatic reconnection and that an identical unselected twin is never acquired.
- Close the Mac lid while idle and during a pending request, then wake it. Verify release before sleep, bounded recovery, and normal host and guest use.
- Try concurrent Mac and guest FIDO access. Verify forwarding recovers automatically without exhausting bridge restarts.
- Test app-before-package and package-before-app updates, malformed peer input, a missing key and an unsupported descriptor. The VM must remain usable.

See [the user guide](../manual/security-key.md), [integration updates](integration-updates.md), the [FIDO HID specification](https://fidoalliance.org/specs/fido-v2.3-ps-20260226/fido-client-to-authenticator-protocol-v2.3-ps-20260226.html#usb-hid), and [Linux UHID](https://docs.kernel.org/hid/uhid.html).
