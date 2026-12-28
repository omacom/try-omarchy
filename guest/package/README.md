# try-omarchy guest package

`try-omarchy` holds everything Try Omarchy adds to a stock aarch64 Omarchy
install running in the Mac app (see [the architecture](../../docs/architecture.md)):

- the host bridges: clipboard, audio, camera, battery (including the DKMS
  `try-omarchy-battery` module, whose source is in `try-omarchy/battery`),
  time zone, Touch ID for sudo, 1Password and Bitwarden, opt-in USB FIDO forwarding, and the settings port;
- the Mac shared folder mount and the home-folder link;
- the launcher's per-boot settings;
- first-boot language seeding and the Mac JIS 英数/かな keys;
- SSH on demand;
- `try-omarchy-import-previous`, which copies files and packages from a VM of
  an earlier direct-boot app version that the app attaches read-only;
- `try-omarchy-export-home`, which exports the home, encrypted, for a move to a
  native Omarchy install ([native install export](../../docs/native-install-export.md));
- root filesystem growth and virtual-disk tuning (`99-try-omarchy-disk.conf` sorts after Omarchy's `99-omarchy-sysctl.conf` to set `vm.dirty_background_bytes = 8388608` system-wide and clear `vm.dirty_background_ratio`, overridable or maskable via `/etc/sysctl.d/99-try-omarchy-disk.conf` or a `zz-*.conf` drop-in; `try-omarchy-disk-tuning.service` converts single-device btrfs `DUP` metadata to `single` once—trading away Btrfs's second metadata copy for localized corruption recovery, restorable with `sudo btrfs balance start -mconvert=dup /`—and remounts unmodified bare `compress=zstd` mounts to `compress=zstd:1`, disableable by masking the unit);
- removing the factory image build's boot entry once the VM has its own;
- the Hyprland display and input profile for the VM, and the Mac's camera
  notch for Omarchy's bar ([camera notch](../../docs/camera-notch.md));
- the guest status reporter and the integration package installer.

```sh
make guest-package   # dist/guest/packages/try-omarchy-<version>-aarch64.pkg.tar.zst
make test-guest      # contract tests for the package's scripts and layout
```

`build.sh` packs only the files the repository tracks, or new files it does
not ignore, so caches and other local files never reach the package.

## Rules

- **No file another package owns is edited.** The package installs under
  `/usr`, plus `/etc/UPower/UPower.conf.d`, a Limine pre-hook in
  `/etc/boot/hooks/pre.d`, a fontconfig link,
  `/etc/chromium-flags.conf`, the Limine drop-ins
  `/etc/limine-entry-tool.d/50-try-omarchy-console.conf` and
  `50-try-omarchy-cpu.conf`, and
  `/etc/mkinitcpio.conf.d/90-try-omarchy-vm.conf` (all pacman `backup`
  files), Omarchy's sleep switch
  `/etc/systemd/sleep.conf.d/omarchy-sleep-disabled.conf` (a `backup` file;
  the System menu then hides Suspend and Hibernate, which a VM cannot wake
  from), `/etc/sudoers.d/try-omarchy-timezone` and `try-omarchy-export`,
  `/etc/profile.d/try-omarchy.sh`, the Italian Apple keyboard layout
  `/etc/xkb/symbols/macintosh_vndr/it` (see
  [Mac keyboard geometry](../../docs/mac-keyboard.md)), and one link in
  Omarchy's platform root, `/usr/share/omarchy-platform/display-cutouts.json`,
  to this boot's `/run/try-omarchy/display-cutouts.json` (plain `aarch64` has
  no platform package). Nothing goes under `/usr/local`, `/usr/share/omarchy`
  or `/etc/skel`. Customisation uses
  systemd drop-ins, presets and udev rules, a libinput quirk for the pinch
  touchpad, rows in the user's Omarchy menu extension, plus one loader in the
  user's Omarchy toggles directory.
- **No kernel command line from the host.** The guest owns its boot. The app
  passes its settings as the systemd credential `tryomarchy.host` (SMBIOS
  type 11): one line of `key=value` tokens. `try-omarchy-host-config.service` publishes them at
  `/run/try-omarchy/cmdline` for the other units and scripts to read.
  Only `snapshot-boot` reads `/proc/cmdline`, for the `rootflags` of the guest's own boot entry, which Limine writes.
- **Upgrades need no downloads.** The app installs this package at a VM's
  boot from its own copy, possibly offline or with a stale package database,
  so every hard dependency is already in the factory image. Anything new the
  guest needs goes to `optdepends`, which the factory build installs from the
  package's metadata.
- **Units are enabled by preset.** They are enabled on first install. A unit
  added in a later release is enabled by name in `post_upgrade`. The install
  also enables `systemd-timesyncd` (once, on upgrades from before `0.1.0-13`),
  which stock Omarchy leaves to the distribution. Removing the package
  disables its own units again.
- **Menu rows go through Omarchy's menu extension.** `menu-entries` adds Try
  Omarchy's rows once each and changes some of Omarchy's: the Timezone row's
  action, and the conditions that show Direct Boot, Firmware, the Wi-Fi and
  Bluetooth restarts, the battery percentage toggle and three game rows.
  Omarchy's merge replaces a row whole, filling every field an extension
  leaves out with a default (its menu documentation says only declared fields
  are replaced), so each changed row carries Omarchy's complete row, read from
  the installed Omarchy at every login, with our change applied. Rows still
  exactly as written follow Omarchy's later changes, including a row Omarchy
  moves (Timezone, now under Setup → Region), whose old row is hidden until
  Omarchy has it again; rows the user edits or removes are left alone. The settings row and its desktop entry, which the app
  launcher hides, say Try Omarchy Settings in every app that runs the VM.

## Host interfaces

| Port or share | Direction | Use |
| --- | --- | --- |
| credential `tryomarchy.host` | host → guest | Keyboard geometry, locale, time zone, shared folder name, SSH, VirGL flags, the camera housing, the [display layout](../../docs/multi-display.md) and the panel's output |
| credential `tryomarchy.package` + 9p `tryomarchy-packages` | host → guest | The app's bundled package, installed before login when newer |
| `dev.tryomarchy.guest` | guest → host | Status reports (protocol 1, JSON lines every 10 s) |
| `dev.tryomarchy.awake` | guest → host | Omarchy's Stay Awake state, `on` or `off`, on each change and every 10 s; the Mac drops an `on` after 30 s of silence |
| `dev.tryomarchy.{audio,clipboard,camera,battery,timezone,authentication,settings}` | both | The host bridges, one port per integration |
| `dev.tryomarchy.fido.v2` | both | Optional protocol-2 FIDO bridge |

A status report looks like this:

```json
{"channel":"edge","kernel":{"installed":"7.2.8-11","running":"7.2.8-11-omarchy"},
 "omarchy":"4.0.0.r7024.g246f33a-1","package":"0.1.0-1","protocol":1}
```

The app reads only the fields it knows. A guest ignores any port it does not
know about. Either side can therefore be updated first.

## Device access, SSH, language and input

- The user-facing ports (audio, clipboard, camera, settings) and the camera
  loopback device carry `TAG+="uaccess"`. logind grants them to whoever holds
  the active session. Omarchy's owner provisioning does not add the owner to
  `audio`, `video` or `users`. Audio, camera and clipboard bridges follow
  `graphical-session.target`, so provisioning and SSH user managers do not
  compete with the desktop for the host ports. Package upgrades move enabled
  global audio and camera units to that target, preserving disabled units.
- With SSH forwarded, `try-omarchy-ssh-access` starts sshd for that boot. It
  also allows port 22 through Omarchy's ufw firewall: from the NAT gateway
  `10.0.2.2`, or from anywhere when the VM is bridged
  (`tryomarchy.ssh_from=any`). It removes the rule again on boots without
  SSH.
- `try-omarchy-locale` sets `LANG` from the Mac's language while Omarchy's
  owner provisioning is pending, on first boot or after Omarchy's factory
  reset. It generates the locale first.
- Omarchy chooses the input method itself. On a Mac JIS keyboard,
  `try-omarchy-input-init` maps かな/英数 to input method on/off once per
  user; see [Japanese input](../../docs/japanese-input.md).

## Time zone

`try-omarchy-timezone.service` follows the Mac's time zone.
Omarchy's setup form lists `timedatectl list-timezones` and preselects `OMARCHY_FORM_TIMEZONE_DEFAULT`.
The package's `timedatectl` stand-in in `/usr/lib/try-omarchy/shims`, on the setup service's `PATH` only, puts **Same as macOS** first and sends the choice to `try-omarchy-timezone --select`.
The setup service's drop-in runs `/usr/lib/try-omarchy/setup-form-defaults` first, which sets that default to **Same as macOS** through `/run/try-omarchy/setup-form.env`.
**Same as macOS** follows the Mac; a named zone, there or later, is a fixed choice.

The package's menu extension changes the action of Omarchy's **Timezone**
row (`update.timezone`). It opens `try-omarchy-timezone-menu`:
Omarchy's zone list with **Same as macOS** first, which turns following back
on. A sudoers rule lets that picker run `try-omarchy-timezone --follow-mac`
or `--select <zone>` without a password, as Omarchy's own rule does for
`timedatectl set-timezone`.

## Ghostty

Ghostty needs desktop OpenGL 4.3; VirGL here offers OpenGL ES 3.0, so the
stock package exits at startup. `/usr/lib/try-omarchy/bin/ghostty` runs it with
`LIBGL_ALWAYS_SOFTWARE=1`. `/etc/profile.d/try-omarchy.sh` puts that
directory first on `PATH` (Omarchy's session takes `PATH` from the login
shell), and the session's `environment.d` puts `/usr/share/try-omarchy/xdg`
first in `XDG_DATA_DIRS`, whose Ghostty desktop entry calls the wrapper. Pacman
hooks keep that entry linked only while Ghostty is installed, since Omarchy's
launcher ignores `TryExec`. A
user-unit drop-in covers D-Bus activation and starts the unit as `Type=dbus`:
Ghostty 1.3.1's `notify-reload` unit fails under systemd 262. The wrapper
sets `LIBGL_ALWAYS_SOFTWARE=0` for programs started in Ghostty, so they keep
the GPU. See [Ghostty](../../docs/ghostty.md).

Kitty creates a GL context on VirGL but its window stays empty, so
`/usr/lib/try-omarchy/bin/kitty` runs it on the software renderer the same
way, found on the same `PATH` (Kitty's desktop entries run `kitty` by name).
It passes `-o env=LIBGL_ALWAYS_SOFTWARE`, which leaves the variable empty,
and so false, for programs started in Kitty.

## Project wallpaper

The project wallpaper ships in `/usr/share/try-omarchy/backgrounds/tokyo-night/`.
`user-setup` links each file there into the user's
`~/.config/omarchy/backgrounds/<theme>/` once, where Omarchy's background
switcher offers it beside the theme's own backgrounds. Omarchy's default and
current background stay as they are, and a link the user removes stays
removed.

## Boot configuration

`/etc/limine-entry-tool.d/50-try-omarchy-console.conf` adds `console=hvc0`
and repeats `console=tty0`, so the screen stays `/dev/console`. Kernel and
boot messages then also reach the VM's virtio console, which the app keeps as
`console.log`. `plymouth.ignore-serial-consoles` keeps the serial log from
hiding Plymouth's graphical splash.

`/etc/mkinitcpio.conf.d/90-try-omarchy-vm.conf` adds `virtio_gpu` to the
initramfs. QEMU's display modalias resolves only to `virtio_pci`, so
mkinitcpio's autodetection otherwise leaves the GPU driver out and Plymouth
starts before the driver loads.

`/etc/limine-entry-tool.d/50-try-omarchy-cpu.conf` adds `arm64.nosme`. The
M4 reports SME without SVE, and QEMU under HVF cannot hide SME, so programs
that run an SVE instruction outside streaming mode crash with SIGILL. Chips
before the M4 have no SME.

These settings take effect when Limine's boot image is rebuilt, which the
factory build does and every kernel update does. A package upgrade that adds
boot configuration rebuilds it once, so existing VMs pick it up at their next
boot.

## The factory's boot entry

The factory image is built under a machine ID of its own and sealed without it, so each VM makes its own ID at first boot.
Omarchy's first-boot setup then adds a Limine entry for the VM's ID and keeps the build's, because on a shared ESP other IDs belong to other systems.
Limine lists the build's entry first and boots it by default. After `omarchy update` the VM would keep booting the image's kernel, whose modules the update removed, or, where the factory built a UKI, stop at a hash mismatch on the UKI both entries name.

`/usr/lib/try-omarchy/factory-boot-entry` removes the build's entry with `limine-entry-tool --remove-entry`, and then its kernel directory on the ESP.
It runs after first-boot setup (the setup service's drop-in), and once on the upgrade to `0.1.0-42` for VMs set up earlier.
It acts only in a VM from Try Omarchy's factory (the image manifest's `builder=try-omarchy-upstream`), and only when this machine has one entry whose files are all on the ESP.
It removes only an entry named by another machine ID with one `linux-omarchy` kernel entry, which boots the vmlinuz and initramfs in that ID's directory or the `linux-omarchy` UKI, and that directory when it holds no more than those two files.
Entries with snapshots, other kernels or other UKIs stay, and so do the VM's own entry and directory. UKI files are never removed.
The factory build checks that the image has this layout.

## Hyprland

Omarchy has no system-wide Hyprland drop-in directory. At the owner's first
provisioning and at every graphical login, `user-setup` places one loader at
`~/.local/state/omarchy/toggles/hypr/zz-try-omarchy.lua`. Omarchy loads that
directory after the user's own configuration on every reload. The loader runs
`/usr/share/try-omarchy/hyprland.lua`, which the package owns. That file
hides the guest cursor on VirGL (Cocoa draws the Mac's). It hides it again when
a window closes or a Hyprland configuration change reveals it, including when
Omarchy locks while the screensaver is running. It also keeps the mode in sync
with the window through EDID, and applies the pinch and Apple keyboard input
rules.

The session's `environment.d` sets `AQ_NO_ATOMIC=1`, so Hyprland's Aquamarine
backend drives virtio-gpu through the legacy DRM interface. Its atomic commits
wait forever for a page flip there and leave the desktop black
([#429](https://github.com/omacom/try-omarchy/issues/429),
[aquamarine#343](https://github.com/hyprwm/aquamarine/issues/343)). The line
goes once Omarchy's aarch64 Aquamarine carries the upstream fix.
