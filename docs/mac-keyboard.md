# Mac keyboard geometry

Try Omarchy maps the host Mac keyboard class (ANSI / ISO / JIS) into the
guest. That corrects the ISO Section / extra-ISO key inversion for every
layout. For xkeyboard-config Mac vendor layouts (`ch de dk fi fr gb is it
latam nl no pt se us` with an empty variant) it also selects Macintosh
legends, except for Italian: XKB's Macintosh Italian is the QZERTY
typewriter layout of keyboards Apple no longer sells, so the guest uses the
QWERTY Italian layout of current Apple keyboards instead.

## Host

`omarchy-vm-helper --host-keyboard-geometry` reports `ansi`, `iso`, or
`jis`. Unknown Carbon classes fail the launch. The launcher exports
`TRYOMARCHY_KEYBOARD` to QEMU and adds `tryomarchy.keyboard=` to the
`tryomarchy.host` credential. Cocoa swaps `KEY_GRAVE` and `KEY_102ND` only
when that value is `iso`. `--reset-storage-only` skips the probe.

## Guest

The `try-omarchy` package's Hyprland profile loads
`/usr/share/try-omarchy/apple-keyboard-input.lua` on every configuration
reload. It sets only `kb_model = "applealu_" .. geometry`. Layout and variant
stay whatever Omarchy setup chose. A missing token is a no-op. The profile
loads after the user's own configuration, so no user file is edited.

For Italian, the package ships `/etc/xkb/symbols/macintosh_vndr/it`, which
libxkbcommon reads before xkeyboard-config's copy. It is the standard
`it(basic)` layout, so an Apple model with Italian types QWERTY in any
position of a multi-layout list, and `kb_variant` stays what Omarchy set (its
keyboard layout picker reads it back). `kb_variant = "mac"` still selects
QZERTY.

**Remove any local `frmac` (or similar) TLDE/LSGT symbol swap**, or the ISO
keys invert again on top of the Cocoa swap.

Omarchy's setup form asks for the keyboard layout and input method; it does
not preselect Japanese on JIS Macs. Native 英数/かな mode keys are described
in [Japanese input](japanese-input.md).

## Caps Lock and the Mac input source

On a Mac with a Korean, Chinese or Japanese input method, the guest's input method follows the Mac's input source, however it is switched, for example with Caps Lock or Globe. With **Use Caps Lock to switch input sources** on, as on Korean Macs where Caps Lock is the 한/영 key, a short press switches input source and a long press locks capitals. With the VM focused, the same keys do the same in the guest.

### Behaviour

- `omarchy-vm-helper --host-caps-lock-input` looks for enabled input modes that cannot type ASCII. It reports `hangul` when they are all Korean (`com.apple.inputmethod.Korean`), `input-method` when there are others, and nothing without one. The launcher exports the value as `TRYOMARCHY_CAPS_LOCK` to QEMU, except on JIS Macs, which keep かな and 英数. Without it, nothing changes.
- The guest's input method follows the Mac input source with absolute keys: `KEY_HENKAN` when the Mac's source is an input mode that cannot type ASCII, and `KEY_MUHENKAN` otherwise. So Korean, Pinyin, Zhuyin or Japanese kana turn it on, and ABC or the Japanese input method's own Roman mode turn it off. Omarchy's Fcitx profile already activates the input method on `Henkan` and deactivates it on `Muhenkan`, and XKB maps both keys on every layout through `inet(evdev)`. Older profiles get the two keys from `try-omarchy-input-init`. Cocoa sends the Mac's side when macOS reports that the selected input source changed while the VM window is key, and at the next key event after the window becomes key.
- In `hangul` mode, Cocoa also sends it again on a fresh press of space, return, tab, escape or an arrow key, at most every two seconds. It skips autorepeat because a switch key interrupts the held key in the guest. The Mac's input source is the reference: switching only the guest, with Super+I or a lone Shift, is undone by the next repeat. Fcitx passes a redundant `Henkan` on to the engine, so repeats wait for a key that ends a Hangul syllable anyway.
- In `input-method` mode there is no repeat. Pinyin users leave it for a moment with a lone Shift, which the Mac does not see, and in Mozc a redundant `Henkan` converts the text being typed.
- Locking capitals moves the Mac to ABC, and unlocking can move it back. The guest follows both.
- The guest's Caps Lock follows the Mac's Caps Lock lock state (IOHIDSystem, the state the keyboard light shows). It is compared with the Caps Lock light the guest reports through virtio-input, not with a count of the presses QEMU sent. The comparison happens at key and modifier events, after the press is decided, and the Caps Lock press reaches the guest before the key that needed it. Events from the Caps Lock key itself never change it.
- While the key is down, macOS locks Caps Lock provisionally. A press is decided when the lock state reads unlocked again, when macOS confirms a long press, or after one second. Letters typed while the key is down stay lowercase.
- The full-grab event tap handles the Caps Lock events and passes them on, and `-sendEvent:` hands them to AppKit. Each event is handled once in QEMU. Consuming them kept macOS from locking capitals with the VM focused.
- macOS decides on its own that Globe was pressed alone, then reports the press that triggers its action as key code `0xb3`. The tap passes that event on, so with **Press 🌐 key to: Change Input Source**, Globe switches the Mac's input source with the VM focused, and the guest follows.

### Why it works this way

Apple does not document how macOS reports the 한/영 switch, so the design follows what macOS 26 was measured to do:

- A short press arrives as one `flagsChanged` event with `keyCode` 0xff, without a `kVK_CapsLock` event for the switch. Only an HID event tap sees it; AppKit drops it before `-sendEvent:`. QEMU's Cocoa display forwarded Caps Lock only as a flag change, so the guest saw nothing.
- During a press, the Caps Lock flag of individual events, `+[NSEvent modifierFlags]` and the IOHIDSystem lock state all flicker. Syncing from any of them typed capitals in the guest.
- The input source read while handling a Caps Lock event can be the value before or after the switch, so it is read at the change notification and at ordinary key events.
- A toggle cannot keep the guest in step. Fcitx keeps an input method state per window, a lone Shift also toggles it, and a key sent before Fcitx runs at boot is lost. Absolute keys, repeated, recover from all three.
- A long press is confirmed by a 0xff event that carries the Caps Lock flag while the lock state is set.

The tests replay event sequences recorded on a Korean Mac.

### Known limits

- If the guest's input method changes another way, such as Super+I, a lone Shift or a new window, it follows the Mac again at the next fresh press of space, return, tab, escape or an arrow key after two seconds in `hangul` mode. In `input-method` mode it follows at the Mac's next switch, or when the VM window becomes key again.
- With the keyboard captured, Control–Space goes to the guest, where tmux and other apps use it. It does not switch the Mac's input source; use Caps Lock or Globe.
- The Caps Lock sequences were recorded on a Korean Mac. Japanese and Pinyin were checked by hand with Caps Lock and Globe.
- The 0xff event reaches QEMU only through the full-grab event tap, which needs the Accessibility permission. Without it, Caps Lock behaves as before.
- The keys work only when the guest's Fcitx profile activates on `Henkan` and deactivates on `Muhenkan`. Omarchy writes these for profiles it creates fresh since October 2026, and leaves the hotkeys of older profiles alone. `try-omarchy-input-init` adds the two keys to an older profile's own, once per user, before Fcitx starts. A user who removes them afterwards keeps them removed, and then the guest's input method does not follow the Mac.
- `Henkan` and `Muhenkan` reach the focused application when Fcitx does not handle them, for example in a window without text input, or a redundant `Henkan` reaching the engine. Whether an application reacts to them was not checked. With Mozc in the same group, `Henkan` is also Mozc's conversion key.

## Focus and keyboard capture

Command reaches the guest as Super while macOS identifies QEMU as the foreground
process and its VM window is key, in both windowed and full-screen presentation. A stale
mouse grab cannot authorize global keyboard capture after switching to a Mac
app. App deactivation and window focus loss both release the guest's held keys
and mouse buttons; returning to the VM does not require typing to reset capture.

Held modifiers follow the keyboard. Cocoa releases a guest Shift, Control, Option or Command that an event's flags lack only on a key down, key up or modifier change. Pointer and scroll events never release one. With an external keyboard and mouse, wired or Bluetooth, a pointer event that arrives within a few milliseconds of a modifier press can lack that modifier, which ended Shift+click and Control+click at that motion. Losing focus still releases everything the guest holds.

For diagnosis, `TRYOMARCHY_INPUT_TRACE=1` logs foreground PID, local activation,
window-key state and capture decisions, without recording key contents.
`TRYOMARCHY_INPUT_OBSERVE_ONLY=1` makes the global tap pass every event through;
it observes the capture decision without forwarding or suppressing the event.
These variables apply to the QEMU process and are unset during normal use.

## Releasing the keyboard

Full grab keeps every key with Omarchy while its window is key, including Command–Tab. In Immersive, with the menu bar and Dock hidden, that leaves no keyboard way back to macOS. The release shortcut, Control–Option–G by default, gives macOS the keyboard and the mouse until Omarchy is focused again.

- QEMU reserves Control–Option–G to release its mouse grab, and Omarchy binds nothing to it. Keyboard capture doesn't follow the mouse grab, so on its own it released nothing that mattered.
- Released, Command and every other shortcut go to macOS. Ordinary typing still reaches Omarchy while its window is focused. Keys Omarchy holds are let go, as when focus leaves.
- Capture returns when Try Omarchy becomes the active app again, when the Omarchy view is clicked, or when the shortcut is pressed again.
- The Keyboard sheet's **Release keyboard and mouse** row records another shortcut, with at least one of Control, Option, Shift or Command. A kept shortcut with the same keys is removed, since it would never release. Like the rest of the sheet, the change applies at the next launch.
- The launcher passes it to QEMU as `release-key=5+ctrl+opt`, in the same form as a kept shortcut. With the option set, Control–Option–G has no meaning of its own and reaches Omarchy when it isn't the release shortcut. Without it, as with an older launcher, QEMU keeps its own Control–Option–G.

If input appears stuck, press the release shortcut, then select the Mac application. Quit the VM if host input still does not recover.

## Dedicated keys

In its default mode, an Apple keyboard sends its dedicated keys as plain key events with their own keycodes, not as F-keys. The codes differ by keyboard:

| Key | Built-in M1 Max | Magic Keyboard A1843 |
|---|---|---|
| Brightness down/up (F1/F2) | system-defined events, never reach QEMU's key path | 145 / 144 |
| Mission Control (F3) | 160 | 160 |
| Spotlight / Launchpad (F4) | 177 | 131 |
| Dictation / Siri (F5) | 176 | plain F5 |
| Do Not Disturb (F6) | 178 | plain F6 |

Built-in keyboards send brightness as system-defined events, which always stay with macOS. Full grab would swallow the other keys, so the launcher passes the keycodes the Keyboard setting leaves with macOS to QEMU as `-display cocoa,host-keys=131:144:145:160:176:177:178`, and the Cocoa tap hands them back to macOS. With "Use F1, F2, etc. as standard function keys" on, the same keys arrive as F-keys and always reach Omarchy.

Media transport keys arrive as system-defined aux-control events, which full grab's tap doesn't capture by default. When the Keyboard setting sends them to Omarchy, the launcher passes `media-keys=on` to QEMU. Its tap then also takes previous, play/pause and next while the guest has the keyboard, and sends them as `audioprev`, `audioplay` and `audionext`, which Omarchy's own Hyprland bindings handle. A media key held when focus leaves is released. Volume, mute, brightness and backlight events always stay with macOS. Like the other keys, the setting applies at the next launch.

## Shortcuts kept with macOS

Full grab sends every shortcut to Omarchy, including macOS's own, such as Control–arrow to switch Spaces. The Keyboard sheet's **Shortcuts** list keeps chosen shortcuts with macOS instead.

- Quick picks offer macOS's Spaces shortcuts: Switch Spaces, Mission Control, Application Windows and, when they're turned on in System Settings, Switch to Desktop 1–9. Picks follow the bindings in System Settings → Keyboard → Keyboard Shortcuts, read from `com.apple.symbolichotkeys`, and a shortcut turned off there isn't offered. A pick is a copy, so a binding changed later in System Settings needs picking again.
- **Record Shortcut…** keeps any other shortcut. It needs at least one of Control, Option or Command, so typing in Omarchy keeps working, capitals included. With Accessibility, the launcher records through an HID event tap: it sees shortcuts that macOS or another app would act on, and keeps them from acting while it records. Without Accessibility, it records only shortcuts that reach its window.
- The launcher passes each shortcut to QEMU in `host-keys` as a keycode with its modifiers, such as `124+ctrl`. The Cocoa tap hands a key down back to macOS only while exactly those modifiers are held; Caps Lock and Fn don't count. The key's repeats and key up follow its key down, so releasing Control first can't leave the arrow held in Omarchy. A key Omarchy already holds stays with Omarchy. The capture swallows Command's own events, so the keys pressed with it can reach the tap without the Command flag; the tap remembers Command from Command's events, so Command shortcuts still match and reach macOS with Command.
- Omarchy never receives a kept shortcut. Keeping Switch Spaces gives up Control–arrow word movement in Omarchy's terminals and text fields.
- Omarchy still sees the modifiers go down and up, since they arrive before the key that completes the shortcut. Only the key itself is kept from Omarchy. For Command–Tab and Command–Shift–Tab, macOS also sees the modifier presses and releases so its app switcher can follow the chord.

## Validation

`make test` checksums the Cocoa patch and compiles the ISO swap helper. The upstream QEMU pin is unchanged. Review
`iso_swap_patch_sha256` in `macos/build-qemu-gpu-runtime.sh` against
`macos/patches/qemu-cocoa-iso-section-grave-swap.patch`. `make runtime`
applies the patch after the existing Cocoa series.
The native focus regression compiles the capture and deactivation methods from
the full-grab patch against controlled application/window state, without
installing a global event tap or generating keyboard events.
