# Files, network and devices

## Shared folder

Share one Mac folder from the launcher's **Sharing** pane. It shows up in Omarchy's home folder under the same name: `~/Work` on the Mac is `~/Work` in Omarchy.

- Omarchy can read and write it, so share only what Linux apps may change.
- You can't share your whole home folder, `~/Library` or system folders.
- Keep databases and build caches on Omarchy's own disk, and never open the same SQLite database or other locked files from both macOS and Omarchy at the same time. See [shared-folder safety](../docs/shared-folder-safety.md).

## Reaching services

- **From Omarchy to the Mac:** connect to `10.0.2.2:<port>`.
- **From the Mac to Omarchy:** add a port forward in the launcher's **Network** pane. Forwards listen only on the Mac's `127.0.0.1`, so other devices can't reach them. The service in Omarchy must listen on `0.0.0.0`, not only on localhost.

## SSH

1. Finish Omarchy's first-boot setup.
2. In **Port Forwarding**, choose **Add SSH** and save it. That forwards Mac port `2222` to Omarchy's port `22`.
3. Connect with your Omarchy username and password: `ssh -p 2222 <user>@127.0.0.1`. Then add a key with `ssh-copy-id -p 2222 <user>@127.0.0.1` if you want one.

To shorten the command, add this to `~/.ssh/config`. It then works for `ssh omarchy`, `scp`, `rsync`, Git and VS Code Remote SSH:

```text
Host omarchy
  HostName 127.0.0.1
  Port 2222
  User <user>
```

A new VM has a new host key. If SSH warns that the key changed, run `ssh-keygen -R '[127.0.0.1]:2222'`.

## Bridged networking

By default, Omarchy shares the Mac's connection (NAT). **Bridged** gives Omarchy its own address on your network instead.

- The first time, approve the networking helper in System Settings.
- Port forwards don't apply in bridged mode. Services are reachable on Omarchy's own address. SSH from the network is a separate opt-in.
- Omarchy keeps the same MAC address across updates and moves, so you can reserve its IP in your router.
- If you copy a VM to run beside the original, generate a new MAC address for the copy first.
- Only one bridged VM can run at a time.

## USB devices (experimental)

Choose one USB device in the launcher's **Sharing** pane, and Omarchy gets it at the next launch.

- **Only devices with no macOS driver work.** These are things like SDR receivers, debug probes and custom boards. macOS keeps drives, keyboards, audio interfaces and docks.
- **Hubs can't be passed through.**
- **The device is tied to its port.** If you move it to another port, choose it again.
- **Keep it plugged in while Omarchy runs.** Unplugging it can freeze the window for up to 30 seconds.

## Lockdown Mode

Turn on **Lockdown Mode** in the launcher's **Security** pane before running untrusted code or agents. Your normal Sharing and Network settings are kept and restored when you turn Lockdown Mode off.

Home and Security show how the current VM is running. If you change Lockdown Mode or network access, restart Omarchy to apply the change. An environment override can change the next launch without changing your saved choice.

If another Mac app runs Omarchy in Lockdown Mode, use the lock shield in the Mac menu bar. It reopens Settings on Security each time, even after you save Off. The guest’s Setup menu can’t open Mac settings in this mode.

If you switch to the default folder because a drive is disconnected, the VM in that folder uses its own Lockdown settings. If the VM settings file is damaged, launch stops. Saving your Lockdown choice in **Security** replaces the damaged file.

- **Mac data and device integrations turn off:** shared folders, clipboard, camera, microphone, audio, Touch ID, FIDO, USB passthrough, port forwarding, bridged networking, Mac language/locale/time zone sharing, and automatic integration-package sharing are disabled. Only local display/window sizing and basic display/keyboard boot metadata remain.
- **QEMU runs in a macOS sandbox:** QEMU can read and write only the selected VM's disk and private run folder (plus read-only app bundle and required macOS graphics libraries), has no access to your home folder or other VMs, and cannot make direct network connections.
- **Offline (Air-Gapped):** Omarchy starts with no network interface and zero network access.
- **Isolated Internet:** Omarchy reaches the public internet through a separate sandboxed helper that blocks `127.0.0.1`, LAN networks, Tailscale/CGNAT addresses, local DNS names, and DNS rebinding.
- **Boundaries:** Lockdown Mode does not separate the VM from Apple Silicon hardware, the macOS kernel/HVF, the Mac GPU/VirGL driver stack, or WindowServer display and keyboard input. See [Lockdown Mode](../docs/lockdown-mode.md) for the full threat model.
