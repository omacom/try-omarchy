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

## USB devices

Choose one external USB device in the launcher's **Sharing** pane — or in **Setup → Try Omarchy Settings** while Omarchy is running — to attach it directly to Omarchy.

- **Changes apply live.** You can attach, switch, turn off, unplug, and replug devices while Omarchy is running without restarting or stalling the VM.
- **Driverless devices work right away.** Debug probes, SDR receivers, and custom boards attach without extra setup.
- **macOS-managed devices use the USB helper.** Drives, serial adapters, audio interfaces, webcams, and phones need a one-time approval of the USB helper in System Settings (use **Set Up / Repair USB Helper…** inside the USB Device picker).
- Before removing or repairing the USB helper, turn off sharing in every running VM. You can remove a pending registration without approving it first. After updating Try Omarchy, use **Set Up / Repair USB Helper…** if the old helper no longer connects.
- **Drives hand off safely.** Mounted USB drives unmount on macOS before Omarchy takes them, and flush and unmount cleanly inside Omarchy before returning to macOS on turn-off, switching, or Mac sleep. If files are open on macOS or inside Omarchy, Try Omarchy keeps the drive on its current side, tells you which volume is busy, and completes the handoff automatically once those files are closed or the drive is ejected.
- If Omarchy can’t restore write access or ejects only part of a drive, the warning stays visible until the drive ejects cleanly or you reconnect it.
- **Devices with a serial number follow across ports.** Devices without a unique serial number stay tied to the USB port you selected.
- **Safety limits.** Hubs, built-in Mac hardware, the macOS boot disk, and any drive holding your Omarchy VM cannot be passed through.
- **Security keys.** For FIDO2/WebAuthn keys, prefer the dedicated **Security Key** integration so your Mac keeps access when Omarchy isn't using the key.
