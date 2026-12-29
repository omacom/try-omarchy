# Omarchy on a Mac

Omarchy runs as it does on any computer. Try Omarchy connects it to your Mac in the following ways.

## Keyboard and language

- **Command is Super** whenever the Omarchy window is focused. For shortcuts that macOS would take first, grant Accessibility (**Device Control and Data Access** on macOS 27.0–27.2; **System & App Protection Override** on macOS 27.3 and newer; see [Getting started](getting-started.md#permissions)).
- **The Mac's dedicated keys stay with macOS** by default: brightness, Mission Control, Spotlight, Dictation and Do Not Disturb. Choose **Startup → Keyboard → Configure…** in the launcher to send any of them to Omarchy instead. The same sheet can send the media keys (previous, play/pause, next) to Omarchy while its window is focused. Volume always stays with macOS.
- **Back to the Mac:** press **Control–Option–G** to give the keyboard back to macOS, so Command–Tab and other Mac shortcuts work again, even in full screen. Click in Omarchy or switch back to it to return. Change the shortcut in the same sheet, under **Shortcuts**.
- **Switch Mac apps directly:** under **Shortcuts**, use **Record Shortcut…** to keep Command–Tab and Command–Shift–Tab with macOS while Omarchy has the keyboard.
- **Keep macOS shortcuts,** such as Control–arrow to switch Spaces. In the same sheet, under **Shortcuts**, pick one of macOS's Spaces shortcuts or record your own. Omarchy no longer receives a shortcut you keep.
- **Mac layouts work as printed.** That covers ANSI, ISO and JIS keyboards. On JIS, **かな** and **英数** turn the input method on and off. On a Mac with a Korean, Chinese or Japanese input source, Omarchy's input method follows the Mac's: switching with **Caps Lock** (한/영 on Korean Macs) or 🌐 switches Omarchy too. Hold Caps Lock for capitals. Control–Space stays with Omarchy. This needs the same permission.
- **The language comes from the Mac on first boot:** English, Chinese, Korean or Japanese. Other languages fall back to English. Later, change it inside Omarchy. Omarchy's own menus are in English only.

## Clipboard, audio and camera

- **Copy and paste work in both directions,** for text and images.
- **Audio:** Omarchy's sound controls list the Mac's speakers and microphones, plus **Mac System Default**, which follows whatever the Mac uses. Switching takes effect immediately.
- **Camera:** the Mac's camera appears in Omarchy as **Mac Camera**. Browsers and video call apps can use it like any webcam.

## Display, power and time

- **The notch:** in full screen on a MacBook with a notch, Omarchy uses the whole screen, and its bar sits beside the notch like the macOS menu bar. In Immersive Mode, you can move into this strip and click the bar without clicking first to recapture the pointer. Turn off **Camera notch** in the launcher to keep Omarchy below the notch. While Omarchy is beside the notch, the Mac title bar and its close, minimize and full-screen buttons stay hidden. To leave full screen, press **Control–Option–G** (the default release shortcut) and then **Command–F**. With **Immersive** off, you can also choose **View > Exit Full Screen** from the Mac menu bar.
- **More displays:** turn on **All Displays** in the launcher, and in full screen Omarchy uses every display connected to the Mac, each as its own Hyprland monitor, arranged as in System Settings. Displays are counted when Omarchy starts, so plug one in or out, then restart Omarchy. The first-boot setup and the boot messages show on the Mac's main display, the one with the menu bar in System Settings; until the desktop starts, the other displays say "Display output is not active", QEMU's sign for an output the guest has not turned on yet. macOS's **Displays have separate Spaces** has to be on, which it is by default. If it's off, turning on **All Displays** offers to open **System Settings > Desktop & Dock**, where it's under Mission Control. Log out and back in after changing it. **View > Exit Full Screen** leaves full screen on every display at once. Each display can take its own scale in Omarchy's monitor panel, and the pointer still lands under the Mac's cursor.
- **Trackpad:** pinch to zoom works, and a two-finger swipe goes back or forward in browsers. After a flick, scrolling keeps gliding in apps that support it, as on a Linux laptop.
- **Mouse:** a mouse's Back and Forward side buttons go back and forward in browsers. Hold Shift and turn the wheel to scroll horizontally in apps that support it.
- **Pointer:** with VirGL graphics, the Mac draws the pointer, including after Omarchy locks or leaves the screensaver.
- **Battery:** the Mac's battery and charging state show in Omarchy's bar. Power profiles change nothing, because macOS manages power.
- **Stay Awake:** turning on Omarchy's Stay Awake keeps the Mac's display awake too, until you turn it off, log out or shut Omarchy down.
- **Time:** Omarchy follows the Mac's time zone unless you choose another one. Its clock catches up after the Mac sleeps.
- **Memory:** memory Omarchy isn't using goes back to macOS.

## Different from real hardware

- **No suspend.** Omarchy hides Suspend and Hibernate. When the Mac sleeps, the VM pauses with it.
- **Video decoding and encoding use the CPU** by default, so high-resolution playback can stutter. Turn on **Virtual Machine → Video Acceleration** (Beta) in the launcher to use macOS VideoToolbox for H.264 and HEVC decoding and encoding in apps that use VA-API on the next launch.
- **Omareel uses shared-memory capture** to avoid black screen recordings in the VM.
- **No Vulkan.** Apps that need it, such as Zed and Steam games, install but don't run.
- **Some apps draw without the GPU.** Ghostty and Kitty use software rendering. They work, just with less acceleration.
- **Nested virtualization is off.**
