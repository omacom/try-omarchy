# Troubleshooting

## Common problems

| Problem | What to do |
| --- | --- |
| Command-Space and similar shortcuts go to macOS | Grant Accessibility in the launcher (**Device Control and Data Access** on macOS 27.0–27.2; **System & App Protection Override** on macOS 27.3 and newer). On macOS 27.3+, **Choose Apps** is not enough: choose **Override System Protections** (**Control Your Entire Mac and All Apps**) |
| On macOS 27.3+, the permission sheet only lets you click **Undo** (no **Allow** button) | Open **System Settings → Privacy & Security → System & App Protection Override** (not **Accessibility**), select Try Omarchy, choose **Override System Protections** (**Control Your Entire Mac and All Apps**), and confirm each row in the sheet so **Allow** becomes clickable |
| The camera or microphone doesn't work | Grant the permission in the launcher, or in **System Settings → Privacy & Security** |
| Something broke after `omarchy update` | [Roll back to the snapshot from before the update](updates-and-data.md#roll-back-an-update) |
| The desktop stays black after `omarchy update` | See [black desktop after an update](#black-desktop-after-an-update) |
| After a restart or the first `omarchy update`, the window stays on the firmware text | Limine started the boot entry the VM's image was built with. Restart, click into the window as it appears and tap the down arrow key to show the boot menu. Pick the second **Omarchy** entry. Once Omarchy starts, an up-to-date Try Omarchy removes the old entry |
| Omarchy doesn't boot, or hangs | Read the console log: `~/Library/Application Support/Try Omarchy/VM/v1/shell/console.log`. The previous launch's log is `console.log.1` |
| Touch ID falls back to a password | Bring the Omarchy window to the front. If it keeps happening, check that `timedatectl` reports a synchronized clock |
| SSH warns that the host key changed | A new VM has a new key. Run `ssh-keygen -R '[127.0.0.1]:2222'` |
| The VM's external drive isn't connected | Connect it again, or switch back to the default folder when the app offers to |

## Black desktop after an update

Omarchy's update to Hyprland 0.57 can leave the VM's desktop black: no bar, no wallpaper, no windows. Newer versions of the app fix it at Omarchy's next boot. Until you have one, fix it over SSH:

1. Quit the app. In the launcher's **Port Forwarding**, choose **Add SSH** and save it. Then start Omarchy.
2. In the Mac's Terminal, connect with `ssh -p 2222 <user>@127.0.0.1` and run:

   ```sh
   mkdir -p ~/.config/uwsm/env.d
   echo 'export AQ_NO_ATOMIC=1' > ~/.config/uwsm/env.d/60-vm-display
   sudo reboot
   ```

Omarchy's update to Mesa 26.3 can leave the desktop black too, sometimes with only the pointer showing. Newer versions of the app fix it the next time Omarchy starts, with nothing to change inside Omarchy.

Omarchy's update to its new login screen can leave the desktop black as well, while Super+Return opens nothing. Newer versions of the app fix this one the next time Omarchy starts too.

To undo the update instead, [roll back to the snapshot from before it](updates-and-data.md#roll-back-an-update).

## Report a problem

- **If it also happens on Omarchy on real hardware,** report it to [Omarchy](https://github.com/omacom/omarchy/issues).
- **Otherwise,** open an [issue](https://github.com/omacom/try-omarchy/issues). Include your app version, macOS version and Mac model. Attach the console log if Omarchy failed to boot, after you've checked it for personal information.
- **Security problems** go through [SECURITY.md](../SECURITY.md), not a public issue.
