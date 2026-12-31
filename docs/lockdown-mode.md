# Lockdown Mode

Lockdown Mode isolates an Omarchy virtual machine from the host Mac when running untrusted code or autonomous agents. It is off by default and configured per VM in the launcher's **Security** pane.

## What Lockdown Mode changes

Both the Swift launcher and `run-qemu-gpu.sh` enforce Lockdown Mode independently. Turning it on overrides normal Sharing and Network settings for that launch without erasing them, so turning it off restores the previous setup.

### Host integrations removed (and minimal surfaces retained)

When Lockdown Mode is active, the launcher omits every personal data, device, and bridge integration:

- **No shared folders or 9p devices:** both the personal shared folder (`mac`) and the automatic integration-package share (`tryomarchy-packages`) are omitted, so zero virtio-9p surface is exposed to the guest.
- **No host bridges:** clipboard, camera, Touch ID (`authentication`), FIDO, battery, live time zone, Stay Awake, guest status, and Settings virtio-serial ports and host helper processes are omitted.
- **No USB passthrough or previous-VM disk attachment:** `usb-host` and read-only attachment of older VM disks are omitted.
- **No audio capture or playback:** QEMU omits `intel-hda`, `hda-micro`, `-audiodev`, and `dev.tryomarchy.audio`. The lockdown QEMU binary (`Try Omarchy Lockdown`) carries only `com.apple.security.hypervisor` and does not carry `com.apple.security.device.audio-input`.
- **No port forwarding or bridged networking:** `hostfwd`, SSH host rules, and bridged `socket_vmnet` are disabled.
- **No Mac language, locale, or time zone sharing:** `tryomarchy.mac_language`, `tryomarchy.locale`, and `tryomarchy.timezone` are omitted from SMBIOS boot metadata (alongside omitting the live `dev.tryomarchy.timezone` bridge), and QEMU runs with a fixed `LANG=en_US.UTF-8` environment. Fresh VMs default to `en_US.UTF-8` and keep their own time zone inside Omarchy.

To keep the local graphical window, keyboard, and clean shutdown working, Lockdown Mode intentionally retains only these non-credential surfaces:

- **Display layout channel (`dev.tryomarchy.display`):** an in-process Unix socket inside the private run directory that QEMU's Cocoa display reads to map pointer coordinates to guest outputs.
- **Boot configuration metadata:** non-sensitive SMBIOS parameters describing VirGL enablement, keyboard geometry (`ansi`/`iso`/`jis`), and display arrangement. No Mac language, locale, time zone, credentials, file paths, or user secrets are passed.
- **Console log and local QMP socket:** `hvc0` writes guest console output to `console.log` inside the VM's folder, and QEMU listens on `qmp.sock` inside the private run directory for lifecycle control (such as graceful shutdown).

### Fail-closed preference handling

If saved Lockdown Mode settings are unreadable, come from a newer schema version, or contain an unrecognized network mode, Try Omarchy fails closed and refuses to launch the VM instead of reverting to normal mode. If the entire VM settings file is damaged, save Lockdown Mode in Security to replace the damaged file before changing other settings. After a storage fallback, the selected VM’s own Lockdown settings apply.

Home and Security show the running VM’s launch mode separately from changes that take effect after restart. The switch and network picker edit the saved choice. The next launch includes any overrides from `OMARCHY_QEMU_GPU_LOCKDOWN` and `OMARCHY_QEMU_GPU_LOCKDOWN_NETWORK`. The [kit](vm-kit.md#settings) opens Security from the Mac menu bar while the guest Settings bridge is disabled.

### OS-level macOS Seatbelt sandbox around QEMU

In Lockdown Mode, `run-qemu-gpu.sh` launches `Try Omarchy Lockdown` under `/usr/bin/sandbox-exec` with `Contents/Resources/sandbox/qemu-lockdown.sb` (default-deny):

- **Filesystem confinement:** read-only access to the signed app bundle, UEFI firmware, and minimal macOS system libraries, fonts, ColorSync profiles, and graphics/display preference files required by Cocoa, Metal, and OpenGL; read-write access strictly limited to that single VM's `shell/` directory (or the ephemeral run directory in disposable mode) and its private `/private/tmp/omarchy-qemu-gpu.XXXXXX` run directory. Both `Try Omarchy Lockdown` and `omarchy-isolated-net` start with a stripped environment (`env -i` with a minimal allowlist) and a working directory inside the private run folder, and QEMU's `HOME`, `CFFIXED_USER_HOME`, and `TMPDIR` point to empty private directories inside the run directory. QEMU has zero read or write access to the user's home folder, `~/.ssh`, `~/Documents`, `~/Library/Keychains`, or other VMs.
- **Network confinement:** all direct IP, TCP, UDP, mDNS, and arbitrary Unix sockets are denied by the macOS kernel. Only QEMU's local QMP socket, its in-process display layout socket, and (in Isolated Internet mode) the single pre-arranged Unix stream socket to `omarchy-isolated-net` are permitted.
- **No subprocesses or sensors:** `fork()` and arbitrary `exec()` are denied, and `device-microphone` and `device-camera` are explicitly denied.

If `sandbox-exec`, the lockdown binary, or the sandbox profile is missing or fails to start, launch fails closed and never falls back to running QEMU unsandboxed.

## Network modes

### Offline (Air-Gapped)

Offline mode passes `-nic none` and attaches no virtual network interface to the guest. No network helper runs, and QEMU's sandbox denies all outbound network sockets.

### Isolated Internet

Isolated Internet mode gives the guest outbound access to the public internet while blocking the host Mac and local networks:

- **Process separation:** QEMU itself remains completely network-less and connects over `-netdev stream` (a single `0600` Unix domain socket) to a dedicated C helper, `omarchy-isolated-net`.
- **Helper sandbox:** `omarchy-isolated-net` runs under `/usr/bin/sandbox-exec` with `Contents/Resources/sandbox/isolated-net.sb`. It has zero read or write access to user files or VM disks, cannot bind or listen on any IP port, cannot connect to `localhost` (`127.0.0.1` or `::1`), and cannot spawn subprocesses.
- **Default-deny public-unicast egress filter:** enforced both before frames enter `libslirp` and again inside `libslirp` immediately before every `connect()` and `sendto()`. Only globally routable public unicast IPv4 and IPv6 addresses (`2000::/3` minus special ranges) are allowed.
  - Blocked IPv4 ranges: `0.0.0.0/8`, `10.0.0.0/8` (RFC 1918 and virtual NAT `10.0.2.0/24`), `100.64.0.0/10` (CGNAT and Tailscale), `127.0.0.0/8`, `169.254.0.0/16` (link-local and cloud metadata), `172.16.0.0/12`, `192.0.0.0/24`, `192.0.2.0/24`, `192.88.99.0/24`, `192.168.0.0/16`, `198.18.0.0/15`, `198.51.100.0/24`, `203.0.113.0/24`, `224.0.0.0/4`, `240.0.0.0/4`, and `255.255.255.255`.
  - Blocked IPv6 ranges: everything outside `2000::/3` (including `::`, `::1`, `::/96`, `::ffff:0:0/96`, `64:ff9b::/96`, `64:ff9b:1::/48`, `100::/64`, `fc00::/7`, `fe80::/10` including macOS KAME embedded scope IDs `fe80:XXXX::`, `fec0::/10`, and `ff00::/8`), plus `2001::/32` (Teredo), `2001:2::/48`, `2001:10::/28`, `2001:20::/28`, `2001:db8::/32`, `2002::/16` (6to4), `3fff::/20`, and any address with a non-zero scope ID.
  - Dynamic host networks: `omarchy-isolated-net` requires initial host interface discovery to succeed at startup and refreshes host interface addresses and on-link subnets every 5 seconds (never calling `getifaddrs()` per packet), blocking all host interface IPs, on-link subnets, and point-to-point peer/VPN addresses even when the Mac has a public IP. If either address table overflows, the helper blocks egress immediately until discovery succeeds. If discovery remains stale for more than 60 seconds, egress fails closed until discovery succeeds again.
  - Virtual NAT endpoints: `10.0.2.2` allows only unfragmented DHCP (`68 -> 67`); `10.0.2.3` and `fec0::3` allow only unfragmented UDP/53 and TCP/53 to the in-helper DNS proxy (TCP/53 is forwarded by `libslirp` strictly to a private `0600` Unix socket inside the helper), plus unicast NDP NS/NA to `fec0::3`; `10.0.2.255` and all non-service ports on `10.0.2.2`, `10.0.2.3`, `fec0::2`, and `fec0::3` are dropped.
  - Framing and encapsulation hardening: 802.1Q VLAN tags, IPv4 options (`ihl != 5`), and IPv6 extension headers are dropped. Active `libslirp` sockets are capped at 512, pending UDP DNS queries at 64, TCP DNS sessions at 16 (up to 64 queries per persistent TCP connection with a 10-second idle timeout), upstream TCP DNS sockets close on a bounded worker pool (up to 256 queued closes before falling back to synchronous `close()` to cap file descriptor use) so macOS network content filters do not stall the helper event loop under normal load, and guest frame reads are bounded per `poll()` iteration so sustained guest traffic cannot starve internet replies or refreshes.
- **DNS rebinding and host-DNS protection:** `libslirp`'s built-in DNS forwarder is disabled. The helper runs a strict UDP/53 and TCP/53 DNS proxy that forwards only validated public-domain queries to the host's non-loopback, non-link-local resolvers in `/private/var/run/resolv.conf` (falling back to `1.1.1.1` and `9.9.9.9`), shares a three-second timeout across up to four resolvers before returning `SERVFAIL`, clamps EDNS0 payload size to 1232 bytes, transparently upgrades truncated (`TC=1`) UDP responses upstream over TCP (and supports persistent/pipelined guest TCP/53 retries to `10.0.2.3:53` and `[fec0::3]:53` up to 16 KiB), and rejects malformed queries, AXFR/ANY queries, single-label names, local domains (`.local`, `.localhost`, `.lan`, `.home.arpa`, `.localdomain`, `.internal`), and reverse-DNS lookups for non-public IPs. Every upstream UDP and TCP response is parsed with pointer-loop protection and refused (`RCODE=REFUSED`) if any `A`, `AAAA`, or `SVCB`/`HTTPS` `ipv4hint`/`ipv6hint` record resolves to a non-public or host-interface address. Destination validation also runs again right before `connect()` and `sendto()`.

## Threat model and honest boundaries

Lockdown Mode reduces the host attack surface to a small, audited set of boundaries, and is designed to stop guest malware or compromised agents from reading Mac files, pivoting to `127.0.0.1` or LAN/Tailscale services, recording audio or video, or reading the clipboard.

Lockdown Mode does **not** eliminate shared hardware or macOS kernel trust boundaries:

- **Apple Silicon CPU and macOS kernel / HVF:** the VM runs on the host CPU under Apple Hypervisor Framework. A vulnerability in XNU or HVF is outside this sandbox.
- **Host GPU and VirGL:** accelerated graphics replay guest commands through VirGL to Apple's OpenGL/Metal drivers and WindowServer. A vulnerability in VirGL or macOS graphics drivers could compromise the sandboxed QEMU process, though the Seatbelt sandbox still blocks access to user files and direct network sockets.
- **WindowServer and keyboard/pointer input:** the VM renders into a native macOS window and receives keyboard and pointer events from macOS while focused.
- **Public internet egress (Isolated Internet mode only):** code running in the guest can reach arbitrary public IP addresses and exfiltrate data stored inside that VM's own disk. Use **Offline (Air-Gapped)** mode when the guest must not communicate externally at all.
- **Integration package updates:** while Lockdown Mode is active, the bundled `try-omarchy` package is not shared into the guest. Boot once outside Lockdown Mode if you want the app to deliver a newer `try-omarchy` package.
