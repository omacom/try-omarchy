#!/usr/bin/env python3
"""Contract tests for the try-omarchy guest package (guest/package)."""

import base64
import configparser
import importlib.machinery
import importlib.util
import json
import os
from pathlib import Path
import re
import select
import shutil
import stat
import subprocess
import tempfile
import unittest
from unittest import mock

PACKAGE = Path(__file__).resolve().parents[1] / "try-omarchy"
FILES = PACKAGE / "files"
LIB = FILES / "usr/lib/try-omarchy"
REPO = PACKAGE.parents[2]


def run(script, *args, env=None, check=True):
    return subprocess.run(["/bin/bash", str(script), *args], env={**os.environ, **(env or {})},
                          capture_output=True, text=True, check=check)


class PackageLayout(unittest.TestCase):
    def test_nothing_under_usr_local_and_no_kernel_command_line(self):
        for path in FILES.rglob("*"):
            relative = path.relative_to(FILES).as_posix()
            self.assertFalse(relative.startswith("usr/local"), relative)
            if path.is_file():
                text = path.read_text(errors="ignore")
                # Only the XDG default search path, kept when prepending to it.
                text = text.replace("${XDG_DATA_DIRS:-/usr/local/share:/usr/share}", "")
                self.assertNotIn("/usr/local/", text, relative)
                # The guest's own boot entry names a booted snapshot; host settings never travel there.
                if relative != "usr/lib/try-omarchy/snapshot-boot":
                    self.assertNotIn("/proc/cmdline", text, relative)

    def test_only_owned_paths(self):
        # The package never ships into Omarchy's trees or the user skeleton,
        # which omarchy and omarchy-settings own.
        for path in FILES.rglob("*"):
            relative = path.relative_to(FILES).as_posix()
            for forbidden in ("usr/share/omarchy/", "etc/skel/", "usr/share/omarchy-platform/"):
                self.assertFalse(relative.startswith(forbidden), relative)

    def test_session_draws_through_aquamarines_legacy_drm_interface(self):
        # Atomic page flips stall on virtio-gpu and leave the desktop black (#429).
        environment = (FILES / "usr/lib/environment.d/90-try-omarchy.conf").read_text()
        self.assertIn("\nAQ_NO_ATOMIC=1\n", environment)

    def test_network_sysctl_enables_socket_busy_read_without_busy_poll(self):
        network_sysctl = FILES / "usr/lib/sysctl.d/10-try-omarchy-network.conf"
        self.assertTrue(network_sysctl.is_file())
        sysctl_conf = network_sysctl.read_text()
        self.assertEqual(sysctl_conf.strip(), "net.core.busy_read = 100")
        self.assertNotIn("busy_poll", sysctl_conf)

        with tempfile.TemporaryDirectory() as directory:
            tmp = Path(directory)
            log = tmp / "sysctl.log"
            fake_sysctl = tmp / "systemd-sysctl"
            fake_sysctl.write_text('#!/bin/bash\nprintf \'%s\\n\' "$*" >>"$SYSCTL_LOG"\n')
            fake_sysctl.chmod(0o755)
            fake_systemctl = tmp / "systemctl"
            fake_systemctl.write_text("#!/bin/bash\nexit 0\n")
            fake_systemctl.chmod(0o755)
            vercmp = tmp / "vercmp"
            vercmp.write_text('#!/usr/bin/python3\nimport re, sys\n'
                              'a, b = (tuple(map(int, re.split(r"[.-]", v))) for v in sys.argv[1:3])\n'
                              'print((a > b) - (a < b))\n')
            vercmp.chmod(0o755)
            env = {
                **os.environ,
                "PATH": f"{tmp}:{os.environ['PATH']}",
                "SYSCTL_LOG": str(log),
                "TRY_OMARCHY_SYSTEMD_SYSCTL": str(fake_sysctl),
            }
            subprocess.run(["/bin/bash", "-c", 'source "$1"; post_upgrade 0.1.0-61 0.1.0-60', "bash",
                            str(PACKAGE / "try-omarchy.install")], check=True, capture_output=True, env=env)
            self.assertEqual(log.read_text().splitlines(), ["--prefix=net.core.busy_read"])

            log.write_text("")
            subprocess.run(["/bin/bash", "-c", 'source "$1"; post_upgrade 0.1.0-62 0.1.0-61', "bash",
                            str(PACKAGE / "try-omarchy.install")], check=True, capture_output=True, env=env)
            self.assertEqual(log.read_text().splitlines(), [])

    def test_pinch_touchpad_alone_skips_libinput_jump_detection(self):
        quirks = (FILES / "usr/share/libinput/90-try-omarchy.quirks").read_text()
        sections = [line for line in quirks.splitlines() if line.startswith("[")]
        self.assertEqual(sections, ["[Try Omarchy Virtio Pinch Touchpad]"])
        self.assertIn("\nMatchName=QEMU Virtio Pinch Touchpad\n", quirks)
        self.assertIn("\nModelLenovoX1Gen6Touchpad=1\n", quirks)

    def test_platform_root_holds_only_the_camera_cutouts_link(self):
        # Generic aarch64 registers no platform package; the one file the VM
        # adds to Omarchy's platform root points at this boot's cutouts.
        lines = [line.strip() for line in (PACKAGE / "PKGBUILD").read_text().splitlines()
                 if "omarchy-platform" in line and not line.strip().startswith("#")]
        self.assertEqual(lines, [
            'install -d "$pkgdir/usr/share/omarchy-platform"',
            'ln -s /run/try-omarchy/display-cutouts.json "$pkgdir/usr/share/omarchy-platform/display-cutouts.json"',
        ])
        self.assertIn("/run/try-omarchy/display-cutouts.json", (LIB / "host-config").read_text())

    def test_export_runs_without_a_password_but_takes_no_arguments(self):
        rule = (FILES / "etc/sudoers.d/try-omarchy-export").read_text().splitlines()[-1]
        self.assertEqual(rule, '%wheel ALL=(root) NOPASSWD: /usr/lib/try-omarchy/export-home ""')
        self.assertIn('$sudo "$helper" ||', (FILES / "usr/bin/try-omarchy-export-home").read_text())

    def test_exporter_and_age_are_pinned(self):
        recipe = (PACKAGE / "PKGBUILD").read_text()
        self.assertRegex(recipe, r"_migration_commit=[0-9a-f]{40}\n")
        self.assertRegex(recipe, r"_age_sha256=[0-9a-f]{64}\n")
        sums = re.search(r"sha256sums=\(([^)]*)\)", recipe).group(1).split()
        self.assertEqual(len(sums), len(re.search(r"source=\(([^)]*)\)", recipe).group(1).split()))
        self.assertTrue(all(re.fullmatch(r"'[0-9a-f]{64}'", value) for value in sums), sums)
        self.assertIn('sha256sum -c --quiet -', recipe)

    def test_executables(self):
        for directory in ("usr/bin", "usr/lib/try-omarchy", "usr/lib/try-omarchy/shims", "usr/lib/try-omarchy/bin"):
            for path in (FILES / directory).iterdir():
                if path.suffix in ("", ".py") and path.is_file():
                    self.assertTrue(path.stat().st_mode & stat.S_IXUSR, path)

    def test_presets_name_shipped_units(self):
        for preset, unit_dir in (("system-preset/80-try-omarchy.preset", "system"),
                                 ("user-preset/80-try-omarchy.preset", "user")):
            for line in (FILES / "usr/lib/systemd" / preset).read_text().splitlines():
                verb, unit = line.split()
                self.assertEqual(verb, "enable")
                self.assertTrue((FILES / "usr/lib/systemd" / unit_dir / unit).is_file(), unit)

    def test_install_script_lists_every_preset_unit(self):
        install = (PACKAGE / "try-omarchy.install").read_text()
        for preset in ("system-preset", "user-preset"):
            for line in (FILES / "usr/lib/systemd" / preset / "80-try-omarchy.preset").read_text().splitlines():
                self.assertIn(line.split()[1], install)

    def test_units_reference_existing_programs(self):
        for unit in (FILES / "usr/lib/systemd").rglob("*"):
            if not unit.is_file():
                continue
            for match in re.finditer(r"^Exec\w*=-?(/\S+)", unit.read_text(), re.M):
                program = match.group(1)
                # Other packages' programs: coreutils, python, rtkit (a drop-in).
                if program.startswith(("/usr/bin/rm", "/usr/bin/python3", "/usr/lib/rtkit-daemon", "/usr/bin/modprobe")):
                    continue
                self.assertTrue((FILES / program.lstrip("/")).is_file(), f"{unit.name}: {program}")


class ClipboardWatcher(unittest.TestCase):
    def test_draining_consumes_the_input_and_keeps_the_same_limit(self):
        bridge = load(FILES / "usr/bin/omarchy-native-clipboard-bridge", "clipboard_bridge")
        payload = b"x" * (65536 + 1)
        with tempfile.TemporaryFile() as source:
            source.write(payload)
            for discard in (False, True):
                with self.subTest(discard=discard):
                    source.seek(0)
                    result = bridge.read_bounded(source.fileno(), len(payload), 5, discard=discard)
                    self.assertEqual(result, b"" if discard else payload)
                    self.assertEqual(source.tell(), len(payload))
                    source.seek(0)
                    self.assertIsNone(bridge.read_bounded(source.fileno(), len(payload) - 1, 5, discard=discard))


class GraphicalBridges(unittest.TestCase):
    def test_desktop_bridges_start_and_stop_with_the_graphical_session(self):
        for bridge in ("audio", "camera", "clipboard"):
            unit = configparser.ConfigParser(interpolation=None, strict=False)
            unit.read(FILES / f"usr/lib/systemd/user/omarchy-native-{bridge}-bridge.service")
            self.assertIn("graphical-session.target", unit["Unit"]["PartOf"].split())
            self.assertIn("graphical-session.target", unit["Unit"]["After"].split())
            self.assertEqual(unit["Install"]["WantedBy"], "graphical-session.target")

    def test_upgrade_moves_enabled_bridges_and_keeps_disabled_or_masked_choices(self):
        with tempfile.TemporaryDirectory() as directory:
            tmp = Path(directory)
            log = tmp / "calls"
            systemctl = tmp / "systemctl"
            systemctl.write_text('''#!/bin/bash
printf '%s\\n' "$*" >>"$TEST_LOG"
if [[ $1 == --global && $2 == is-enabled ]]; then
  case $3 in
    *audio*) echo "$AUDIO_STATE" ;;
    *camera*) echo "$CAMERA_STATE" ;;
  esac
fi
''')
            systemctl.chmod(0o755)
            # pacman's vercmp, for release numbers like 0.1.0-13.
            vercmp = tmp / "vercmp"
            vercmp.write_text('#!/usr/bin/python3\nimport re, sys\n'
                              'a, b = (tuple(map(int, re.split(r"[.-]", v))) for v in sys.argv[1:3])\n'
                              'print((a > b) - (a < b))\n')
            vercmp.chmod(0o755)
            for audio, camera, old in (("enabled", "disabled", "0.1.0-12"), ("masked", "enabled", "0.1.0-13"),
                                       ("enabled", "enabled", "0.1.0-48"), ("enabled", "enabled", "0.1.0-49")):
                log.write_text("")
                # pacman passes the new and the old version.
                result = subprocess.run(["/bin/bash", "-c", 'source "$1"; post_upgrade 0.1.0-51 "$2"', "bash",
                                         str(PACKAGE / "try-omarchy.install"), old], check=True,
                                        capture_output=True, text=True, env={
                    **os.environ, "PATH": f"{tmp}:{os.environ['PATH']}", "TEST_LOG": str(log),
                    "AUDIO_STATE": audio, "CAMERA_STATE": camera,
                })
                self.assertEqual(result.stderr, "")
                # NTP is enabled once, on the upgrade that brings it.
                ntp = [line for line in log.read_text().splitlines() if "timesyncd" in line]
                self.assertEqual(ntp, ["enable --now systemd-timesyncd.service"] if old == "0.1.0-12" else [])
                # Stay Awake is enabled once, on the upgrade that brings it.
                stay_awake = [line for line in log.read_text().splitlines() if "stay-awake" in line]
                self.assertEqual(stay_awake, [] if old == "0.1.0-49" else ["--global preset try-omarchy-stay-awake.service"])
                migrated = [line for line in log.read_text().splitlines() if "reenable" in line]
                expected = [f"--global reenable omarchy-native-{bridge}-bridge.service"
                            for bridge, state in (("audio", audio), ("camera", camera))
                            if state == "enabled"]
                self.assertEqual(migrated, expected)


class HostConfig(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp())
        self.credentials = self.tmp / "credentials"
        self.credentials.mkdir()
        self.output = self.tmp / "run/try-omarchy/cmdline"
        self.cutouts = self.tmp / "run/try-omarchy/display-cutouts.json"
        self.env = {"CREDENTIALS_DIRECTORY": str(self.credentials), "TRY_OMARCHY_HOST_CONFIG_OUTPUT": str(self.output),
                    "TRY_OMARCHY_DISPLAY_CUTOUTS_OUTPUT": str(self.cutouts)}

    def test_publishes_tokens(self):
        (self.credentials / "tryomarchy.host").write_text("omarchy.qemu_virgl=1 tryomarchy.keyboard=jis\n")
        run(LIB / "host-config", env=self.env)
        self.assertEqual(self.output.read_text(), "omarchy.qemu_virgl=1 tryomarchy.keyboard=jis\n")
        self.assertEqual(stat.S_IMODE(self.output.stat().st_mode), 0o644)

    def test_without_credential_writes_nothing(self):
        run(LIB / "host-config", env=self.env)
        self.assertFalse(self.output.exists())
        self.assertFalse(self.cutouts.exists())

    def test_describes_the_macs_camera_housing_to_omarchy(self):
        (self.credentials / "tryomarchy.host").write_text(
            "omarchy.qemu_virgl=1 tryomarchy.display_cutouts=3024x1964:64,2048x1330:44 tryomarchy.keyboard=ansi\n")
        run(LIB / "host-config", env=self.env)
        # The schema Omarchy's bar parses (BarModel.parseCutouts): QEMU's
        # first output, every panel mode with the housing in physical pixels.
        self.assertEqual(json.loads(self.cutouts.read_text()), {"panels": [
            {"connector": "Virtual-1", "width": 3024, "height": 1964, "top": 64},
            {"connector": "Virtual-1", "width": 2048, "height": 1330, "top": 44},
        ]})
        self.assertEqual(stat.S_IMODE(self.cutouts.stat().st_mode), 0o644)

    def test_no_housing_or_a_malformed_one_describes_none(self):
        self.cutouts.parent.mkdir(parents=True)
        for value in ("tryomarchy.keyboard=ansi",
                      "tryomarchy.display_cutouts=3024x1964:64,",
                      "tryomarchy.display_cutouts=3024x1964:0",
                      'tryomarchy.display_cutouts=3024x1964:64"}]',
                      "tryomarchy.display_cutouts=3024x1964"):
            self.cutouts.write_text("stale\n")
            (self.credentials / "tryomarchy.host").write_text(value + "\n")
            run(LIB / "host-config", env=self.env)
            self.assertFalse(self.cutouts.exists(), value)
            self.assertEqual(self.output.read_text(), value + "\n")

    def test_rejects_control_characters_and_oversize(self):
        (self.credentials / "tryomarchy.host").write_bytes(b"a\x1bb")
        self.assertNotEqual(run(LIB / "host-config", env=self.env, check=False).returncode, 0)
        (self.credentials / "tryomarchy.host").write_text("x" * 20000)
        self.assertNotEqual(run(LIB / "host-config", env=self.env, check=False).returncode, 0)
        self.assertFalse(self.output.exists())

    def test_publishes_the_macs_display_arrangement(self):
        layout = self.tmp / "run/try-omarchy/display-layout"
        (self.credentials / "tryomarchy.host").write_text(
            "omarchy.qemu_virgl=1 tryomarchy.display_layout=Virtual-1:0x458,Virtual-2:1512x0\n")
        run(LIB / "host-config", env={**self.env, "TRY_OMARCHY_DISPLAY_LAYOUT_OUTPUT": str(layout)})
        self.assertEqual(layout.read_text(), "Virtual-1 0x458\nVirtual-2 1512x0\n")
        self.assertEqual(stat.S_IMODE(layout.stat().st_mode), 0o644)

    def test_one_display_or_a_malformed_arrangement_publishes_none(self):
        layout = self.tmp / "run/try-omarchy/display-layout"
        layout.parent.mkdir(parents=True)
        for value in ("tryomarchy.keyboard=ansi",
                      "tryomarchy.display_layout=Virtual-1:0x0,",
                      "tryomarchy.display_layout=Virtual-1:0x0,HDMI-A-1:1512x0",
                      "tryomarchy.display_layout=Virtual-1:-10x0",
                      'tryomarchy.display_layout=Virtual-1:0x0"}'):
            layout.write_text("stale\n")
            (self.credentials / "tryomarchy.host").write_text(value + "\n")
            run(LIB / "host-config", env={**self.env, "TRY_OMARCHY_DISPLAY_LAYOUT_OUTPUT": str(layout)})
            self.assertFalse(layout.exists(), value)

    def test_the_camera_housing_names_the_built_in_panels_output(self):
        # The Mac's main display is the first output; the panel is whichever
        # the app names, and without a name it is the only output.
        for tokens, connector in (("tryomarchy.display_layout=Virtual-1:0x0,Virtual-2:248x1440 "
                                   "tryomarchy.display_panel=Virtual-2", "Virtual-2"),
                                  ("tryomarchy.display_panel=Virtual-1", "Virtual-1"),
                                  ("", "Virtual-1"),
                                  ("tryomarchy.display_panel=HDMI-A-1", "Virtual-1"),
                                  ('tryomarchy.display_panel=Virtual-2"}', "Virtual-1")):
            (self.credentials / "tryomarchy.host").write_text(
                f"{tokens} tryomarchy.display_cutouts=3024x1964:64\n")
            run(LIB / "host-config", env={**self.env, "TRY_OMARCHY_DISPLAY_LAYOUT_OUTPUT": str(self.tmp / "layout")})
            self.assertEqual(json.loads(self.cutouts.read_text())["panels"][0]["connector"], connector, tokens)


class NotchRefresh(unittest.TestCase):
    """notch-refresh nudges Quickshell only when the cutout's answer can change."""

    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp())
        self.cutouts = self.tmp / "display-cutouts.json"
        self.log = self.tmp / "hyprctl.log"
        shims = self.tmp / "bin"
        shims.mkdir()
        (shims / "hyprctl").write_text('#!/bin/bash\necho "$*" >>"$HYPRCTL_LOG"\n')
        (shims / "hyprctl").chmod(0o755)
        self.env = {"PATH": f"{shims}:{os.environ['PATH']}", "HYPRCTL_LOG": str(self.log),
                    "TRY_OMARCHY_DISPLAY_CUTOUTS": str(self.cutouts),
                    "TRY_OMARCHY_NOTCH_STATE": str(self.tmp / "state/notch-mode")}

    def nudges(self, mode, *output):
        before = self.log.read_text().count("create") if self.log.exists() else 0
        run(LIB / "notch-refresh", mode, *output, env=self.env)
        return self.log.read_text().count("create") - before if self.log.exists() else 0

    def test_only_entering_leaving_or_changing_a_notch_mode_nudges(self):
        (self.credentials_dir() / "tryomarchy.host").write_text(
            "tryomarchy.display_cutouts=3600x2338:77,3024x1964:64\n")
        run(LIB / "host-config", env={"CREDENTIALS_DIRECTORY": str(self.credentials_dir()),
                                     "TRY_OMARCHY_HOST_CONFIG_OUTPUT": str(self.tmp / "cmdline"),
                                     "TRY_OMARCHY_DISPLAY_CUTOUTS_OUTPUT": str(self.cutouts)})
        self.assertEqual(self.nudges("1940x1260"), 0)   # a window at first
        self.assertEqual(self.nudges("3024x1964"), 1)   # full screen covers the notch
        self.assertEqual(self.nudges("3024x1964"), 0)   # nothing changed
        self.assertEqual(self.nudges("3600x2338"), 1)   # another resolution
        self.assertEqual(self.nudges("1940x1260"), 1)   # back to a window
        self.assertEqual(self.nudges("1800x1100"), 0)   # a window resized
        self.assertEqual(self.log.read_text().splitlines()[-2:],
                         ["output create headless TRYOMARCHY-REFRESH", "output remove TRYOMARCHY-REFRESH"])

    def test_a_mac_without_a_notch_or_a_bad_mode_does_nothing(self):
        self.assertEqual(self.nudges("3024x1964"), 0)
        for args in (("3024x1964;reboot",), ("3024x1964", "Virtual-1;reboot")):
            result = run(LIB / "notch-refresh", *args, env=self.env, check=False)
            self.assertEqual(result.returncode, 2)
        self.assertFalse(self.log.exists())

    def test_only_the_panel_with_the_housing_nudges(self):
        # An external display can show one of the panel's modes too, and its
        # own modes must not read as the panel leaving the housing.
        (self.credentials_dir() / "tryomarchy.host").write_text(
            "tryomarchy.display_layout=Virtual-1:0x0,Virtual-2:248x1440 tryomarchy.display_panel=Virtual-2 "
            "tryomarchy.display_cutouts=3024x1964:64\n")
        run(LIB / "host-config", env={"CREDENTIALS_DIRECTORY": str(self.credentials_dir()),
                                     "TRY_OMARCHY_HOST_CONFIG_OUTPUT": str(self.tmp / "cmdline"),
                                     "TRY_OMARCHY_DISPLAY_LAYOUT_OUTPUT": str(self.tmp / "layout"),
                                     "TRY_OMARCHY_DISPLAY_CUTOUTS_OUTPUT": str(self.cutouts)})
        self.assertEqual(self.nudges("3024x1964", "Virtual-2"), 1)   # the panel covers the notch
        self.assertEqual(self.nudges("3024x1964", "Virtual-1"), 0)   # the external at the same mode
        self.assertEqual(self.nudges("2560x1440", "Virtual-1"), 0)
        self.assertEqual(self.nudges("3024x1964", "Virtual-2"), 0)   # still there
        self.assertEqual(self.nudges("1940x1260", "Virtual-2"), 1)   # back to a window

    def test_display_sync_passes_each_applied_mode(self):
        sync = (FILES / "usr/bin/omarchy-native-display-sync").read_text()
        self.assertIn('"$notch_refresh" "${width}x$height" "$output" || true', sync)
        # Only after Hyprland accepted the mode.
        self.assertLess(sync.index('elif [[ $response != ok ]]'), sync.index('"$notch_refresh"'))

    def credentials_dir(self):
        path = self.tmp / "credentials"
        path.mkdir(exist_ok=True)
        return path


def holds_inherited_pipe(command, env, hyprctl):
    """Whether command still holds the write end of a pipe it inherited while
    hyprctl answers it, as Hyprland's children inherit the io.popen pipes of
    its Lua configuration. A reload waits for such a pipe's reader to end.
    A command that ends without asking hyprctl, or fails, proves nothing."""
    called = hyprctl.with_name("hyprctl-called")
    hyprctl.write_text(f'#!/bin/bash\ntouch "{called}"\nsleep 3\n' + hyprctl.read_text().split("\n", 1)[1])
    read_end, write_end = os.pipe()
    os.dup2(write_end, 66)
    os.close(write_end)
    process = subprocess.Popen(command, env={**os.environ, **env}, pass_fds=(66,),
                               stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)
    os.close(66)
    try:
        ended, _, _ = select.select([read_end], [], [], 1.5)
    finally:
        _, errors = process.communicate(timeout=30)
        os.close(read_end)
    if process.returncode != 0 or not called.exists():
        raise AssertionError(f"{command[-2:]} exited {process.returncode} "
                             f"{'after' if called.exists() else 'before'} asking hyprctl: {errors.decode()}")
    return not ended


def edid(width, height, physical_mm):
    """A base EDID block whose one detailed timing is WIDTHxHEIGHT@60 on a
    panel of PHYSICAL_MM (width, height), the legacy form the helper reads."""
    hblank, hfront, hsync, vblank, vfront, vsync = 280, 88, 44, 45, 4, 5
    clock = (width + hblank) * (height + vblank) * 60 // 10_000
    timing = bytes([
        clock & 0xFF, clock >> 8,
        width & 0xFF, hblank & 0xFF, (width >> 8) << 4 | hblank >> 8,
        height & 0xFF, vblank & 0xFF, (height >> 8) << 4 | vblank >> 8,
        hfront & 0xFF, hsync & 0xFF, (vfront & 0xF) << 4 | vsync & 0xF,
        (hfront >> 8) << 6 | (hsync >> 8) << 4 | (vfront >> 4) << 2 | vsync >> 4,
        physical_mm[0] & 0xFF, physical_mm[1] & 0xFF, (physical_mm[0] >> 8) << 4 | physical_mm[1] >> 8,
        0, 0, 0x1E,  # digital separate sync, +hsync +vsync, progressive
    ])
    block = bytearray(128)
    block[:8] = b"\x00\xff\xff\xff\xff\xff\xff\x00"
    block[18] = 1   # EDID 1.4
    block[54:72] = timing
    block[127] = (-sum(block)) % 256
    return bytes(block)


def modeline(width, height):
    hblank, hfront, hsync, vblank, vfront, vsync = 280, 88, 44, 45, 4, 5
    clock_mhz = ((width + hblank) * (height + vblank) * 60 + 500_000) // 1_000_000
    return (f"modeline {clock_mhz} {width} {width + hfront} {width + hfront + hsync} {width + hblank} "
            f"{height} {height + vfront} {height + vfront + vsync} {height + vblank} +hsync +vsync")


class DisplaySync(unittest.TestCase):
    """omarchy-native-display-sync gives each connected output its own rule,
    placed as the Mac arranges its displays."""

    PANEL = (3024, 1964, (300, 195))      # Retina density, scale 2
    EXTERNAL = (2560, 1440, (597, 336))   # 27", scale 1

    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp())
        self.drm = self.tmp / "drm"
        self.monitors = self.tmp / "monitors.lua"
        self.layout = self.tmp / "display-layout"
        self.log = self.tmp / "log"
        shims = self.tmp / "bin"
        shims.mkdir()
        (shims / "hyprctl").write_text('#!/bin/bash\necho "hyprctl $*" >>"$SYNC_LOG"\necho ok\n')
        (shims / "notch-refresh").write_text('#!/bin/bash\necho "notch-refresh $*" >>"$SYNC_LOG"\n')
        # Omarchy tells identical monitors apart by connector order.
        (shims / "omarchy-hyprland-monitor-identity").write_text(
            '#!/bin/bash\n[[ $1 == Virtual-1 ]] && echo "Red Hat Inc. QEMU Monitor" '
            '|| echo "Red Hat Inc. QEMU Monitor #${1#Virtual-}"\n')
        for shim in shims.iterdir():
            shim.chmod(0o755)
        self.env = {"PATH": f"{shims}:{os.environ['PATH']}", "SYNC_LOG": str(self.log),
                    "OMARCHY_DISPLAY_SYNC_DRM_ROOT": str(self.drm),
                    "OMARCHY_DISPLAY_SYNC_MONITOR_CONFIG": str(self.monitors),
                    "OMARCHY_DISPLAY_SYNC_NOTCH_REFRESH": str(shims / "notch-refresh"),
                    "OMARCHY_DISPLAY_SYNC_LAYOUT": str(self.layout),
                    "OMARCHY_DISPLAY_SYNC_PANEL_SETTINGS": str(self.tmp / "settings"),
                    "OMARCHY_DISPLAY_SYNC_LOCK": str(self.tmp / "lock")}
        self.monitors.write_text(
            'local omarchy_monitor_scale = "auto"\n'
            'hl.monitor({ output = "", mode = "preferred", position = "auto", scale = omarchy_monitor_scale })\n'
            '-- hl.monitor({ output = "Virtual-2", mode = "2560x1440@144", position = "0x0", scale = 1 })\n')

    def connect(self, output, display, status="connected"):
        connector = self.drm / f"card0-{output}"
        connector.mkdir(parents=True)
        (connector / "status").write_text(status + "\n")
        (connector / "edid").write_bytes(edid(*display))

    def sync(self):
        run(FILES / "usr/bin/omarchy-native-display-sync", "--once", env=self.env)
        return self.log.read_text().splitlines() if self.log.exists() else []

    def test_places_each_output_as_the_mac_arranges_them(self):
        self.connect("Virtual-1", self.PANEL)
        self.connect("Virtual-2", self.EXTERNAL)
        self.layout.write_text("Virtual-1 0x458\nVirtual-2 1512x0\n")
        self.assertEqual(self.sync(), [
            f'hyprctl eval hl.monitor({{ output = "Virtual-1", mode = "{modeline(3024, 1964)}", '
            'position = "0x458", scale = "2" })',
            "notch-refresh 3024x1964 Virtual-1",
            f'hyprctl eval hl.monitor({{ output = "Virtual-2", mode = "{modeline(2560, 1440)}", '
            'position = "1512x0", scale = "1" })',
            "notch-refresh 2560x1440 Virtual-2",
        ])

    def test_one_display_or_no_arrangement_leaves_placement_to_hyprland(self):
        self.connect("Virtual-1", self.PANEL)
        self.connect("Virtual-2", self.EXTERNAL, status="disconnected")
        rules = [line for line in self.sync() if line.startswith("hyprctl")]
        self.assertEqual(len(rules), 1)
        self.assertIn('output = "Virtual-1"', rules[0])
        self.assertIn('position = "auto"', rules[0])

    def test_holds_no_pipe_hyprland_passed_on(self):
        self.connect("Virtual-1", self.PANEL)
        self.assertFalse(holds_inherited_pipe(
            ["/bin/bash", str(FILES / "usr/bin/omarchy-native-display-sync"), "--once"],
            self.env, self.tmp / "bin/hyprctl"))

    def test_an_output_the_user_configured_is_theirs(self):
        self.connect("Virtual-1", self.PANEL)
        self.connect("Virtual-2", self.EXTERNAL)
        self.layout.write_text("Virtual-1 0x458\nVirtual-2 1512x0\n")
        # The commented example in setUp names Virtual-2 and does not count.
        self.monitors.write_text(self.monitors.read_text()
                                 + 'hl.monitor({ output = "Virtual-2", mode = "preferred", position = "auto", scale = 1 })\n')
        rules = [line for line in self.sync() if line.startswith("hyprctl")]
        self.assertEqual(len(rules), 1)
        self.assertIn('output = "Virtual-1"', rules[0])

    def test_a_rule_in_a_block_comment_does_not_count(self):
        self.connect("Virtual-1", self.PANEL)
        self.connect("Virtual-2", self.EXTERNAL)
        self.layout.write_text("Virtual-1 0x458\nVirtual-2 1512x0\n")
        self.monitors.write_text(self.monitors.read_text()
                                 + "--[[\nhl.monitor({ output = \"Virtual-2\", mode = \"preferred\" })\n]]\n"
                                   "--[==[ hl.monitor({ output = \"Virtual-1\" }) ]==]\n")
        rules = [line for line in self.sync() if line.startswith("hyprctl")]
        self.assertEqual(len(rules), 2)

    def test_a_rule_after_a_block_comment_counts(self):
        self.connect("Virtual-1", self.PANEL)
        self.connect("Virtual-2", self.EXTERNAL)
        self.layout.write_text("Virtual-1 0x458\nVirtual-2 1512x0\n")
        self.monitors.write_text(self.monitors.read_text()
                                 + "--[[ an example ]] hl.monitor({ output = \"Virtual-2\", mode = \"preferred\" })\n")
        rules = [line for line in self.sync() if line.startswith("hyprctl")]
        self.assertEqual(len(rules), 1)
        self.assertIn('output = "Virtual-1"', rules[0])

    def test_a_user_rule_counts_however_it_is_laid_out(self):
        self.connect("Virtual-1", self.PANEL)
        self.connect("Virtual-2", self.EXTERNAL)
        self.layout.write_text("Virtual-1 0x458\nVirtual-2 1512x0\n")
        self.monitors.write_text(self.monitors.read_text()
                                 + "hl.monitor (\n  {\n    output = 'Virtual-2', -- the big one\n"
                                   "    mode = 'preferred',\n  }\n)\n")
        rules = [line for line in self.sync() if line.startswith("hyprctl")]
        self.assertEqual(len(rules), 1)
        self.assertIn('output = "Virtual-1"', rules[0])

    def test_a_chosen_scale_leaves_placement_to_hyprland(self):
        # Logical sizes no longer match the Mac's points, so its arrangement
        # would leave gaps or overlaps.
        self.connect("Virtual-1", self.PANEL)
        self.connect("Virtual-2", self.EXTERNAL)
        self.layout.write_text("Virtual-1 0x458\nVirtual-2 1512x0\n")
        self.monitors.write_text(self.monitors.read_text().replace('"auto"', "1.5"))
        rules = [line for line in self.sync() if line.startswith("hyprctl")]
        self.assertEqual(len(rules), 2)
        self.assertIn('position = "auto", scale = "1.333333"', rules[0])
        self.assertIn('position = "auto", scale = "1.6"', rules[1])

    def test_a_chosen_scale_equal_to_the_displays_own_keeps_the_macs_arrangement(self):
        # Omarchy can save a scale without a position. At the display's own
        # scale the logical sizes still match the Mac's points, and the
        # pointer maps through the Mac's arrangement.
        self.connect("Virtual-1", self.PANEL)
        self.connect("Virtual-2", self.EXTERNAL)
        self.layout.write_text("Virtual-1 0x458\nVirtual-2 1512x0\n")
        self.save_panel_settings("\t\t2\t\tRed Hat Inc. QEMU Monitor")
        rules = [line for line in self.sync() if line.startswith("hyprctl")]
        self.assertIn('position = "0x458", scale = "2"', rules[0])
        self.assertIn('position = "1512x0", scale = "1"', rules[1])

    def save_panel_settings(self, *lines):
        (self.tmp / "settings").write_text("".join(line + "\n" for line in lines))

    def test_the_monitor_panel_keeps_its_scale_and_place(self):
        # A resync after a reload or a window resize must not undo a choice
        # made in Omarchy's monitor panel. Lines without the transform are
        # from older Omarchy.
        self.connect("Virtual-1", self.PANEL)
        self.connect("Virtual-2", self.EXTERNAL)
        self.layout.write_text("Virtual-1 0x458\nVirtual-2 1512x0\n")
        self.save_panel_settings("\t0x720\t1.333333\t\tRed Hat Inc. QEMU Monitor",
                                 "\t0x0\t1.25\tRed Hat Inc. QEMU Monitor #2")
        rules = [line for line in self.sync() if line.startswith("hyprctl")]
        self.assertEqual(len(rules), 2)
        self.assertIn('position = "0x720", scale = "1.333333"', rules[0])
        self.assertIn('position = "0x0", scale = "1.25"', rules[1])

    def test_a_panel_scale_snaps_to_one_the_window_can_take(self):
        # The window can change size after the panel saved its scale, or the
        # Mac's displays can come in another order. 1.6 doesn't divide
        # 3024x1964 into whole logical pixels; 4/3 is the nearest scale that does.
        self.connect("Virtual-1", self.PANEL)
        self.save_panel_settings("\t0x0\t1.6\t\tRed Hat Inc. QEMU Monitor")
        rules = [line for line in self.sync() if line.startswith("hyprctl")]
        self.assertIn('scale = "1.333333"', rules[0])

    def test_a_monitor_without_a_panel_setting_keeps_the_macs_arrangement(self):
        self.connect("Virtual-1", self.PANEL)
        self.connect("Virtual-2", self.EXTERNAL)
        self.layout.write_text("Virtual-1 0x458\nVirtual-2 1512x0\n")
        self.save_panel_settings("\t\t2\t\tDell Inc. DELL U2723QE")
        rules = [line for line in self.sync() if line.startswith("hyprctl")]
        self.assertIn('position = "0x458", scale = "2"', rules[0])
        self.assertIn('position = "1512x0", scale = "1"', rules[1])

    def test_panel_settings_turned_off_in_monitors_lua_are_ignored(self):
        self.connect("Virtual-1", self.PANEL)
        self.save_panel_settings("\t0x0\t1\t\tRed Hat Inc. QEMU Monitor")
        self.monitors.write_text(self.monitors.read_text() + "omarchy_monitor_panel_settings = false\n")
        rules = [line for line in self.sync() if line.startswith("hyprctl")]
        self.assertIn('scale = "2"', rules[0])


class DisplayReport(unittest.TestCase):
    """display-report tells the Mac where each output really is, so its
    pointer lands right whatever scale each display takes."""

    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp())
        self.port = self.tmp / "port"
        self.port.write_text("")
        self.monitors = self.tmp / "monitors.json"
        shims = self.tmp / "bin"
        shims.mkdir()
        hyprctl = shims / "hyprctl"
        hyprctl.write_text(f'#!/bin/bash\n[[ "$*" == "monitors -j" ]] && cat "{self.monitors}"\n')
        hyprctl.chmod(0o755)
        self.env = {**os.environ, "PATH": f"{shims}:{os.environ['PATH']}",
                    "TRY_OMARCHY_DISPLAY_PORT": str(self.port), "XDG_RUNTIME_DIR": str(self.tmp)}

    def report(self, monitors):
        self.monitors.write_text(json.dumps(monitors))
        self.port.write_text("")
        subprocess.run(["python3", str(LIB / "display-report")], env=self.env, check=True)
        sent = self.port.read_text()
        return json.loads(sent) if sent else None

    @staticmethod
    def monitor(name, x, y, width, height, scale, **extra):
        return {"name": name, "x": x, "y": y, "width": width, "height": height, "scale": scale,
                "transform": 0, "disabled": False, "mirrorOf": "none", **extra}

    def test_reports_each_outputs_place_and_logical_size(self):
        self.assertEqual(self.report([
            self.monitor("Virtual-1", 512, 1440, 3024, 1964, 1.6),
            self.monitor("Virtual-2", 0, 0, 5120, 2880, 2),
        ]), {"outputs": [
            {"name": "Virtual-1", "x": 512, "y": 1440, "width": 1890.0, "height": 1227.5},
            {"name": "Virtual-2", "x": 0, "y": 0, "width": 2560.0, "height": 1440.0},
        ]})

    def test_a_quarter_turn_swaps_the_size_and_mirrors_take_no_place(self):
        self.assertEqual(self.report([
            self.monitor("Virtual-1", 0, 0, 1920, 1080, 1, transform=1),
            self.monitor("Virtual-2", 0, 0, 1920, 1080, 1, mirrorOf="Virtual-1"),
        ]), {"outputs": [{"name": "Virtual-1", "x": 0, "y": 0, "width": 1080.0, "height": 1920.0}]})

    def test_sends_only_a_layout_that_changed(self):
        layout = [self.monitor("Virtual-1", 0, 0, 3024, 1964, 2)]
        self.assertIsNotNone(self.report(layout))
        self.assertIsNone(self.report(layout))
        layout[0]["scale"] = 4 / 3
        self.assertEqual(self.report(layout)["outputs"][0]["width"], 2268.0)

    def test_a_full_port_takes_the_report_once_it_drains(self):
        reporter = load(LIB / "display-report", "display_report")
        writes = []

        def write(port, data):
            if not writes:
                writes.append(b"")
                raise BlockingIOError
            writes.append(bytes(data[:10]))
            return len(writes[-1])

        with mock.patch.object(reporter, "PORT", self.port), \
                mock.patch.object(reporter, "SEND_RETRY_SECONDS", 0), \
                mock.patch.object(reporter.os, "write", write):
            self.assertTrue(reporter.send('{"outputs":[]}\n'))
        self.assertEqual(b"".join(writes[1:]), b'{"outputs":[]}\n')

        with mock.patch.object(reporter, "PORT", self.port), \
                mock.patch.object(reporter, "SEND_RETRY_SECONDS", 0), \
                mock.patch.object(reporter.os, "write", side_effect=BlockingIOError):
            self.assertFalse(reporter.send("{}\n"))

    def test_holds_no_pipe_hyprland_passed_on(self):
        self.monitors.write_text(json.dumps([self.monitor("Virtual-1", 0, 0, 1920, 1080, 1)]))
        self.assertFalse(holds_inherited_pipe(
            ["python3", str(LIB / "display-report")], self.env, self.tmp / "bin/hyprctl"))

    def test_without_the_port_it_does_nothing(self):
        self.port.unlink()
        self.monitors.write_text(json.dumps([self.monitor("Virtual-1", 0, 0, 1920, 1080, 1)]))
        subprocess.run(["python3", str(LIB / "display-report")], env=self.env, check=True)
        self.assertFalse(self.port.exists())

    def test_the_port_is_the_session_users(self):
        rule = (FILES / "usr/lib/udev/rules.d/70-try-omarchy-display.rules").read_text()
        self.assertIn('ATTR{name}=="dev.tryomarchy.display"', rule)
        self.assertIn('TAG+="uaccess"', rule)


LUA = next((shutil.which(name) for name in ("lua", "lua5.4", "lua5.5") if shutil.which(name)), None)


@unittest.skipUnless(LUA or os.environ.get("TRY_OMARCHY_REQUIRE_LUA"), "needs a Lua interpreter")
class HyprlandLayoutEvents(unittest.TestCase):
    """The Hyprland profile reports the layout on each layout event, and once
    more a second after the last of a burst, since a scale can take effect
    after the event that announced it."""

    HARNESS = r"""
local reports, timers, handlers = 0, {}, {}
local cursor_invisible = false
local config_writes, refresh_pending = 0, false
local real_open = io.open
io.open = function(path, ...)
  if path == "/run/try-omarchy/cmdline" then
    return { read = function() return arg[2] end, close = function() end }
  end
  return real_open(path, ...)
end
hl = {
  config = function(config)
    if config.cursor then cursor_invisible = config.cursor.invisible end
    config_writes = config_writes + 1
    refresh_pending = true
  end,
  get_config = function(key)
    if key == "cursor.invisible" then return cursor_invisible end
  end,
  on = function(name, fn) handlers[name] = handlers[name] or {}; table.insert(handlers[name], fn) end,
  exec_cmd = function(command)
    if command == "/usr/lib/try-omarchy/display-report" then reports = reports + 1 end
  end,
  timer = function(fn, options) table.insert(timers, { fn = fn, timeout = options.timeout }) end,
}
o = { exec_on_start = function() end }
dofile(arg[1])
local function fire(name) for _, fn in ipairs(handlers[name] or {}) do fn() end end
local function run_refreshes()
  local refreshes = 0
  while refresh_pending do
    assert(refreshes < 2, "config.props_refreshed keeps scheduling itself")
    refreshes = refreshes + 1
    refresh_pending = false
    fire("config.props_refreshed")
  end
end
local function run_timers()
  local due = timers
  timers = {}
  for _, timer in ipairs(due) do
    assert(timer.timeout == 1000, "unexpected timer")
    timer.fn()
  end
end
local function record()
  io.write(reports, " ", tostring(cursor_invisible), " ", config_writes, "\n")
end
record()
for i = 3, #arg do
  local name = arg[i]
  if name == "timers" then run_timers()
  elseif name == "refresh" then run_refreshes()
  elseif name == "reveal" then hl.config({ cursor = { invisible = false } })
  else fire(name) end
  record()
end
"""

    def run_profile(self, *events, cmdline="omarchy.qemu_virgl=1"):
        self.assertIsNotNone(LUA, "TRY_OMARCHY_REQUIRE_LUA is set but no Lua interpreter is installed")
        with tempfile.TemporaryDirectory() as directory:
            harness = Path(directory) / "harness.lua"
            harness.write_text(self.HARNESS)
            result = subprocess.run([LUA, str(harness), str(FILES / "usr/share/try-omarchy/hyprland.lua"), cmdline, *events],
                                    capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        return [line.split() for line in result.stdout.splitlines()]

    def run_events(self, *events):
        return [int(reports) for reports, _, _ in self.run_profile(*events)[1:]]

    def cursor_states(self, *events, **options):
        return [invisible == "true" for _, invisible, _ in self.run_profile(*events, **options)]

    def test_each_layout_event_reports_and_only_the_last_timer_looks_again(self):
        self.assertEqual(self.run_events(
            "hyprland.start", "monitor.added", "monitor.layout_changed", "config.props_refreshed", "timers",
            "monitor.removed", "timers",
        ), [1, 2, 3, 4, 5, 6, 7])

    def test_other_events_do_not_report(self):
        self.assertEqual(self.run_events("window.destroy", "timers"), [0, 0])

    def test_virgl_hides_an_early_screensaver_reveal(self):
        self.assertEqual(self.cursor_states("window.destroy", "reveal", "timers"),
                         [True, True, False, True])

    def test_virgl_hides_a_lock_reveal_after_the_window_timer(self):
        _, invisible, writes = zip(*self.run_profile("window.destroy", "timers", "reveal", "refresh"))
        self.assertEqual(invisible, ("true", "true", "true", "false", "true"))
        self.assertEqual(tuple(map(int, writes)), (1, 2, 3, 4, 5))

    def test_non_virgl_leaves_the_cursor_visible_after_lock(self):
        self.assertEqual(self.cursor_states("window.destroy", "timers", "reveal", "refresh",
                                            cmdline="omarchy.qemu_virgl=0"),
                         [False, False, False, False, False])


class SshAccess(unittest.TestCase):
    def check(self, options):
        tmp = Path(tempfile.mkdtemp())
        cmdline = tmp / "cmdline"
        cmdline.write_text(options + "\n")
        log = tmp / "log"
        for name in ("systemctl", "ufw"):
            fake = tmp / name
            fake.write_text(f"#!/bin/sh\necho {name} \"$@\" >>{log}\n")
            fake.chmod(0o755)
        run(LIB / "ssh-access", env={"TRY_OMARCHY_HOST_CMDLINE": str(cmdline),
                                     "TRY_OMARCHY_SYSTEMCTL": str(tmp / "systemctl"), "TRY_OMARCHY_UFW": str(tmp / "ufw")})
        return [line for line in log.read_text().splitlines() if not line.startswith("ufw delete")] if log.exists() else []

    def test_starts_sshd_and_opens_the_firewall_only_when_forwarded(self):
        self.assertEqual(self.check("omarchy.qemu_virgl=1 tryomarchy.ssh_access=1"), [
            "ufw allow in proto tcp from 10.0.2.2 to any port 22 comment try-omarchy-ssh",
            "systemctl start --no-block sshd.service"])
        self.assertEqual(self.check("tryomarchy.ssh_access=1 tryomarchy.ssh_from=any")[0],
                         "ufw allow in proto tcp from any to any port 22 comment try-omarchy-ssh")
        self.assertEqual(self.check("omarchy.qemu_virgl=1"), [])
        self.assertEqual(self.check(""), [])


class ExportHome(unittest.TestCase):
    EXPORT_ID = "6022f2ec-746c-4636-b786-2240103a7efb"
    PASSPHRASE = "correct horse battery"

    def setUp(self):
        import hashlib, pwd
        self.tmp = Path(tempfile.mkdtemp())
        self.log = self.tmp / "log"
        virtio = self.tmp / "virtio"
        for index, tag in enumerate(("mac", "tryomarchy-native-exports")):
            (virtio / f"virtio{index}").mkdir(parents=True)
            (virtio / f"virtio{index}/mount_tag").write_bytes(tag.encode() + b"\0")
        self.virtio = virtio
        self.tools = self.tmp / "migration"
        policies = self.tools / "omarchy-migration/lib/omarchy_migration/policies"
        policies.mkdir(parents=True)
        (policies / "try-omarchy.json").write_text('{"revision": "try-omarchy/4b948a8/1"}')
        self.fake(self.tools / "omarchy-migration/bin/omarchy-migration", f"""#!/usr/bin/env python3
import json, os, sys
args = sys.argv[1:]
value = lambda name: args[args.index(name) + 1]
with open("{self.tmp}/exporter.json", "w") as record:
    json.dump({{"args": args, "passphrase": sys.stdin.readline(),
               "request": json.load(open(value("--request"))),
               "home": sorted(os.listdir(value("--home")))}}, record)
if os.environ.get("FAKE_EXPORT_FAIL"):
    sys.exit("disk full")
output = value("--output")
os.mkdir(output)
open(os.path.join(output, "bundle.age"), "w").write("age-encryption.org/v1\\n")
open(os.path.join(output, "request.json"), "w").write("{{}}")
json.dump({{"export_id": "{self.EXPORT_ID}"}}, open(os.path.join(output, "receipt.json"), "w"))
""")
        self.fake(self.tools / "age", "#!/bin/sh\n")
        (self.tools / "age.sha256").write_text(hashlib.sha256((self.tools / "age").read_bytes()).hexdigest() + "\n")
        self.outbox = self.tmp / "mac-outbox"
        self.outbox.mkdir()
        self.home_root = self.tmp / "home"
        self.owner = pwd.getpwuid(os.getuid()).pw_name
        (self.home_root / self.owner / "Projects").mkdir(parents=True)
        self.run_parent = self.tmp / "run"
        bin_dir = self.tmp / "bin"
        self.fake(bin_dir / "mount", f"""#!/bin/bash
echo "mount $*" >>{self.log}
case ${{@: -2:1}} in
  tryomarchy-native-exports) source={self.outbox} ;;
  *) source=${{@: -2:1}} ;;
esac
rmdir "${{@: -1}}" && ln -s "$source" "${{@: -1}}"
""")
        self.fake(bin_dir / "umount", f'#!/bin/bash\necho "umount $*" >>{self.log}\nrm "$1" && mkdir "$1"\n')
        self.fake(bin_dir / "btrfs", f"""#!/bin/bash
echo "btrfs $*" >>{self.log}
if [[ $2 == snapshot ]]; then
  mkdir "$5" && cp -R "$4/{self.owner}" "$5/"
else
  rm -rf "$3"
fi
""")
        self.fake(bin_dir / "setpriv", f'#!/bin/bash\necho "setpriv $*" >>{self.log}\n'
                                       'while [[ $1 != -- ]]; do shift; done\nshift\nexec "$@"\n')
        self.env = {"TRY_OMARCHY_VIRTIO_ROOT": str(virtio), "TRY_OMARCHY_EXPORT_RUN": str(self.run_parent),
                    "TRY_OMARCHY_EXPORT_MIGRATION": str(self.tools),
                    "TRY_OMARCHY_EXPORT_HOME_ROOT": str(self.home_root), "TRY_OMARCHY_EXPORT_SCRATCH": str(self.tmp),
                    "TRY_OMARCHY_EXPORT_MINIMUM_UID": "0", "TRY_OMARCHY_EXPORT_UNPRIVILEGED": "1",
                    "SUDO_UID": str(os.getuid()), "TRY_OMARCHY_MOUNT": str(bin_dir / "mount"),
                    "TRY_OMARCHY_UMOUNT": str(bin_dir / "umount"), "TRY_OMARCHY_BTRFS": str(bin_dir / "btrfs"),
                    "TRY_OMARCHY_SETPRIV": str(bin_dir / "setpriv")}

    @staticmethod
    def fake(path, text):
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text)
        path.chmod(0o755)

    def export(self, passphrase=PASSPHRASE, **env):
        return subprocess.run(["/bin/bash", str(LIB / "export-home")], input=passphrase + "\n", text=True,
                              capture_output=True, env={**os.environ, **self.env, **env})

    def assert_cleaned_up(self):
        self.assertEqual(sorted(p.name for p in self.home_root.iterdir()), [self.owner])
        self.assertEqual(list(self.run_parent.iterdir()), [])
        self.assertTrue(self.tools.joinpath("age").is_file())

    def test_exports_a_read_only_snapshot_into_the_outbox(self):
        result = self.export()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn(f"Export {self.EXPORT_ID} is ready.", result.stdout)
        self.assertEqual([p.name for p in self.outbox.iterdir()], [self.EXPORT_ID])
        self.assertEqual(sorted(p.name for p in (self.outbox / self.EXPORT_ID).iterdir()),
                         ["bundle.age", "receipt.json"])
        record = json.loads((self.tmp / "exporter.json").read_text())
        self.assertEqual(record["passphrase"], self.PASSPHRASE + "\n")
        self.assertEqual(record["home"], ["Projects"])
        self.assertIn("--read-only-source", record["args"])
        self.assertTrue(record["args"][record["args"].index("--home") + 1].endswith(f"/source/{self.owner}"))
        self.assertEqual(record["request"]["policy_revision"], "try-omarchy/4b948a8/1")
        self.assertEqual(record["request"]["schema"], "omarchy-migration/export-request/2")
        log = self.log.read_text()
        self.assertIn("tryomarchy-native-exports", log)
        self.assertNotIn("tryomarchy-migration", log)
        self.assertIn(f"btrfs subvolume snapshot -r {self.home_root} ", log)
        self.assertRegex(log, r"mount --bind -o ro \S+/\.try-omarchy-export\.\w+ ")
        self.assertIn(f"setpriv --reuid={os.getuid()} ", log)
        self.assertNotIn(self.PASSPHRASE, log)
        self.assert_cleaned_up()

    def test_a_failed_export_leaves_nothing_behind(self):
        result = self.export(FAKE_EXPORT_FAIL="1")
        self.assertEqual(result.returncode, 1)
        self.assertIn("disk full", result.stderr)
        self.assertEqual(list(self.outbox.iterdir()), [])
        self.assert_cleaned_up()

    def test_refuses_without_the_outbox_or_with_a_changed_age(self):
        (self.virtio / "virtio1/mount_tag").write_bytes(b"other\0")
        result = self.export()
        self.assertEqual(result.returncode, 1)
        self.assertIn("no export outbox", result.stderr)
        self.assertFalse(self.log.exists())
        (self.virtio / "virtio1/mount_tag").write_bytes(b"tryomarchy-native-exports\0")
        (self.tools / "age.sha256").write_text("0" * 64 + "\n")
        result = self.export()
        self.assertEqual(result.returncode, 1)
        self.assertIn("age differs", result.stderr)
        self.assertNotIn("btrfs", self.log.read_text())
        self.assert_cleaned_up()

    def test_asks_twice_and_hands_only_the_passphrase_to_the_root_half(self):
        helper = self.tmp / "helper"
        self.fake(helper, f"#!/bin/bash\ncat >{self.tmp}/received\n")
        env = {**os.environ, "TRY_OMARCHY_VIRTIO_ROOT": str(self.virtio), "TRY_OMARCHY_SUDO": "",
               "TRY_OMARCHY_EXPORT_HELPER": str(helper)}
        command = ["/bin/bash", str(FILES / "usr/bin/try-omarchy-export-home")]
        short = subprocess.run(command, input="short\nshort\nshort\n", text=True, capture_output=True, env=env)
        self.assertEqual(short.returncode, 1)
        self.assertFalse((self.tmp / "received").exists())
        answers = f"{self.PASSPHRASE}\nsomething else\n{self.PASSPHRASE}\n{self.PASSPHRASE}\n"
        result = subprocess.run(command, input=answers, text=True, capture_output=True, env=env)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("don't match", result.stdout)
        self.assertEqual((self.tmp / "received").read_text(), self.PASSPHRASE + "\n")
        spaced = f"  {self.PASSPHRASE}\t "
        (self.tmp / "received").unlink()
        result = subprocess.run(command, input=f"{spaced}\n{spaced}\n", text=True, capture_output=True, env=env)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual((self.tmp / "received").read_text(), spaced + "\n")


    def test_offers_to_shut_down_at_a_terminal_once_the_export_is_ready(self):
        helper, shutdown = self.tmp / "helper", self.tmp / "shutdown"
        self.fake(shutdown, f"#!/bin/bash\necho shut-down >>{self.tmp}/shut-down\n")
        env = {**os.environ, "TRY_OMARCHY_VIRTIO_ROOT": str(self.virtio), "TRY_OMARCHY_SUDO": "",
               "TRY_OMARCHY_EXPORT_HELPER": str(helper), "TRY_OMARCHY_GUM": "", "TRY_OMARCHY_SHUTDOWN": str(shutdown)}
        command = ["/bin/bash", str(FILES / "usr/bin/try-omarchy-export-home")]
        passphrase = f"{self.PASSPHRASE}\n{self.PASSPHRASE}\n"

        def export(answer, interactive="1", helper_status=0):
            self.fake(helper, f"#!/bin/bash\ncat >/dev/null\nexit {helper_status}\n")
            return subprocess.run(command, input=passphrase + answer, text=True, capture_output=True,
                                  env={**env, "TRY_OMARCHY_INTERACTIVE": interactive})

        def shut_downs():
            return (self.tmp / "shut-down").read_text().count("shut-down") if (self.tmp / "shut-down").exists() else 0

        result = export("\n")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("Shut down Omarchy now? [Y/n]", result.stdout)
        self.assertEqual(shut_downs(), 1)
        self.assertEqual(export("y\n").returncode, 0)
        self.assertEqual(shut_downs(), 2)
        self.assertEqual(export("n\n").returncode, 0)
        self.assertEqual(shut_downs(), 2)
        self.assertEqual(export("", helper_status=1).returncode, 1)
        self.assertEqual(shut_downs(), 2)
        # Piped input, as the e2e exports, never asks.
        self.assertNotIn("Shut down Omarchy now?", export("\n", interactive="").stdout)
        self.assertEqual(shut_downs(), 2)


class UserSetup(unittest.TestCase):
    def test_offers_the_project_wallpaper_once_without_changing_the_background(self):
        home = Path(tempfile.mkdtemp())
        shipped = FILES / "usr/share/try-omarchy/backgrounds"
        env = {"HOME": str(home), "XDG_STATE_HOME": "", "XDG_CONFIG_HOME": "", "TRY_OMARCHY_MENU_ENTRIES": "/usr/bin/true",
               "TRY_OMARCHY_IDLE_DEFAULTS": "/usr/bin/true", "TRY_OMARCHY_BACKGROUNDS": str(shipped)}
        run(LIB / "user-setup", env=env)
        link = home / ".config/omarchy/backgrounds/tokyo-night/try-omarchy-wallpaper.jpg"
        self.assertTrue(link.is_symlink())
        self.assertEqual(Path(os.readlink(link)), shipped / "tokyo-night/try-omarchy-wallpaper.jpg")
        # Only an extra choice: Omarchy's current background is left alone.
        self.assertFalse((home / ".local/state/omarchy/current").exists())
        link.unlink()  # the user removed it
        run(LIB / "user-setup", env=env)
        self.assertFalse(link.exists() or link.is_symlink())

    def test_wallpaper_is_shipped_for_tokyo_night(self):
        image = FILES / "usr/share/try-omarchy/backgrounds/tokyo-night/try-omarchy-wallpaper.jpg"
        self.assertEqual(image.read_bytes()[:3], b"\xff\xd8\xff")
        self.assertEqual(stat.S_IMODE(image.stat().st_mode), 0o644)

    def test_places_loader_once(self):
        state = Path(tempfile.mkdtemp())
        env = {"XDG_STATE_HOME": str(state), "HOME": str(state), "TRY_OMARCHY_MENU_ENTRIES": "/usr/bin/true",
               "TRY_OMARCHY_IDLE_DEFAULTS": "/usr/bin/true", "TRY_OMARCHY_BACKGROUNDS": str(state / "none")}
        run(LIB / "user-setup", env=env)
        loader = state / "omarchy/toggles/hypr/zz-try-omarchy.lua"
        first = loader.read_text()
        self.assertIn('dofile, "/usr/share/try-omarchy/hyprland.lua"', first)
        before = loader.stat().st_mtime_ns
        run(LIB / "user-setup", env=env)
        self.assertEqual(loader.stat().st_mtime_ns, before)
        loader.write_text("-- edited\n")
        run(LIB / "user-setup", env=env)
        self.assertEqual(loader.read_text(), first)


class MenuEntries(unittest.TestCase):
    # Omarchy's own rows as quattro 51bfd1d ships them.
    OMARCHY = """{
  // Omarchy's menu
  "update.timezone": {"icon":"","label":"Timezone","action":"omarchy-menu-timezone"},
  "setup.direct-boot": {"icon":"","label":"Direct Boot","when":"! omarchy-hw-aarch64-apple && [[ ! -f /etc/limine-entry-tool.d/zz-omarchy-dgx-spark.conf ]]","action":"omarchy-launch-floating-terminal-with-presentation omarchy-setup-direct-boot"},
  "update.firmware": {"icon":"","label":"Firmware","action":"omarchy-launch-floating-terminal-with-presentation omarchy-update-firmware"},
  "update.hardware.wifi": {"icon":"\U000f16be","label":"Wi-Fi","action":"omarchy-launch-floating-terminal-with-presentation omarchy-restart-wifi"},
  "update.hardware.bluetooth": {"icon":"\U000f00af","label":"Bluetooth","action":"omarchy-launch-floating-terminal-with-presentation omarchy-restart-bluetooth"},
  "appearance.top-bar.indicators.battery-percentage-on": {"icon":"\U000f0079","label":"Show Battery Percentage","when":"omarchy-hw-laptop && [[ $(omarchy-bar get omarchy.power showPercentage) != true ]]","action":"omarchy-shell omarchy.power togglePercentage"},
  "appearance.top-bar.indicators.battery-percentage-off": {"icon":"\U000f0079","label":"Hide Battery Percentage","when":"omarchy-hw-laptop && [[ $(omarchy-bar get omarchy.power showPercentage) == true ]]","action":"omarchy-shell omarchy.power togglePercentage"},
  "install.gaming.geforce-now": {"icon":"\U000f08b9","label":"NVIDIA GeForce NOW","disabled":"flatpak info com.nvidia.geforcenow","action":"omarchy-launch-floating-terminal-with-presentation omarchy-install-gaming-geforce-now"},
  "install.gaming.battlenet": {"icon":"","label":"Battle.net","disabled":"[[ -d $HOME/Games/battlenet ]]","action":"omarchy-launch-floating-terminal-with-presentation omarchy-install-gaming-battlenet"},
  "install.gaming.lutris": {"icon":"","label":"Lutris","disabled":"omarchy-pkg-present lutris","action":"omarchy-launch-floating-terminal-with-presentation omarchy-install-gaming-lutris"},
}
"""
    OWN = {"setup.try-omarchy", "setup.security.touch-id", "setup.security.onepassword-touch-id",
           "setup.security.bitwarden-touch-id", "setup.import-previous-vm", "setup.move-to-native-install"}
    CHANGED = {"update.timezone", "setup.direct-boot", "update.firmware", "update.hardware.wifi",
               "update.hardware.bluetooth", "appearance.top-bar.indicators.battery-percentage-on",
               "appearance.top-bar.indicators.battery-percentage-off",
               "install.gaming.geforce-now", "install.gaming.battlenet", "install.gaming.lutris"}

    def setUp(self):
        self.home = Path(tempfile.mkdtemp())
        self.omarchy = self.home / "omarchy-menu.jsonc"
        self.omarchy.write_text(self.OMARCHY)
        self.env = {"HOME": str(self.home), "XDG_CONFIG_HOME": "", "XDG_STATE_HOME": "",
                    "TRY_OMARCHY_OMARCHY_MENU": str(self.omarchy)}
        self.menu = self.home / ".config/omarchy/extensions/omarchy-menu.jsonc"
        self.state = self.home / ".local/state/try-omarchy"

    def entries(self):
        subprocess.run(["python3", str(LIB / "menu-entries")], env={**os.environ, **self.env}, check=True)

    @staticmethod
    def parse(text):
        # Omarchy's stripJsonc: whole-line comments and trailing commas.
        text = re.sub(r"^\s*//[^\n]*(\n|$)", "", text, flags=re.M)
        return json.loads(re.sub(r",(\s*[}\]])", r"\1", text))

    def test_changed_rows_carry_omarchys_whole_row(self):
        # Omarchy's merge fills every field an extension row leaves out with a
        # default (the label becomes the id, the action empty).
        self.menu.parent.mkdir(parents=True)
        self.menu.write_text('{\n  // Extend the menu.\n  // "personal": {"label":"Personal"},\n}\n')
        self.entries()
        parsed = self.parse(self.menu.read_text())
        omarchy = self.parse(self.OMARCHY)
        self.assertEqual(set(parsed), self.OWN | self.CHANGED)
        self.assertEqual(parsed["setup.try-omarchy"]["icon"], "")
        for key in self.CHANGED:
            for field in ("icon", "label", "action"):
                if field != "action" or key != "update.timezone":
                    self.assertEqual(parsed[key][field], omarchy[key][field], (key, field))
        self.assertIn("/usr/bin/try-omarchy-timezone-menu", parsed["update.timezone"]["action"])
        self.assertEqual(parsed["setup.direct-boot"]["when"],
                         "! omarchy-hw-vm && (! omarchy-hw-aarch64-apple && "
                         "[[ ! -f /etc/limine-entry-tool.d/zz-omarchy-dgx-spark.conf ]])")
        self.assertEqual(parsed["update.firmware"]["when"], "! omarchy-hw-vm")
        self.assertEqual(parsed["setup.move-to-native-install"]["when"],
                         "grep -qsw tryomarchy.native_exports=1 /run/try-omarchy/cmdline")
        self.assertEqual(parsed["install.gaming.lutris"]["when"], "omarchy-hw-x86")
        self.assertEqual(parsed["install.gaming.lutris"]["disabled"], "omarchy-pkg-present lutris")
        self.assertEqual(parsed["appearance.top-bar.indicators.battery-percentage-on"]["when"],
                         "(omarchy-hw-laptop || compgen -G '/sys/class/power_supply/BAT*' >/dev/null) && "
                         "[[ $(omarchy-bar get omarchy.power showPercentage) != true ]]")
        # Removed rows stay removed.
        self.menu.write_text("{}\n")
        self.entries()
        self.assertEqual(self.menu.read_text(), "{}\n")

    def test_rows_follow_omarchy_until_the_user_edits_them(self):
        self.entries()
        self.omarchy.write_text(self.OMARCHY.replace('"label":"Firmware"', '"label":"Device Firmware"')
                                .replace('"label":"Lutris"', '"label":"Lutris Games"'))
        text = self.menu.read_text()
        self.menu.write_text(text.replace('"label":"Lutris"', '"label":"My Lutris"'))
        self.entries()
        parsed = self.parse(self.menu.read_text())
        self.assertEqual(parsed["update.firmware"]["label"], "Device Firmware")
        self.assertEqual(parsed["install.gaming.lutris"]["label"], "My Lutris")

    def test_repairs_rows_earlier_packages_wrote(self):
        self.menu.parent.mkdir(parents=True)
        self.menu.write_text('{\n  "update.firmware": {"when":"! omarchy-hw-vm"},\n'
                             '  "update.hardware.wifi": {"when":"! omarchy-hw-vm","label":"Mine"},\n}\n')
        self.state.mkdir(parents=True)
        (self.state / "menu-entries").write_text("5\n")
        self.entries()
        parsed = self.parse(self.menu.read_text())
        self.assertEqual(parsed["update.firmware"]["label"], "Firmware")
        self.assertEqual(parsed["update.hardware.wifi"], {"when": "! omarchy-hw-vm", "label": "Mine"})
        # Nothing re-added; only rows of later releases are new.
        self.assertEqual(set(parsed), {"update.firmware", "update.hardware.wifi", "setup.import-previous-vm",
                                       "setup.security.bitwarden-touch-id",
                                       "setup.move-to-native-install",
                                       "appearance.top-bar.indicators.battery-percentage-on",
                                       "appearance.top-bar.indicators.battery-percentage-off"})

    def moved_timezone(self):
        return self.OMARCHY.replace('"update.timezone":', '"setup.region.timezone":')

    def test_the_timezone_row_follows_omarchy_to_region(self):
        self.omarchy.write_text(self.moved_timezone())
        self.entries()
        parsed = self.parse(self.menu.read_text())
        self.assertNotIn("update.timezone", parsed)
        self.assertEqual(parsed["setup.region.timezone"]["label"], "Timezone")
        self.assertIn("/usr/bin/try-omarchy-timezone-menu", parsed["setup.region.timezone"]["action"])

    def test_an_unedited_timezone_row_moves_and_comes_back_with_omarchy(self):
        self.entries()
        self.omarchy.write_text(self.moved_timezone())
        self.entries()
        text = self.menu.read_text()
        parsed = self.parse(text)
        self.assertEqual(parsed["update.timezone"], {"when": "false"})
        self.assertIn("/usr/bin/try-omarchy-timezone-menu", parsed["setup.region.timezone"]["action"])
        self.entries()
        self.assertEqual(self.menu.read_text(), text)
        # A snapshot rollback brings the older Omarchy back with the same home.
        self.omarchy.write_text(self.OMARCHY)
        self.entries()
        parsed = self.parse(self.menu.read_text())
        self.assertIn("/usr/bin/try-omarchy-timezone-menu", parsed["update.timezone"]["action"])
        self.assertEqual(parsed["update.timezone"]["label"], "Timezone")

    def test_moves_a_timezone_row_earlier_packages_wrote(self):
        self.menu.parent.mkdir(parents=True)
        legacy = self.entries_module()["LEGACY"]["update.timezone"]
        self.menu.write_text("{\n" + legacy + "}\n")
        self.state.mkdir(parents=True)
        (self.state / "menu-entries").write_text(f"{self.entries_module()['RELEASE']}\n")
        self.omarchy.write_text(self.moved_timezone())
        self.entries()
        parsed = self.parse(self.menu.read_text())
        self.assertEqual(set(parsed), {"update.timezone", "setup.region.timezone"})
        self.assertEqual(parsed["setup.region.timezone"]["label"], "Timezone")

    def test_moves_a_timezone_row_once_without_a_marker(self):
        self.menu.parent.mkdir(parents=True)
        self.menu.write_text("{\n" + self.entries_module()["LEGACY"]["update.timezone"] + "}\n")
        self.omarchy.write_text(self.moved_timezone())
        self.entries()
        self.assertEqual(self.menu.read_text().count('"setup.region.timezone"'), 1)

    def test_a_moved_timezone_row_the_user_deletes_stays_deleted(self):
        self.entries()
        self.omarchy.write_text(self.moved_timezone())
        self.entries()
        text = "".join(row for row in self.menu.read_text().splitlines(keepends=True)
                       if not row.startswith('  "setup.region.timezone"'))
        self.menu.write_text(text)
        self.entries()
        self.assertEqual(self.menu.read_text(), text)
        # A rollback and a later update don't bring it back either.
        self.omarchy.write_text(self.OMARCHY)
        self.entries()
        self.omarchy.write_text(self.moved_timezone())
        self.entries()
        self.assertNotIn("setup.region.timezone", self.parse(self.menu.read_text()))

    def test_a_commented_example_does_not_block_a_fresh_setup(self):
        self.menu.parent.mkdir(parents=True)
        self.menu.write_text('{\n  // "setup.region.timezone": {"label":"Example"},\n}\n')
        self.omarchy.write_text(self.moved_timezone())
        self.entries()
        self.assertIn("setup.region.timezone", self.parse(self.menu.read_text()))

    def test_a_deleted_or_edited_timezone_row_is_not_moved(self):
        self.entries()
        text = self.menu.read_text()
        line = next(row for row in text.splitlines(keepends=True) if row.startswith('  "update.timezone"'))
        self.omarchy.write_text(self.moved_timezone())
        for edit in ("", line.replace('"label":"Timezone"', '"label":"My Timezone"')):
            self.menu.write_text(text.replace(line, edit))
            self.entries()
            parsed = self.parse(self.menu.read_text())
            self.assertNotIn("setup.region.timezone", parsed)
            self.assertEqual(self.menu.read_text(), text.replace(line, edit))

    def test_a_commented_example_does_not_block_the_move(self):
        self.entries()
        text = self.menu.read_text()
        self.menu.write_text(text.replace("{\n", '{\n  // "setup.region.timezone": {"label":"Example"},\n', 1))
        self.omarchy.write_text(self.moved_timezone())
        self.entries()
        self.assertIn("/usr/bin/try-omarchy-timezone-menu",
                      self.parse(self.menu.read_text())["setup.region.timezone"]["action"])

    def test_a_direct_boot_row_stays_hidden_when_omarchy_drops_it(self):
        self.entries()
        text = self.menu.read_text()
        rows = self.OMARCHY.splitlines(keepends=True)
        self.omarchy.write_text("".join(row for row in rows if '"setup.direct-boot"' not in row))
        self.entries()
        self.assertEqual(self.menu.read_text(), text)
        self.assertTrue(self.parse(text)["setup.direct-boot"]["when"].startswith("! omarchy-hw-vm && "))

    def test_rows_stay_while_omarchys_menu_is_unreadable(self):
        self.entries()
        text = self.menu.read_text()
        self.omarchy.unlink()
        self.entries()
        self.assertEqual(self.menu.read_text(), text)

    @staticmethod
    def entries_module():
        namespace = {"__name__": "menu_entries"}
        exec(compile((LIB / "menu-entries").read_text(), "menu-entries", "exec"), namespace)
        return namespace

    def test_without_omarchys_menu_only_own_rows_are_added(self):
        self.omarchy.unlink()
        self.entries()
        self.assertEqual(set(self.parse(self.menu.read_text())), self.OWN)

    def test_a_later_release_adds_only_its_new_rows(self):
        self.menu.parent.mkdir(parents=True)
        self.menu.write_text("{\n}\n")  # the user removed the first release's rows
        self.state.mkdir(parents=True)
        (self.state / "menu-entries-v1").touch()
        self.entries()
        self.assertEqual(set(self.parse(self.menu.read_text())),
                         {"setup.security.onepassword-touch-id", "setup.security.bitwarden-touch-id",
                          "setup.import-previous-vm", "setup.move-to-native-install"} | self.CHANGED)
        self.entries()
        self.assertEqual(len(self.parse(self.menu.read_text())), 4 + len(self.CHANGED))
        self.assertEqual(self.menu.read_text().count("// Try Omarchy:"), 1)

    def test_an_existing_header_is_not_repeated(self):
        self.menu.parent.mkdir(parents=True)
        self.menu.write_text("{\n  // Try Omarchy: Mac app settings and Touch ID (added once each; safe to remove).\n}\n")
        self.state.mkdir(parents=True)
        (self.state / "menu-entries").write_text("2\n")
        self.entries()
        text = self.menu.read_text()
        self.assertEqual(set(self.parse(text)),
                         {"setup.security.bitwarden-touch-id", "setup.import-previous-vm",
                          "setup.move-to-native-install"} | self.CHANGED)
        self.assertEqual(text.count("// Try Omarchy:"), 1)

    def test_keeps_user_rows_and_creates_missing_file(self):
        self.menu.parent.mkdir(parents=True)
        self.menu.write_text('{\n  "personal": {"label":"Personal"}\n}\n')
        self.entries()
        self.assertIn("personal", self.parse(self.menu.read_text()))
        other = Path(tempfile.mkdtemp())
        subprocess.run(["python3", str(LIB / "menu-entries")], env={**os.environ, **self.env, "HOME": str(other)},
                       check=True)
        created = other / ".config/omarchy/extensions/omarchy-menu.jsonc"
        self.assertIn("setup.try-omarchy", self.parse(created.read_text()))

    def test_the_settings_row_and_desktop_entry_say_try_omarchy(self):
        self.entries()
        self.assertEqual(self.parse(self.menu.read_text())["setup.try-omarchy"]["label"], "Try Omarchy Settings")
        entry = configparser.ConfigParser(interpolation=None)
        entry.optionxform = str
        entry.read(FILES / "usr/share/applications/try-omarchy-settings.desktop")
        self.assertEqual(entry["Desktop Entry"]["Name"], "Try Omarchy Settings")


class IdleDefaults(unittest.TestCase):
    STOCK = '{\n  "idle": {\n    "screensaver": 150,\n    "lock": 300\n  },\n  "bar": {\n    "position": "top"\n  }\n}\n'

    def setUp(self):
        self.home = Path(tempfile.mkdtemp())
        self.shell = self.home / ".config/omarchy/shell.json"
        self.marker = self.home / ".local/state/try-omarchy/idle-defaults"

    def run_once(self):
        subprocess.run(["python3", str(LIB / "idle-defaults")], check=True,
                       env={**os.environ, "HOME": str(self.home), "XDG_CONFIG_HOME": "", "XDG_STATE_HOME": ""})

    def write(self, text):
        self.shell.parent.mkdir(parents=True, exist_ok=True)
        self.shell.write_text(text)

    def test_stock_timeouts_are_turned_off_once_and_nothing_else_changes(self):
        self.write(self.STOCK)
        self.run_once()
        self.assertEqual(self.shell.read_text(), self.STOCK.replace("150", "0").replace("300", "0"))
        self.assertTrue(self.marker.exists())
        self.write(self.STOCK)  # the user turned them back on
        self.run_once()
        self.assertEqual(self.shell.read_text(), self.STOCK)

    def test_a_users_own_timeouts_stay(self):
        custom = self.STOCK.replace("150", "600")
        self.write(custom)
        self.run_once()
        self.assertEqual(self.shell.read_text(), custom)
        self.assertTrue(self.marker.exists())

    def test_waits_for_omarchy_and_leaves_other_files_alone(self):
        self.run_once()
        self.assertFalse(self.marker.exists())  # retried at the next login
        self.write("{ not json")
        self.run_once()
        self.assertEqual(self.shell.read_text(), "{ not json")
        self.assertFalse(self.marker.exists())


class Rtkit(unittest.TestCase):
    def test_mac_sleep_does_not_demote_pipewire(self):
        drop_in = (FILES / "usr/lib/systemd/system/rtkit-daemon.service.d"
                   / "10-try-omarchy-no-canary.conf").read_text()
        self.assertIn("[Service]\nExecStart=\nExecStart=/usr/lib/rtkit-daemon --no-canary\n", drop_in)


class Locale(unittest.TestCase):
    def seed(self, pending):
        tmp = Path(tempfile.mkdtemp())
        (tmp / "cmdline").write_text("tryomarchy.keyboard=jis tryomarchy.locale=ja_JP.UTF-8\n")
        (tmp / "locale.conf").write_text("LANG=en_US.UTF-8\nLC_TIME=en_GB.UTF-8\n")
        if pending:
            (tmp / "pending").touch()
        subprocess.run(["/bin/sh", str(FILES / "usr/bin/try-omarchy-locale")], check=True, env={**os.environ,
            "TRY_OMARCHY_LOCALE_CMDLINE_PATH": str(tmp / "cmdline"), "TRY_OMARCHY_LOCALE_CONF_PATH": str(tmp / "locale.conf"),
            "TRY_OMARCHY_LOCALE_PENDING_PATH": str(tmp / "pending"), "TRY_OMARCHY_LOCALE_SKIP_GENERATE": "1"})
        return (tmp / "locale.conf").read_text(), (tmp / "pending").exists()

    def test_seeds_only_while_owner_provisioning_is_pending(self):
        self.assertEqual(self.seed(True), ("LC_TIME=en_GB.UTF-8\nLANG=ja_JP.UTF-8\n", True))
        self.assertEqual(self.seed(False), ("LANG=en_US.UTF-8\nLC_TIME=en_GB.UTF-8\n", False))


class GuestStatus(unittest.TestCase):
    def load(self):
        loader = importlib.machinery.SourceFileLoader("guest_status", str(LIB / "guest-status"))
        spec = importlib.util.spec_from_loader("guest_status", loader)
        module = importlib.util.module_from_spec(spec)
        loader.exec_module(module)
        return module

    def test_report_shape(self):
        module = self.load()
        versions = {"try-omarchy": "0.1.0-1", "omarchy-dev": "4.0.0.r1-1", "linux-omarchy": "7.2.8-11"}
        module.package_version = versions.get
        module.channel = lambda: "edge"
        module.INSTALL_STATE = Path("/nonexistent")
        report = json.loads(module.report())
        self.assertEqual(report["protocol"], 1)
        self.assertEqual(report["package"], "0.1.0-1")
        self.assertEqual(report["omarchy"], "4.0.0.r1-1")
        self.assertEqual(report["channel"], "edge")
        self.assertEqual(report["kernel"]["installed"], "7.2.8-11")
        self.assertLess(len(module.report()), 4096)


class StayAwakeReport(unittest.TestCase):
    """stay-awake-report sends the Mac `on` or `off` as Omarchy's state file comes and goes."""

    class Finished(Exception):
        pass

    def reports(self, seconds, changes):
        """(second, line) for each line sent, as `changes` turns Stay Awake on or off."""
        module = load(LIB / "stay-awake-report", "stay_awake_report")
        with tempfile.TemporaryDirectory() as tmp:
            module.STATE = Path(tmp) / "stay-awake"
            now = 0
            lines = []

            class Port:
                def write(self, line):
                    lines.append((now, line))

                def flush(self):
                    pass

            def sleep(duration):
                nonlocal now
                now += duration
                if now > seconds:
                    raise self.Finished
                if now in changes:
                    module.STATE.touch() if changes[now] else module.STATE.unlink()

            with mock.patch.object(module.time, "monotonic", lambda: now), \
                    mock.patch.object(module.time, "sleep", sleep), \
                    self.assertRaises(self.Finished):
                module.report(Port())
        return lines

    def test_reports_each_change_within_a_second(self):
        self.assertEqual(
            self.reports(9, {3: True, 5: False}),
            [(0, "off\n"), (3, "on\n"), (5, "off\n")],
        )

    def test_resends_the_current_state_while_unchanged(self):
        self.assertEqual(
            self.reports(25, {4: True}),
            [(0, "off\n"), (4, "on\n"), (14, "on\n"), (24, "on\n")],
        )

    def test_resends_before_the_mac_forgets_an_on(self):
        bridge = (REPO / "macos/Sources/OmarchyVMHelper/StayAwakeBridge.swift").read_text()
        expiry = int(re.search(r"expiry: Duration = \.seconds\((\d+)\)", bridge).group(1))
        module = load(LIB / "stay-awake-report", "stay_awake_report")
        self.assertLess(2 * module.RESEND_SECONDS, expiry)

    def test_the_script_writes_the_state_to_its_port(self):
        with tempfile.TemporaryDirectory() as tmp:
            tmp = Path(tmp)
            port = tmp / "port"
            os.mkfifo(port)
            state = tmp / ".local/state/omarchy/indicators/stay-awake"
            state.parent.mkdir(parents=True)
            state.touch()
            env = {**os.environ, "HOME": str(tmp), "TRY_OMARCHY_AWAKE_PORT": str(port)}
            # Opening to write as well never waits for the script's end.
            reader = os.open(port, os.O_RDWR)
            reporter = subprocess.Popen(["python3", str(LIB / "stay-awake-report")], env=env)
            try:
                self.assertTrue(select.select([reader], [], [], 30)[0], "the script wrote nothing")
                self.assertEqual(os.read(reader, 64), b"on\n")
            finally:
                reporter.kill()
                reporter.wait()
                os.close(reader)


class PackageInstall(unittest.TestCase):
    def test_waits_for_omarchys_first_boot_hardware_setup(self):
        # Both run pacman at first boot; a second transaction fails on the lock.
        unit = (FILES / "usr/lib/systemd/system/try-omarchy-package-install.service").read_text()
        after = re.search(r"^After=(.*)$", unit, re.M).group(1).split()
        self.assertIn("omarchy-provision-hardware.service", after)
        self.assertRegex(unit, r"(?m)^Before=.*omarchy-provision-owner\.service")

    SNAPSHOT_BOOTS = {
        "read-only snapshot": "root=PARTUUID=x zswap.enabled=0 rootflags=subvol=/@/.snapshots/3/snapshot rw rootfstype=btrfs quiet",
        "snapshot without a leading slash": "root=PARTUUID=x rootflags=compress=zstd,subvol=@/.snapshots/12/snapshot rw",
        "quoted rootflags": 'root=PARTUUID=x rootflags="subvol=/@/.snapshots/12/snapshot" rw',
    }
    NORMAL_BOOTS = {
        "default root": "root=PARTUUID=x zswap.enabled=0 rootflags=subvol=@ rw rootfstype=btrfs quiet",
        "snapshot named outside rootflags": "root=PARTUUID=x rootflags=subvol=@ rw note=subvol=/@/.snapshots/3/snapshot",
        "no rootflags": "root=PARTUUID=x rw",
    }

    def with_cmdline(self, cmdline, tmp):
        path = tmp / "cmdline"
        path.write_text(cmdline + "\n")
        return {"TRY_OMARCHY_CMDLINE": str(path), "TRY_OMARCHY_SNAPSHOT_BOOT": str(LIB / "snapshot-boot")}

    def test_recognizes_a_snapshot_boot_from_the_kernel_command_line(self):
        # Omarchy mounts a read-only snapshot under an overlay, so the root's mount options never name it.
        for boots, expected in ((self.SNAPSHOT_BOOTS, 0), (self.NORMAL_BOOTS, 1)):
            for label, cmdline in boots.items():
                with self.subTest(label), tempfile.TemporaryDirectory() as directory:
                    env = {**os.environ, **self.with_cmdline(cmdline, Path(directory))}
                    result = subprocess.run([str(LIB / "snapshot-boot")], env=env)
                    self.assertEqual(result.returncode, expected)

    def install_with_cmdline(self, cmdline):
        with tempfile.TemporaryDirectory() as directory:
            tmp = Path(directory)
            bin_dir = tmp / "bin"
            bin_dir.mkdir()
            scripts = {
                "pacman": '#!/bin/bash\nprintf "%s\\n" "$*" >>"$TEST_LOG"\n'
                          '[[ $1 == -Q ]] && printf "try-omarchy 0.1.0-47\\n"\n',
                "vercmp": '#!/bin/bash\nprintf "0\\n"\n',
            }
            for name, body in scripts.items():
                (bin_dir / name).write_text(body)
                (bin_dir / name).chmod(0o755)
            credentials = tmp / "credentials"
            credentials.mkdir()
            (credentials / "tryomarchy.package").write_text("try-omarchy-0.1.0-47-aarch64.pkg.tar.zst")
            state = tmp / "state/package-install.json"
            log = tmp / "pacman.log"
            run(LIB / "package-install", env={
                "PATH": f"{bin_dir}:{os.environ['PATH']}",
                "CREDENTIALS_DIRECTORY": str(credentials),
                "TRY_OMARCHY_PACKAGE_INSTALL_STATE": str(state),
                "TEST_LOG": str(log),
                **self.with_cmdline(cmdline, tmp),
            })
            return json.loads(state.read_text()), log.read_text().splitlines() if log.exists() else []

    def test_skips_package_installation_on_a_snapper_snapshot(self):
        report, calls = self.install_with_cmdline(self.SNAPSHOT_BOOTS["read-only snapshot"])
        self.assertEqual(report["result"], "skipped")
        self.assertEqual(report["message"], "running from a Snapper snapshot")
        self.assertEqual(calls, [])

    def test_checks_the_offered_package_on_the_default_root(self):
        report, calls = self.install_with_cmdline(self.NORMAL_BOOTS["default root"])
        self.assertEqual(report["result"], "current")
        self.assertEqual(calls, ["-Q try-omarchy"])

    def run_boot_hook(self, caller, cmdline):
        with tempfile.TemporaryDirectory() as directory:
            return subprocess.run(
                [str(FILES / "etc/boot/hooks/pre.d/00-try-omarchy-snapshot")],
                capture_output=True, text=True,
                env={**os.environ, **self.with_cmdline(cmdline, Path(directory)), "HOOK_CALLER": caller})

    def test_snapshot_boots_leave_the_shared_esp_alone_but_can_restore(self):
        snapshot = self.SNAPSHOT_BOOTS["read-only snapshot"]
        normal = self.NORMAL_BOOTS["default root"]
        for caller in ("limine-mkinitcpio-install", "limine-mkinitcpio-remove", "limine-entry-tool", "limine-install"):
            with self.subTest(caller=caller, root="snapshot"):
                result = self.run_boot_hook(caller, snapshot)
                self.assertEqual(result.returncode, 100)
                self.assertIn("not changing the shared ESP", result.stderr)
            with self.subTest(caller=caller, root="default"):
                self.assertEqual(self.run_boot_hook(caller, normal).returncode, 0)
        for caller in ("limine-snapper-restore", "limine-snapper-sync"):
            with self.subTest(caller=caller, root="snapshot"):
                self.assertEqual(self.run_boot_hook(caller, snapshot).returncode, 0)

    def test_name_pattern_matches_launcher(self):
        install = (LIB / "package-install").read_text()
        launcher = (Path(__file__).resolve().parents[3] / "macos/run-qemu-gpu.sh").read_text()
        pattern = r"try-omarchy-[0-9][A-Za-z0-9._+-]*-(aarch64|any)\.pkg\.tar\.zst"
        self.assertIn(pattern, install.replace("^", "").replace("$", ""))
        self.assertIn(pattern, launcher.replace("^", "").replace("$", ""))
        for name, ok in (("try-omarchy-0.1.0-1-aarch64.pkg.tar.zst", True),
                         ("try-omarchy-0.1.0-1-aarch64.pkg.tar.zst/../x", False),
                         ("other-0.1-1-aarch64.pkg.tar.zst", False)):
            self.assertEqual(bool(re.fullmatch(pattern, name)), ok, name)


def load(path, name):
    loader = importlib.machinery.SourceFileLoader(name, str(path))
    spec = importlib.util.spec_from_loader(name, loader)
    module = importlib.util.module_from_spec(spec)
    loader.exec_module(module)
    return module


class ClipboardPortWrites(unittest.TestCase):
    def test_short_writes_reuse_the_message_and_deliver_every_byte(self):
        bridge = load(FILES / "usr/bin/omarchy-native-clipboard-bridge", "clipboard_bridge")
        message = bytes(range(251)) * 300
        received = bytearray()

        def short_write(fd, remaining):
            self.assertIs(remaining.obj, message)
            chunk = remaining[:32768]
            received.extend(chunk)
            return len(chunk)

        with mock.patch.object(bridge.os, "write", short_write):
            bridge.write_all(7, message)
        self.assertEqual(received, message)


class AudioBridge(unittest.TestCase):
    # Each pactl run is a client PipeWire, WirePlumber and the shell react to;
    # polling them every 0.25 s kept ~70% of a core busy on an idle desktop.
    def test_queries_pipewire_only_on_relevant_events(self):
        bridge = load(FILES / "usr/bin/omarchy-native-audio-bridge", "audio_bridge")
        sent, calls = [], []
        mirror = bridge.PipeWireMirror(sent.append)
        mirror.module_ids = ["7"]
        mirror.output_uids = {"omarchy_host_output_a": "A"}
        defaults = {"get-default-sink": "omarchy_host_output_a\n", "get-default-source": "x\n"}
        modules = ["7\tmodule-remap-sink\tsink_name=omarchy_host_output_a"]

        failing = []

        def pactl(*arguments, check=True):
            # Like run_pactl: a non-zero exit with empty stdout raises only
            # when the caller checks it.
            calls.append(arguments)
            if arguments[0] in failing:
                if check:
                    raise RuntimeError(f"pactl {arguments[0]}: status 1")
                return ""
            if arguments == ("list", "short", "modules"):
                return "\n".join(modules)
            return defaults[arguments[0]].strip()

        def handle(line):
            mirror.handle_event(line)
            mirror.run_pending()

        with mock.patch.object(bridge, "run_pactl", pactl):
            for line in ("Event 'new' on client #41", "Event 'remove' on client #41",
                         "Event 'change' on sink-input #3", "Event 'remove' on module #8"):
                handle(line)
            self.assertEqual((calls, sent), ([], []))

            handle("Event 'change' on server #4294967295")
            self.assertEqual(calls, [("get-default-sink",), ("get-default-source",)])
            self.assertEqual(sent, [{"type": "select", "direction": "output", "deviceUID": "A"}])

            # A rebuild's late removal of a reused id: still loaded, no new rebuild.
            mirror.inventory = ()
            handle("Event 'remove' on module #7")
            self.assertEqual(len(sent), 1)

            modules.clear()
            handle("Event 'remove' on module #7")
            self.assertEqual(sent[-1], {"type": "get-catalog"})
            self.assertIsNone(mirror.inventory)

            # A failed read (non-zero exit) is kept for the next retry, not dropped.
            sent.clear()
            mirror.last_sent["output"] = None
            failing.append("get-default-sink")
            mirror.handle_event("Event 'change' on server #4294967295")
            with self.assertRaises(RuntimeError):
                mirror.run_pending()
            self.assertEqual((mirror.pending, sent), ({"defaults"}, []))
            failing.clear()
            mirror.run_pending()
            self.assertEqual(mirror.pending, set())
            self.assertEqual(sent, [{"type": "select", "direction": "output", "deviceUID": "A"}])

    # A failed read backs off up to 30 s. After PipeWire restarts, the next
    # default change must run at once, not wait for the old graph's backoff.
    def test_resubscribe_drops_the_retry_backoff(self):
        bridge = load(FILES / "usr/bin/omarchy-native-audio-bridge", "audio_bridge")
        mirror = bridge.PipeWireMirror(lambda message: None)
        calls, now = [], [100.0]

        def pactl(*arguments, check=True):
            calls.append(arguments)
            raise RuntimeError(f"pactl {arguments[0]}: status 1")

        with mock.patch.object(bridge, "run_pactl", pactl), \
                mock.patch.object(bridge.time, "monotonic", lambda: now[0]), \
                mock.patch.object(bridge, "log", lambda message: None):
            mirror.handle_event("Event 'change' on server #4294967295")
            for _ in range(4):
                mirror.run_due()
                now[0] = mirror.retry_at
            self.assertEqual((len(calls), mirror.retry_delay), (4, 8))

            # The failed check is not due yet; a restart drops it and its backoff.
            now[0] -= 1
            mirror.run_due()
            self.assertEqual(len(calls), 4)
            mirror.forget_graph()
            self.assertIsNone(mirror.retry_timeout())

            mirror.handle_event("Event 'change' on server #4294967295")
            self.assertEqual(mirror.retry_timeout(), 0.0)
            mirror.run_due()
            self.assertEqual((len(calls), mirror.retry_delay), (5, 1))

    def _fake_pipewire(self, initial_modules=None):
        next_id = [100]
        modules = dict(initial_modules or {})
        transport = {"sink": "alsa_output.pci-0", "source": "alsa_input.pci-0"}
        defaults = {"sink": None, "source": None}
        calls = []

        def pactl(*arguments, check=True):
            calls.append(arguments)
            command = arguments[0]
            if arguments == ("list", "short", "modules"):
                return "\n".join(f"{mid}\t{mod}\t{args}" for mid, (mod, args) in modules.items())
            if arguments == ("list", "short", "sinks"):
                sinks = [f"1\t{transport['sink']}"]
                for mid, (mod, args) in modules.items():
                    if mod == "module-remap-sink":
                        name = next(a.split("=", 1)[1] for a in args.split() if a.startswith("sink_name="))
                        sinks.append(f"{mid}\t{name}")
                return "\n".join(sinks)
            if arguments == ("list", "short", "sources"):
                sources = [f"2\t{transport['source']}", f"3\t{transport['sink']}.monitor"]
                for mid, (mod, args) in modules.items():
                    if mod == "module-remap-source":
                        name = next(a.split("=", 1)[1] for a in args.split() if a.startswith("source_name="))
                        sources.append(f"{mid}\t{name}")
                return "\n".join(sources)
            if command == "load-module":
                mid = str(next_id[0])
                next_id[0] += 1
                modules[mid] = (arguments[1], " ".join(arguments[2:]))
                return mid
            if command == "unload-module":
                modules.pop(arguments[1], None)
                return ""
            if command == "set-default-sink":
                defaults["sink"] = arguments[1]
                return ""
            if command == "set-default-source":
                defaults["source"] = arguments[1]
                return ""
            if command == "get-default-sink":
                return defaults["sink"] or "@DEFAULT_SINK@"
            if command == "get-default-source":
                return defaults["source"] or "@DEFAULT_SOURCE@"
            raise AssertionError(f"unexpected pactl call: {arguments!r}")

        return pactl, modules, transport, defaults, calls

    # Adding, removing or renaming one Mac device must leave unaffected sinks
    # and sources loaded so WirePlumber does not pause active playback (#422).
    def test_catalog_change_preserves_unaffected_endpoints(self):
        bridge = load(FILES / "usr/bin/omarchy-native-audio-bridge", "audio_bridge")
        pactl, modules, _, _, calls = self._fake_pipewire()
        mirror = bridge.PipeWireMirror(lambda message: None)

        speakers = {"deviceUID": "mac-speakers", "name": "MacBook Pro Speakers"}
        builtin_mic = {"deviceUID": "mac-mic", "name": "MacBook Pro Microphone"}
        iphone_mic = {"deviceUID": "iphone-mic", "name": "iPhone Microphone"}

        with mock.patch.object(bridge, "run_pactl", pactl):
            mirror.apply({
                "type": "catalog",
                "outputs": [speakers],
                "inputs": [builtin_mic],
                "selectedOutputUID": None,
                "selectedInputUID": None,
            })
            initial_ids = dict(modules)
            self.assertEqual(len(initial_ids), 4)

            # Adding an unrelated input loads only that input and unloads nothing.
            calls.clear()
            mirror.apply({
                "type": "catalog",
                "outputs": [speakers],
                "inputs": [builtin_mic, iphone_mic],
                "selectedOutputUID": None,
                "selectedInputUID": None,
            })
            unloads = [c for c in calls if c[0] == "unload-module"]
            loads = [c for c in calls if c[0] == "load-module"]
            self.assertEqual(unloads, [])
            self.assertEqual(len(loads), 1)
            self.assertEqual(loads[0][1], "module-remap-source")
            for mid, spec in initial_ids.items():
                self.assertEqual(modules.get(mid), spec)
            iphone_id = next(mid for mid in modules if mid not in initial_ids)

            # Removing that input unloads only it and loads nothing.
            calls.clear()
            mirror.apply({
                "type": "catalog",
                "outputs": [speakers],
                "inputs": [builtin_mic],
                "selectedOutputUID": None,
                "selectedInputUID": None,
            })
            unloads = [c for c in calls if c[0] == "unload-module"]
            loads = [c for c in calls if c[0] == "load-module"]
            self.assertEqual(unloads, [("unload-module", iphone_id)])
            self.assertEqual(loads, [])
            self.assertEqual(modules, initial_ids)

            # Renaming one output replaces only that output's module.
            speakers_name = bridge.endpoint_name("output", "mac-speakers")
            speakers_id = next(mid for mid, (_, args) in modules.items() if f"sink_name={speakers_name}" in args)
            calls.clear()
            mirror.apply({
                "type": "catalog",
                "outputs": [{"deviceUID": "mac-speakers", "name": "Built-in Speakers"}],
                "inputs": [builtin_mic],
                "selectedOutputUID": None,
                "selectedInputUID": None,
            })
            unloads = [c for c in calls if c[0] == "unload-module"]
            loads = [c for c in calls if c[0] == "load-module"]
            self.assertEqual(unloads, [("unload-module", speakers_id)])
            self.assertEqual(len(loads), 1)
            self.assertIn("Built-in Speakers", " ".join(loads[0]))
            for mid, spec in initial_ids.items():
                if mid != speakers_id:
                    self.assertEqual(modules.get(mid), spec)

    def test_reconcile_recovers_missing_module_and_cleans_stale_ones(self):
        bridge = load(FILES / "usr/bin/omarchy-native-audio-bridge", "audio_bridge")
        stale = {"55": ("module-remap-sink", "master=alsa_output.pci-0 sink_name=omarchy_host_output_stale")}
        pactl, modules, transport, _, calls = self._fake_pipewire(initial_modules=stale)
        sent = []
        mirror = bridge.PipeWireMirror(sent.append)
        catalog = {
            "type": "catalog",
            "outputs": [{"deviceUID": "mac-speakers", "name": "MacBook Pro Speakers"}],
            "inputs": [{"deviceUID": "mac-mic", "name": "MacBook Pro Microphone"}],
            "selectedOutputUID": None,
            "selectedInputUID": None,
        }

        with mock.patch.object(bridge, "run_pactl", pactl):
            mirror.apply(catalog)
            self.assertNotIn("55", modules)
            self.assertEqual(len(modules), 4)

            # Lose one module externally: only the missing endpoint is reloaded.
            speakers_name = bridge.endpoint_name("output", "mac-speakers")
            speakers_id = next(mid for mid, (_, args) in modules.items() if f"sink_name={speakers_name}" in args)
            surviving = {mid: spec for mid, spec in modules.items() if mid != speakers_id}
            modules.pop(speakers_id)

            mirror.handle_event(f"Event 'remove' on module #{speakers_id}")
            mirror.run_pending()
            self.assertEqual(sent, [{"type": "get-catalog"}])

            calls.clear()
            mirror.apply(catalog)
            self.assertEqual([c for c in calls if c[0] == "unload-module"], [])
            loads = [c for c in calls if c[0] == "load-module"]
            self.assertEqual(len(loads), 1)
            self.assertIn(f"sink_name={speakers_name}", " ".join(loads[0]))
            for mid, spec in surviving.items():
                self.assertEqual(modules.get(mid), spec)

            # Transport sink change reloads outputs only; inputs stay untouched.
            input_ids = {mid: spec for mid, spec in modules.items() if spec[0] == "module-remap-source"}
            output_ids = {mid for mid, spec in modules.items() if spec[0] == "module-remap-sink"}
            transport["sink"] = "alsa_output.pci-1"
            mirror.inventory = None
            calls.clear()
            mirror.apply(catalog)
            self.assertEqual({c[1] for c in calls if c[0] == "unload-module"}, output_ids)
            for mid, spec in input_ids.items():
                self.assertEqual(modules.get(mid), spec)
            for mid, (mod, args) in modules.items():
                if mod == "module-remap-sink":
                    self.assertIn("master=alsa_output.pci-1", args)

    def test_retry_recreates_missing_endpoint_after_failed_reconcile(self):
        bridge = load(FILES / "usr/bin/omarchy-native-audio-bridge", "audio_bridge")
        pactl, modules, _, _, calls = self._fake_pipewire()
        fail_next_load = [False]

        def flaky_pactl(*arguments, check=True):
            if arguments[0] == "load-module" and fail_next_load[0]:
                fail_next_load[0] = False
                raise RuntimeError("pactl load-module: timed out")
            return pactl(*arguments, check=check)

        mirror = bridge.PipeWireMirror(lambda message: None)
        catalog = {
            "type": "catalog",
            "outputs": [{"deviceUID": "mac-speakers", "name": "MacBook Pro Speakers"}],
            "inputs": [{"deviceUID": "mac-mic", "name": "MacBook Pro Microphone"}],
            "selectedOutputUID": None,
            "selectedInputUID": None,
        }

        with mock.patch.object(bridge, "run_pactl", flaky_pactl):
            mirror.apply(catalog)
            speakers_name = bridge.endpoint_name("output", "mac-speakers")
            speakers_id = next(mid for mid, (_, args) in modules.items() if f"sink_name={speakers_name}" in args)
            surviving = {mid: spec for mid, spec in modules.items() if mid != speakers_id}
            modules.pop(speakers_id)

            fail_next_load[0] = True
            with self.assertRaises(RuntimeError):
                mirror.apply(catalog)
            self.assertNotIn(speakers_name, mirror.endpoints)
            self.assertIsNone(mirror.inventory)

            calls.clear()
            mirror.apply(catalog)
            self.assertEqual([c for c in calls if c[0] == "unload-module"], [])
            loads = [c for c in calls if c[0] == "load-module"]
            self.assertEqual(len(loads), 1)
            self.assertIn(f"sink_name={speakers_name}", " ".join(loads[0]))
            self.assertIn(speakers_name, mirror.endpoints)
            self.assertEqual(len(modules), 4)
            for mid, spec in surviving.items():
                self.assertEqual(modules.get(mid), spec)


class ClipboardBridge(unittest.TestCase):
    PORT_FD, WATCH_FD = 1000, 1001

    def run_bridge(self, bridge, port_chunks, watch_chunks=()):
        pending = {self.PORT_FD: list(port_chunks), self.WATCH_FD: list(watch_chunks)}
        copied, sent = [], bytearray()
        watcher = mock.Mock()
        watcher.stdout.fileno.return_value = self.WATCH_FD
        watcher.poll.return_value = None

        def select(fds, *_):
            if pending[self.WATCH_FD]:
                return [self.WATCH_FD], [], []
            return [self.PORT_FD], [], []

        def read(fd, _size):
            return pending[fd].pop(0) if pending[fd] else b""

        def write(fd, data):
            sent.extend(data)
            return len(data)

        with mock.patch.dict(os.environ, {"WAYLAND_DISPLAY": "wayland-1"}), \
             mock.patch.object(bridge.shutil, "which", return_value="/usr/bin/true"), \
             mock.patch.object(bridge, "open_port", return_value=self.PORT_FD), \
             mock.patch.object(bridge.subprocess, "Popen", return_value=watcher), \
             mock.patch.object(bridge.select, "select", select), \
             mock.patch.object(bridge.os, "read", read), \
             mock.patch.object(bridge.os, "write", write), \
             mock.patch.object(bridge.os, "set_blocking"), \
             mock.patch.object(bridge.os, "close"), \
             mock.patch.object(bridge, "wl_copy", lambda mime, payload: copied.append((mime, bytes(payload)))), \
             mock.patch.object(bridge.sys, "argv", ["omarchy-native-clipboard-bridge"]):
            with self.assertRaises(RuntimeError) as raised:
                bridge.main()
        self.assertEqual((pending[self.PORT_FD], pending[self.WATCH_FD]), ([], []))
        return str(raised.exception), copied, bytes(sent)

    def split_across_the_limit(self, bridge, first, second):
        tail = 10
        crossing = first[-tail:] + second[:5000]
        self.assertGreater(len(first) + 5000, bridge.MAX_LINE_BYTES)
        self.assertLess(len(first), bridge.MAX_LINE_BYTES)
        head = first[:-tail]
        return [head[i:i + 65536] for i in range(0, len(head), 65536)] + [crossing, second[5000:]]

    def test_applies_a_largest_host_message_that_shares_a_read_with_the_next(self):
        bridge = load(FILES / "usr/bin/omarchy-native-clipboard-bridge", "clipboard_bridge")
        largest = b"a" * bridge.MAX_PAYLOAD_BYTES
        following = b"b" * 5000
        chunks = self.split_across_the_limit(
            bridge,
            bridge.encode_message(bridge.TEXT_FORMAT, largest),
            bridge.encode_message(bridge.TEXT_FORMAT, following),
        )
        error, copied, _ = self.run_bridge(bridge, chunks)
        self.assertEqual(error, "host clipboard bridge disconnected")
        self.assertEqual(copied, [(bridge.TEXT_FORMAT, largest), (bridge.TEXT_FORMAT, following)])

    def test_still_stops_on_a_host_line_over_the_limit(self):
        bridge = load(FILES / "usr/bin/omarchy-native-clipboard-bridge", "clipboard_bridge")
        line = b"x" * (bridge.MAX_LINE_BYTES + 1)
        error, copied, _ = self.run_bridge(bridge, [line[i:i + 65536] for i in range(0, len(line), 65536)])
        self.assertEqual(error, "host clipboard message exceeds the size limit")
        self.assertEqual(copied, [])

    def test_forwards_a_largest_guest_selection_that_shares_a_read_with_the_next(self):
        bridge = load(FILES / "usr/bin/omarchy-native-clipboard-bridge", "clipboard_bridge")
        largest = b"a" * bridge.MAX_PAYLOAD_BYTES
        following = b"b" * 5000
        first, second = (bridge.TEXT_FORMAT.encode() + b"\t" + base64.b64encode(payload) + b"\n"
                         for payload in (largest, following))
        _, _, sent = self.run_bridge(bridge, [], self.split_across_the_limit(bridge, first, second))
        messages = [json.loads(line) for line in sent.splitlines()]
        self.assertEqual([message["type"] for message in messages], ["sync", "clipboard", "clipboard"])
        self.assertEqual([base64.b64decode(message["data"]) for message in messages[1:]], [largest, following])


class ClockRecovery(unittest.TestCase):
    def recover(self, rtc_name):
        module = load(LIB / "guest-clock-recover", "guest_clock_recover")
        files = {"/run/try-omarchy/cmdline": "omarchy.qemu_virgl=1\n",
                 "/sys/class/rtc/rtc0/name": rtc_name,
                 "/sys/class/rtc/rtc0/since_epoch": "1792335311\n"}
        with mock.patch("os.geteuid", return_value=0), \
             mock.patch("pathlib.Path.read_text", autospec=True, side_effect=lambda p: files[str(p)]), \
             mock.patch("time.time", return_value=1792335311 - 3600), \
             mock.patch("time.monotonic", side_effect=[100, 100.1]), \
             mock.patch("time.clock_settime", create=True) as step, \
             mock.patch("subprocess.run") as run:
            result = module.recover()
            self.calls = [call.args[0][2:] for call in run.call_args_list]
            return result, step.called

    def test_steps_forward_from_the_pl031_under_either_driver(self):
        # UEFI boots reach the PL031 through firmware runtime services (#389).
        for name in ("rtc-pl031 9010000.pl031\n", "rtc-efi rtc-efi.0\n"):
            with self.subTest(name=name):
                self.assertEqual(self.recover(name), (True, True))

    def test_a_step_redraws_the_bar_clock_and_resyncs_ntp(self):
        self.recover("rtc-efi rtc-efi.0\n")
        self.assertEqual(self.calls, [["restart", "try-omarchy-clock-refresh.service"],
                                      ["try-restart", "systemd-timesyncd.service"]])

    def test_other_clocks_are_not_trusted(self):
        self.assertEqual(self.recover("rtc-cmos 00:01\n"), (False, False))
        self.assertEqual(self.calls, [])

    def test_the_refresh_runs_outside_the_recovery_sandbox(self):
        # runuser needs more than CAP_SYS_TIME, and the shell lives in ~.
        units = FILES / "usr/lib/systemd/system"
        recovery = (units / "try-omarchy-clock-recovery.service").read_text()
        self.assertIn("CapabilityBoundingSet=CAP_SYS_TIME", recovery)
        refresh = (units / "try-omarchy-clock-refresh.service").read_text()
        self.assertIn("ExecStart=/usr/lib/try-omarchy/clock-refresh --after-step\n", refresh)
        self.assertNotIn("CapabilityBoundingSet", refresh)
        self.assertNotIn("[Install]", refresh)  # started only by the recovery


class ClockRefresh(unittest.TestCase):
    def setUp(self):
        self.module = load(LIB / "clock-refresh", "clock_refresh")

    def run_main(self, arguments, now):
        events = []
        with mock.patch("time.time", return_value=now):
            self.module.main(arguments, refresh=lambda: events.append("refresh"),
                             sleep=lambda seconds: events.append(round(seconds, 2)))
        return events

    def test_a_refresh_after_a_step_repeats_on_the_next_minute(self):
        # The bar's SystemClock may still be armed for a minute from before
        # the step; the second redraw covers the one minute it can miss.
        self.assertEqual(self.run_main(["--after-step"], 1792335311.5), ["refresh", 48.75, "refresh"])
        self.assertEqual(self.run_main(["--after-step"], 1792335359.9), ["refresh", 0.35, "refresh"])

    def test_a_plain_refresh_redraws_once(self):
        self.assertEqual(self.run_main([], 1792335311.5), ["refresh"])
        with self.assertRaises(SystemExit):
            self.run_main(["--now"], 1792335311.5)


class Power(unittest.TestCase):
    def test_sleep_uses_omarchys_own_off_switch(self):
        # bin/omarchy-sleep-disabled tests for exactly this file; the System
        # menu then hides Suspend and Hibernate.
        conf = FILES / "etc/systemd/sleep.conf.d/omarchy-sleep-disabled.conf"
        parser = configparser.ConfigParser()
        parser.optionxform = str
        parser.read(conf)
        self.assertEqual(dict(parser["Sleep"]), {"AllowSuspend": "no", "AllowHibernation": "no",
                                                 "AllowSuspendThenHibernate": "no", "AllowHybridSleep": "no"})
        self.assertIn("'etc/systemd/sleep.conf.d/omarchy-sleep-disabled.conf'", (PACKAGE / "PKGBUILD").read_text())

    def test_ntp_is_enabled_on_install_and_once_on_upgrade(self):
        install = (PACKAGE / "try-omarchy.install").read_text()
        self.assertIn("systemctl enable --now systemd-timesyncd.service", install)
        post_install = install[install.index("post_install()"):install.index("post_upgrade()")]
        post_upgrade = install[install.index("post_upgrade()"):]
        self.assertIn("_enable_ntp", post_install)
        self.assertIn('if [ "$(vercmp "$2" 0.1.0-13)" -lt 0 ]; then\n    _enable_ntp', post_upgrade)

    def test_upgrade_from_before_the_cutouts_reruns_host_config(self):
        # The boot that upgrades an older VM ran the old host-config, which
        # wrote no cutouts; the desktop starts after the upgrade.
        with tempfile.TemporaryDirectory() as directory:
            tmp = Path(directory)
            log = tmp / "calls"
            (tmp / "systemctl").write_text('#!/bin/bash\nprintf "%s\\n" "$*" >>"$TEST_LOG"\n')
            (tmp / "vercmp").write_text('#!/usr/bin/python3\nimport re, sys\n'
                                        'a, b = (tuple(map(int, re.split(r"[.-]", v))) for v in sys.argv[1:3])\n'
                                        'print((a > b) - (a < b))\n')
            for tool in ("systemctl", "vercmp"):
                (tmp / tool).chmod(0o755)
            for old, restarted in (("0.1.0-27", True), ("0.1.0-38", True), ("0.1.0-39", False)):
                log.write_text("")
                subprocess.run(["/bin/bash", "-c", 'source "$1"; post_upgrade 0.1.0-39 "$2"', "bash",
                                str(PACKAGE / "try-omarchy.install"), old], check=True, env={
                    **os.environ, "PATH": f"{tmp}:{os.environ['PATH']}", "TEST_LOG": str(log)})
                self.assertEqual("try-restart try-omarchy-host-config.service" in log.read_text().splitlines(),
                                 restarted, old)
        unit = (PACKAGE / "files/usr/lib/systemd/system/try-omarchy-host-config.service").read_text()
        self.assertIn("RemainAfterExit=yes", unit)
        install = (PACKAGE / "files/usr/lib/systemd/system/try-omarchy-package-install.service").read_text()
        self.assertIn("Before=display-manager.service", install)


class ScreenRecording(unittest.TestCase):
    def test_wf_recorder_is_the_fallback_for_virgl(self):
        # gpu-screen-recorder refuses VirGL; Omarchy falls back to wf-recorder.
        recipe = (PACKAGE / "PKGBUILD").read_text()
        self.assertIn("'wf-recorder: screen recording", recipe)
        factory = (PACKAGE.parent.parent / "factory/build-image.sh").read_text()
        self.assertIn("bsdtar -xOf \"$package\" .PKGINFO | sed -n 's/^optdepend = ", factory)
        self.assertIn('target_install "${optional[@]}"', factory)


class Dependencies(unittest.TestCase):
    def test_upgrades_inside_a_vm_need_no_new_downloads(self):
        # The app upgrades this package at boot, possibly offline or with a
        # stale database. Every hard dependency is in the factory image
        # already; new needs go to optdepends, which the factory installs.
        recipe = (PACKAGE / "PKGBUILD").read_text()
        block = recipe[recipe.index("depends=(\n"):]
        names = re.findall(r"'([^']+)'", block[:block.index(")")])
        self.assertEqual(names, ["bash", "dkms", "fcitx5-chewing", "fcitx5-hangul", "fcitx5-mozc", "gtk3",
                                 "linux-omarchy-headers", "noto-fonts-cjk", "openssl", "polkit", "python",
                                 "python-gobject", "systemd", "v4l2loopback-dkms"])


class PowerKey(unittest.TestCase):
    def test_app_shutdown_powers_off_after_omarchys_ignore_default(self):
        dropin = FILES / "usr/lib/systemd/logind.conf.d/90-try-omarchy-power-key.conf"
        self.assertIn("HandlePowerKey=poweroff", dropin.read_text())
        # Omarchy's 10-ignore-power-button.conf sorts first, so this one wins.
        self.assertGreater(dropin.name, "10-ignore-power-button.conf")
        self.assertIn("systemctl kill -s HUP systemd-logind.service", (PACKAGE / "try-omarchy.install").read_text())


class Recipe(unittest.TestCase):
    def test_battery_sources_and_backups_exist(self):
        recipe = (PACKAGE / "PKGBUILD").read_text()
        for name in ("dkms.conf", "Makefile", "try-omarchy-battery.c"):
            self.assertTrue((PACKAGE / "battery" / name).is_file(), name)
        for backup in re.findall(r"'(etc/[^']+)'", recipe):
            self.assertTrue((FILES / backup).is_file(), backup)
        self.assertNotIn("native-module", recipe)

    def test_build_copies_only_files_git_knows(self):
        build = (PACKAGE.parent / "build.sh").read_text()
        self.assertIn("git ls-files -z --cached --others --exclude-standard", build)
        self.assertNotIn("cp -r", build)

    def test_console_drop_in_keeps_the_screen_primary(self):
        text = (FILES / "etc/limine-entry-tool.d/50-try-omarchy-console.conf").read_text()
        line = next(line for line in text.splitlines() if line.startswith("KERNEL_CMDLINE[default]+="))
        consoles = re.findall(r"console=(\w+)", line)
        self.assertEqual(consoles, ["hvc0", "tty0"])
        self.assertIn("plymouth.ignore-serial-consoles", line)

    def test_initramfs_loads_virtio_gpu_for_plymouth(self):
        text = (FILES / "etc/mkinitcpio.conf.d/90-try-omarchy-vm.conf").read_text()
        self.assertIn("MODULES+=(virtio_gpu)", text.splitlines())
        self.assertIn("'etc/mkinitcpio.conf.d/90-try-omarchy-vm.conf'", (PACKAGE / "PKGBUILD").read_text())

    def test_cpu_drop_in_hides_sme_without_sve(self):
        # The M4 has SME but no SVE; QEMU under HVF cannot hide SME.
        text = (FILES / "etc/limine-entry-tool.d/50-try-omarchy-cpu.conf").read_text()
        lines = [line for line in text.splitlines() if line.startswith("KERNEL_CMDLINE[default]+=")]
        self.assertEqual(lines, ['KERNEL_CMDLINE[default]+=" arm64.nosme"'])
        self.assertIn("'etc/limine-entry-tool.d/50-try-omarchy-cpu.conf'", (PACKAGE / "PKGBUILD").read_text())

    def test_upgrade_rebuilds_limine_once_for_boot_changes(self):
        with tempfile.TemporaryDirectory() as directory:
            tmp = Path(directory)
            log = tmp / "calls"
            limine = tmp / "limine.conf"
            limine.write_text("")
            for name in ("limine-update", "systemctl"):
                (tmp / name).write_text(f'#!/bin/bash\nprintf "%s\\n" "{name} $*" >>"$TEST_LOG"\n')
                (tmp / name).chmod(0o755)
            for boot, expected in ((limine, ["limine-update "]), (tmp / "missing.conf", [])):
                log.write_text("")
                subprocess.run(["/bin/bash", "-c", 'source "$1"; _rebuild_limine "$2"', "bash",
                                str(PACKAGE / "try-omarchy.install"), boot], check=True,
                               env={**os.environ, "PATH": f"{tmp}:{os.environ['PATH']}", "TEST_LOG": str(log)})
                calls = [line for line in log.read_text().splitlines() if line.startswith("limine-update")]
                self.assertEqual(calls, expected, boot.name)
        install = (PACKAGE / "try-omarchy.install").read_text()
        self.assertIn('if [ "$(vercmp "$2" 0.1.0-40)" -lt 0 ]; then\n    _rebuild_limine\n', install)

    def test_chromium_takes_input_methods(self):
        self.assertIn("--enable-wayland-ime", (FILES / "etc/chromium-flags.conf").read_text().split())

BUILD_ID = "b6fa37cb3a8447379bea01a831cad782"
VM_ID = "92c693e8e7bc4e8c8089a97152e19dd9"
LIMINE_HEADER = "timeout: 1\nquiet: yes\ndefault_entry: 2\n"


def limine_os_entry(machine_id, kernels):
    return (f"/+Omarchy\n### This OS entry is auto-generated by limine-entry-tool\ncomment: Omarchy\n"
            f"comment: machine-id={machine_id} order-priority=50 \n" + "".join(kernels))


def limine_kernel(paths, name="linux-omarchy", protocol="linux"):
    return (f"  //{name}\n  ### This kernel entry is auto-generated by limine-entry-tool\n"
            f"  comment: Kernel version: 7.2.8-23-omarchy\n  comment: kernel-id={name} \n  protocol: {protocol}\n"
            + "".join(f"  {key}: {value}\n" for key, value in paths) + "  cmdline: root=PARTUUID=x rw\n")


FACTORY_KERNEL = limine_kernel([("module_path", f"boot():/{BUILD_ID}/linux-omarchy/initramfs#39330a"),
                                ("path", f"boot():/{BUILD_ID}/linux-omarchy/vmlinuz#cab69b")])
VM_KERNEL = limine_kernel([("path", "boot():/EFI/Linux/omarchy_linux-omarchy.efi#abcd")], protocol="efi")

# Removes a top-level entry by machine ID, as limine-entry-tool --remove-entry does.
REMOVE_ENTRY_STUB = r"""#!/usr/bin/env python3
import os, re, sys
log = open(os.environ["TEST_LOG"], "a")
log.write(" ".join(sys.argv[1:]) + "\n")
if os.environ.get("TEST_REMOVE_FAILS"):
    sys.exit(1)
assert sys.argv[1] == "--remove-entry", sys.argv
path = os.environ["TEST_CONF"]
text = open(path).read()
blocks = re.split(r"(?m)^(?=/[^/])", text)
kept = [b for b in blocks if not re.search(r"(?m)^comment: machine-id=" + sys.argv[2] + r"\b", b)]
open(path, "w").write("".join(kept))
"""


class FactoryBootEntry(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp())
        self.addCleanup(lambda: subprocess.run(["rm", "-rf", str(self.tmp)], check=True))
        self.root = self.tmp / "root"
        self.bin = self.tmp / "bin"
        self.bin.mkdir()
        stub = self.bin / "limine-entry-tool"
        stub.write_text(REMOVE_ENTRY_STUB)
        stub.chmod(0o755)
        self.log = self.tmp / "calls"
        self.log.write_text("")
        for relative, text in (("etc/machine-id", VM_ID + "\n"),
                               ("etc/default/limine", 'ESP_PATH="/boot"\nENABLE_UKI=yes\n'),
                               ("var/lib/omarchy/image/target.booted",
                                "format=1\nplatform=aarch64\nbuilder=try-omarchy-upstream\nchannel=edge\n"),
                               (f"boot/{BUILD_ID}/linux-omarchy/vmlinuz", "old kernel"),
                               (f"boot/{BUILD_ID}/linux-omarchy/initramfs", "old initramfs"),
                               ("boot/EFI/Linux/omarchy_linux-omarchy.efi", "new kernel"),
                               (f"boot/{VM_ID}/linux-omarchy/vmlinuz", "new kernel")):
            path = self.root / relative
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(text)
        self.boot = self.root / "boot"
        self.conf = self.boot / "limine.conf"
        self.write_conf(limine_os_entry(BUILD_ID, [FACTORY_KERNEL]), limine_os_entry(VM_ID, [VM_KERNEL]))

    def write_conf(self, *entries):
        self.conf.write_text(LIMINE_HEADER + "\n" + "\n".join(entries))

    def run_script(self, **extra):
        env = {"PATH": f"{self.bin}:{os.environ['PATH']}", "TRY_OMARCHY_ROOT": str(self.root),
               "TEST_LOG": str(self.log), "TEST_CONF": str(self.conf), **extra}
        return run(LIB / "factory-boot-entry", env=env)

    def calls(self):
        return self.log.read_text().splitlines()

    def machine_ids(self):
        return re.findall(r"(?m)^comment: machine-id=([0-9a-f]+)", self.conf.read_text())

    def test_removes_the_factory_builds_entry_and_kernel(self):
        result = self.run_script()
        self.assertEqual(self.calls(), [f"--remove-entry {BUILD_ID}"])
        self.assertEqual(self.machine_ids(), [VM_ID])
        self.assertFalse((self.boot / BUILD_ID).exists())
        self.assertTrue((self.boot / VM_ID / "linux-omarchy/vmlinuz").is_file())
        self.assertTrue((self.boot / "EFI/Linux/omarchy_linux-omarchy.efi").is_file())
        self.assertIn(BUILD_ID, result.stdout)
        self.log.write_text("")
        self.run_script()
        self.assertEqual(self.calls(), [])

    def test_waits_for_this_machines_own_entry(self):
        # First boot before Omarchy's setup: the factory's entry is the only one.
        self.write_conf(limine_os_entry(BUILD_ID, [FACTORY_KERNEL]))
        self.run_script()
        self.write_conf(limine_os_entry(BUILD_ID, [FACTORY_KERNEL]), limine_os_entry(VM_ID, []))
        self.run_script()
        self.assertEqual(self.calls(), [])
        self.assertEqual(self.machine_ids(), [BUILD_ID, VM_ID])
        self.assertTrue((self.boot / BUILD_ID / "linux-omarchy/vmlinuz").is_file())

    def test_only_in_a_vm_from_the_factory_image(self):
        (self.root / "var/lib/omarchy/image/target.booted").write_text("format=1\nplatform=aarch64\n")
        self.run_script()
        self.assertEqual(self.calls(), [])
        (self.root / "var/lib/omarchy/image/target.booted").rename(self.root / "var/lib/omarchy/image/target")
        self.run_script()
        self.assertEqual(self.calls(), [])
        (self.root / "var/lib/omarchy/image/target").write_text("format=1\nbuilder=try-omarchy-upstream\n")
        self.run_script()
        self.assertEqual(self.calls(), [f"--remove-entry {BUILD_ID}"])

    def test_follows_the_configured_esp(self):
        (self.root / "etc/default/limine").write_text("ESP_PATH=/efi\n")
        self.boot.rename(self.root / "efi")
        self.boot = self.root / "efi"
        self.conf = self.boot / "limine.conf"
        self.run_script()
        self.assertEqual(self.machine_ids(), [VM_ID])
        self.assertFalse((self.boot / BUILD_ID).exists())

    def test_leaves_entries_that_are_not_the_factorys_alone(self):
        other = "0123456789abcdef0123456789abcdef"
        cases = {
            "snapshots": limine_os_entry(BUILD_ID, [FACTORY_KERNEL, "  //Snapshots\n    comment: 1\n"]),
            "two kernels": limine_os_entry(BUILD_ID, [FACTORY_KERNEL, limine_kernel(
                [("path", f"boot():/{BUILD_ID}/linux-omarchy/vmlinuz#cab69b")], name="linux-omarchy-fallback")]),
            "another kernel": limine_os_entry(BUILD_ID, [limine_kernel(
                [("path", f"boot():/{BUILD_ID}/linux-lts/vmlinuz#cab69b")], name="linux-lts")]),
            "another UKI": limine_os_entry(BUILD_ID, [limine_kernel(
                [("path", "boot():/EFI/Linux/arch-linux.efi#abcd")], protocol="efi")]),
            "a UKI as a module": limine_os_entry(BUILD_ID, [limine_kernel(
                [("module_path", "boot():/EFI/Linux/omarchy_linux-omarchy.efi#abcd")], protocol="efi")]),
            "a path in capitals": limine_os_entry(BUILD_ID, [FACTORY_KERNEL + "  MODULE_PATH: boot():/unrelated/initramfs\n"]),
            "unindented snapshots": limine_os_entry(BUILD_ID, [FACTORY_KERNEL, (
                f"//+Snapshots\n///Snapshot 1\nprotocol: linux\npath: boot():/{BUILD_ID}/linux-omarchy/vmlinuz\n")]),
            "another directory": limine_os_entry(BUILD_ID, [limine_kernel(
                [("path", f"boot():/{other}/linux-omarchy/vmlinuz#cab69b")])]),
            "no kernel": limine_os_entry(BUILD_ID, []),
        }
        for name, entry in cases.items():
            with self.subTest(name):
                self.log.write_text("")
                self.write_conf(entry, limine_os_entry(VM_ID, [VM_KERNEL]))
                self.run_script()
                self.assertEqual(self.calls(), [])
                self.assertEqual(self.machine_ids(), [BUILD_ID, VM_ID])
                self.assertTrue((self.boot / BUILD_ID / "linux-omarchy/vmlinuz").is_file())

    def test_leaves_a_directory_holding_more_than_the_factorys_kernel(self):
        for extra in ("limine_history/vmlinuz", "linux-omarchy/notes", "linux-omarchy/vmlinuz.bak/x"):
            with self.subTest(extra):
                self.log.write_text("")
                path = self.boot / BUILD_ID / extra
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_text("x")
                self.run_script()
                self.assertEqual(self.calls(), [])
                self.assertEqual(self.machine_ids(), [BUILD_ID, VM_ID])
                self.assertTrue(path.is_file())
                subprocess.run(["rm", "-rf", str(self.boot / BUILD_ID / extra.split("/")[0])], check=True)
                (self.boot / BUILD_ID / "linux-omarchy").mkdir(exist_ok=True)
                (self.boot / BUILD_ID / "linux-omarchy/vmlinuz").write_text("old kernel")

    def test_removes_a_factory_entry_that_boots_the_shared_uki(self):
        # Newer factories build the UKI that the VM's own entry later rebuilds.
        self.write_conf(limine_os_entry(BUILD_ID, [VM_KERNEL]), limine_os_entry(VM_ID, [VM_KERNEL]))
        self.run_script()
        self.assertEqual(self.calls(), [f"--remove-entry {BUILD_ID}"])
        self.assertEqual(self.machine_ids(), [VM_ID])
        self.assertTrue((self.boot / "EFI/Linux/omarchy_linux-omarchy.efi").is_file())

    def test_keeps_entries_without_a_machine_id(self):
        # FIND_BOOTLOADERS adds the firmware's fallback loader as its own entry.
        fallback = "/EFI fallback\n  protocol: efi\n  path: boot():/EFI/BOOT/BOOTAA64.EFI\n"
        self.write_conf(fallback, limine_os_entry(BUILD_ID, [VM_KERNEL]), limine_os_entry(VM_ID, [VM_KERNEL]))
        self.run_script()
        self.assertEqual(self.machine_ids(), [VM_ID])
        self.assertIn("/EFI fallback\n", self.conf.read_text())

    def test_ignores_indentation_as_limine_does(self):
        flat = "\n".join(line.lstrip() for line in limine_os_entry(BUILD_ID, [FACTORY_KERNEL]).splitlines()) + "\n"
        self.write_conf(flat, limine_os_entry(VM_ID, [VM_KERNEL]))
        self.run_script()
        self.assertEqual(self.machine_ids(), [VM_ID])

    def test_keeps_the_factory_entry_until_this_machines_kernel_is_there(self):
        uki = self.boot / "EFI/Linux/omarchy_linux-omarchy.efi"
        for name, own, prepare in (
            ("missing UKI", limine_os_entry(VM_ID, [VM_KERNEL]), lambda: uki.unlink()),
            ("empty UKI", limine_os_entry(VM_ID, [VM_KERNEL]), lambda: uki.write_text("")),
            ("modules only", limine_os_entry(VM_ID, [limine_kernel(
                [("module_path", "boot():/EFI/Linux/omarchy_linux-omarchy.efi#abcd")])]), lambda: None),
            ("outside the ESP", limine_os_entry(VM_ID, [limine_kernel(
                [("path", "boot():/../root/vmlinuz")])]), lambda: None),
            ("two entries", limine_os_entry(VM_ID, [VM_KERNEL]) + "\n" + limine_os_entry(VM_ID, [VM_KERNEL]),
             lambda: None),
            ("a space in the path", limine_os_entry(VM_ID, [limine_kernel(
                [("path", "boot():/EFI/Linux/omarchy_linux-omarchy.efi missing.efi")], protocol="efi")]), lambda: None),
            ("a missing module in capitals", limine_os_entry(VM_ID, [limine_kernel(
                [("path", "boot():/EFI/Linux/omarchy_linux-omarchy.efi"),
                 ("MODULE_PATH", f"boot():/{VM_ID}/linux-omarchy/missing-initramfs")])]), lambda: None),
        ):
            with self.subTest(name):
                self.log.write_text("")
                uki.write_text("new kernel")
                self.write_conf(limine_os_entry(BUILD_ID, [FACTORY_KERNEL]), own)
                prepare()
                self.run_script()
                self.assertEqual(self.calls(), [])
                self.assertIn(BUILD_ID, self.machine_ids())
                self.assertTrue((self.boot / BUILD_ID / "linux-omarchy/vmlinuz").is_file())

    def test_never_touches_this_machines_entry_or_directory(self):
        self.write_conf(limine_os_entry(VM_ID, [limine_kernel(
            [("path", f"boot():/{VM_ID}/linux-omarchy/vmlinuz#cab69b")])]))
        self.run_script()
        self.assertEqual(self.calls(), [])
        self.assertTrue((self.boot / VM_ID / "linux-omarchy/vmlinuz").is_file())

    def test_removes_the_entry_when_its_kernel_is_already_gone(self):
        subprocess.run(["rm", "-rf", str(self.boot / BUILD_ID)], check=True)
        self.run_script()
        self.assertEqual(self.machine_ids(), [VM_ID])

    def test_removes_a_factory_directory_no_entry_uses(self):
        self.write_conf(limine_os_entry(VM_ID, [VM_KERNEL]))
        self.run_script()
        self.assertEqual(self.calls(), [])
        self.assertFalse((self.boot / BUILD_ID).exists())

    def test_keeps_the_kernel_when_the_entry_stays(self):
        self.run_script(TEST_REMOVE_FAILS="1")
        self.assertEqual(self.machine_ids(), [BUILD_ID, VM_ID])
        self.assertTrue((self.boot / BUILD_ID / "linux-omarchy/vmlinuz").is_file())

    def test_runs_after_first_boot_setup_and_once_on_upgrade(self):
        drop_in = (FILES / "usr/lib/systemd/system/omarchy-provision-owner.service.d/10-try-omarchy-native.conf")
        self.assertIn("\nExecStartPost=-/usr/lib/try-omarchy/factory-boot-entry\n", drop_in.read_text())
        install = (PACKAGE / "try-omarchy.install").read_text()
        self.assertIn('if [ "$(vercmp "$2" 0.1.0-42)" -lt 0 ]; then\n    _remove_factory_boot_entry\n', install)
        self.assertTrue(os.access(LIB / "factory-boot-entry", os.X_OK))


class InputInit(unittest.TestCase):
    STOCK = ("# Omarchy binds Super+I.\n[Hotkey/TriggerKeys]\n0=Zenkaku_Hankaku\n1=Hangul\n\n"
             "[Hotkey/ActivateKeys]\n0=Henkan\n\n[Hotkey/DeactivateKeys]\n0=Muhenkan\n\n"
             "[Behavior]\nActiveByDefault=False\n")

    def setUp(self):
        self.module = load(FILES / "usr/bin/try-omarchy-input-init", "input_init")
        self.tmp = Path(tempfile.mkdtemp())
        self.config = self.tmp / "fcitx5/config"
        self.marker = self.tmp / "state/try-omarchy/fcitx-jis-v1"
        self.stock = self.tmp / "stock"
        self.stock.write_text(self.STOCK)

    def init(self, cmdline="omarchy.qemu_virgl=1 tryomarchy.keyboard=jis"):
        return self.module.initialize(self.config, self.marker, cmdline, self.stock)

    def test_maps_kana_and_eisu_once(self):
        self.config.parent.mkdir()
        self.config.write_text(self.STOCK)
        self.assertTrue(self.init())
        sections = {name: self.module.section_values(self.config.read_text(), name)
                    for name in ("Hotkey/TriggerKeys", "Hotkey/ActivateKeys", "Hotkey/DeactivateKeys")}
        self.assertEqual(sections, {"Hotkey/TriggerKeys": ["Zenkaku_Hankaku"],
                                    "Hotkey/ActivateKeys": ["Henkan", "Hangul"],
                                    "Hotkey/DeactivateKeys": ["Muhenkan", "Hangul_Hanja"]})
        self.assertIn("ConsumeRedundantActivateKeys=True", self.config.read_text())
        self.assertIn("ActiveByDefault=False", self.config.read_text())
        self.config.write_text("edited\n")
        self.assertFalse(self.init())
        self.assertEqual(self.config.read_text(), "edited\n")

    def test_seeds_from_omarchy_when_missing_and_ignores_other_keyboards(self):
        self.assertFalse(self.init("tryomarchy.keyboard=ansi"))
        self.assertFalse(self.config.exists())
        self.assertTrue(self.init())
        self.assertIn("0=Henkan\n1=Hangul\n", self.config.read_text())

    def mode_keys(self):
        return self.module.initialize_mode_keys(self.config, self.tmp / "state/try-omarchy/fcitx-mode-keys-v1")

    def test_adds_the_mac_switch_keys_to_an_older_profile_once(self):
        self.config.parent.mkdir()
        self.config.write_text("[Hotkey/TriggerKeys]\n0=Control+space\n\n[Hotkey/ActivateKeys]\n0=Hangul_Hanja\n\n"
                               "[Behavior]\nActiveByDefault=False\n")
        self.assertTrue(self.mode_keys())
        text = self.config.read_text()
        self.assertEqual(self.module.section_values(text, "Hotkey/ActivateKeys"), ["Hangul_Hanja", "Henkan"])
        self.assertEqual(self.module.section_values(text, "Hotkey/DeactivateKeys"), ["Muhenkan"])
        self.assertEqual(self.module.section_values(text, "Hotkey/TriggerKeys"), ["Control+space"])
        self.assertIn("ActiveByDefault=False", text)
        self.config.write_text("[Hotkey/ActivateKeys]\n0=Hangul_Hanja\n")
        self.assertFalse(self.mode_keys())
        self.assertEqual(self.config.read_text(), "[Hotkey/ActivateKeys]\n0=Hangul_Hanja\n")

    def test_leaves_current_profiles_and_waits_for_a_missing_one(self):
        self.assertFalse(self.mode_keys())
        self.assertFalse(self.config.exists())
        self.config.parent.mkdir()
        self.config.write_text(self.STOCK)
        self.assertTrue(self.mode_keys())
        self.assertEqual(self.config.read_text(), self.STOCK)


class TimeZone(unittest.TestCase):
    def setUp(self):
        self.module = load(FILES / "usr/bin/try-omarchy-timezone", "timezone")
        self.tmp = Path(tempfile.mkdtemp())
        self.zoneinfo = self.tmp / "zoneinfo"
        for zone in ("Asia/Tokyo", "Europe/Lisbon", "UTC"):
            (self.zoneinfo / zone).parent.mkdir(parents=True, exist_ok=True)
            (self.zoneinfo / zone).write_text(zone)
        self.localtime = self.tmp / "localtime"
        self.state = self.tmp / "timezone.json"

    def link(self, zone):
        self.localtime.unlink(missing_ok=True)
        self.localtime.symlink_to(self.zoneinfo / zone)

    def sync(self, zone, preserve=True):
        return self.module.synchronize(zone, state_path=self.state, localtime=self.localtime,
                                       zoneinfo=self.zoneinfo, apply=lambda target: self.link(
                                           target.relative_to(self.zoneinfo).as_posix()),
                                       preserve_existing=preserve)

    def mode(self):
        return json.loads(self.state.read_text())["mode"]

    def test_keeping_the_mac_zone_in_setup_follows_the_mac(self):
        self.link("Asia/Tokyo")  # Same as macOS, the setup form's default
        self.assertFalse(self.sync("Asia/Tokyo"))
        self.assertEqual(self.mode(), "auto")
        self.assertTrue(self.sync("Europe/Lisbon"))  # the Mac moved
        self.assertEqual(self.localtime.resolve(), (self.zoneinfo / "Europe/Lisbon").resolve())

    def test_another_zone_in_setup_is_manual(self):
        self.link("UTC")
        self.sync("Asia/Tokyo")
        self.assertEqual(self.mode(), "manual")
        self.assertFalse(self.sync("Europe/Lisbon"))
        self.assertEqual(self.localtime.resolve(), (self.zoneinfo / "UTC").resolve())

    def test_a_mac_wake_checks_the_clock_and_nothing_else(self):
        recovered = []
        with mock.patch.object(self.module, "follow") as follow:
            self.module.handle({"type": "wake"}, recover=lambda: recovered.append(True))
            follow.assert_not_called()
        self.assertEqual(recovered, [True])
        for message in ({"type": "wake", "zone": "UTC"}, {"type": "wake", "time": 1792335311},
                        {"type": "clock"}, ["wake"]):
            with self.subTest(message=message), self.assertRaises(ValueError):
                self.module.handle(message, recover=lambda: recovered.append(message))
        self.assertEqual(recovered, [True])

    def test_mode_is_readable_by_the_desktop_picker(self):
        self.link("Asia/Tokyo")
        self.sync("Asia/Tokyo")
        self.assertEqual(stat.S_IMODE(self.state.stat().st_mode), 0o644)
        self.assertEqual(self.module.current_mode(self.state), "follow")
        self.link("UTC")
        self.sync("Asia/Tokyo")
        self.assertEqual(self.module.current_mode(self.state), "fixed")
        self.assertEqual(self.module.current_mode(self.tmp / "missing.json"), "follow")

    def test_mac_zone_comes_from_the_launch_until_the_agent_runs(self):
        cmdline = self.tmp / "cmdline"
        cmdline.write_text("omarchy.qemu_virgl=1 tryomarchy.timezone=Asia/Tokyo\n")
        host = self.tmp / "host-timezone"
        self.assertEqual(self.module.mac_zone(host, cmdline), "Asia/Tokyo")
        self.assertEqual(self.module.mirror_label(host, self.zoneinfo, cmdline), "Same as macOS")
        host.write_text("Europe/Lisbon\n")
        self.assertEqual(self.module.mac_zone(host, cmdline), "Europe/Lisbon")

    def test_relinking_the_same_zone_keeps_following(self):
        self.link("Asia/Tokyo")
        self.sync("Asia/Tokyo")
        self.link("Asia/Tokyo")  # a new inode, same zone
        self.sync("Asia/Tokyo")
        self.assertEqual(self.mode(), "auto")
        self.link("UTC")  # chosen in Omarchy's time zone menu
        self.assertFalse(self.sync("Europe/Lisbon"))
        self.assertEqual(self.mode(), "manual")


class TimeZoneMenu(unittest.TestCase):
    def pick(self, choice, mode="follow", mac="Same as macOS"):
        tmp = Path(tempfile.mkdtemp())
        log = tmp / "log"
        stubs = {
            "try-omarchy-timezone": f'case $1 in --mirror-label) [ -n "{mac}" ] && echo "{mac}" || exit 1;;'
                                    f' --mode) echo {mode};; esac',
            "timedatectl": 'case $1 in list-timezones) printf "Asia/Tokyo\\nUTC\\n";; show) echo Asia/Tokyo;; esac',
            "omarchy-menu-select": f'cat > "{tmp}/options"; echo "$@" > "{tmp}/args"; echo "{choice}"',
            "omarchy-i18n": 'echo "$@"',
            "sudo": f'echo sudo "$@" >> "{log}"',
            "omarchy-shell": f'echo shell "$@" >> "{log}"',
            "omarchy-notification-send": f'echo notify "$@" >> "{log}"',
        }
        for name, body in stubs.items():
            (tmp / name).write_text(f"#!/bin/sh\n{body}\n")
            (tmp / name).chmod(0o755)
        subprocess.run(["/bin/bash", str(FILES / "usr/bin/try-omarchy-timezone-menu")], check=True,
                       env={**os.environ, "PATH": f"{tmp}:/usr/bin:/bin"})
        return (tmp / "options").read_text().splitlines(), (tmp / "args").read_text(), log.read_text()

    def test_same_as_macos_comes_first_and_follows_the_mac(self):
        options, args, log = self.pick("Same as macOS")
        self.assertEqual(options, ["Same as macOS", "Asia/Tokyo", "UTC"])
        self.assertIn("--selected Same as macOS", args)
        self.assertIn("sudo -n try-omarchy-timezone --follow-mac", log)
        self.assertIn("follows macOS (Asia/Tokyo)", log)

    def test_a_zone_is_a_fixed_choice(self):
        options, args, log = self.pick("UTC", mode="fixed")
        self.assertIn("--selected Asia/Tokyo", args)
        self.assertIn("sudo -n try-omarchy-timezone --select UTC", log)

    def test_without_the_mac_channel_it_is_omarchys_list(self):
        options, _, log = self.pick("UTC", mac="")
        self.assertEqual(options, ["Asia/Tokyo", "UTC"])
        self.assertIn("--select UTC", log)

    def test_sudo_allows_only_the_pickers_commands(self):
        rule = (FILES / "etc/sudoers.d/try-omarchy-timezone").read_text()
        commands = [line.split("NOPASSWD: ", 1)[1] for line in rule.splitlines() if "NOPASSWD:" in line]
        self.assertEqual(commands[0], "/usr/bin/try-omarchy-timezone --follow-mac")
        pattern = commands[1].split(" ", 1)[1]
        self.assertTrue(pattern.startswith("^--select ") and pattern.endswith("$"))
        for allowed in ("--select UTC", "--select America/Argentina/Buenos_Aires", "--select Etc/GMT+3"):
            self.assertTrue(re.fullmatch(pattern[1:-1], allowed), allowed)
        for refused in ("--select ../../etc/passwd", "--select UTC --follow-mac", "--select /UTC", "--initialize"):
            self.assertFalse(re.fullmatch(pattern[1:-1], refused), refused)
        recipe = (PACKAGE / "PKGBUILD").read_text()
        self.assertIn('chmod 0440 "$pkgdir/etc/sudoers.d/"*', recipe)


class Ghostty(unittest.TestCase):
    WRAPPER = FILES / "usr/lib/try-omarchy/bin/ghostty"

    def launch(self, *args):
        tmp = Path(tempfile.mkdtemp())
        stub = tmp / "ghostty"
        stub.write_text('#!/bin/sh\necho "LIBGL_ALWAYS_SOFTWARE=$LIBGL_ALWAYS_SOFTWARE"\nprintf "%s\\n" "$@"\n')
        stub.chmod(0o755)
        result = subprocess.run([str(self.WRAPPER), *args], capture_output=True, text=True, check=True,
                                env={**os.environ, "TRY_OMARCHY_GHOSTTY": str(stub)})
        return result.stdout.splitlines()

    def test_ghostty_renders_in_software_and_its_shells_keep_the_gpu(self):
        self.assertEqual(self.launch("--gtk-single-instance=true", "-e", "htop"),
                         ["LIBGL_ALWAYS_SOFTWARE=1", "--env=LIBGL_ALWAYS_SOFTWARE=0",
                          "--gtk-single-instance=true", "-e", "htop"])
        # +actions must stay first.
        self.assertEqual(self.launch("+version"), ["LIBGL_ALWAYS_SOFTWARE=1", "+version"])

    def test_missing_ghostty_says_how_to_install_it(self):
        result = subprocess.run([str(self.WRAPPER)], capture_output=True, text=True,
                                env={**os.environ, "TRY_OMARCHY_GHOSTTY": "/nonexistent"})
        self.assertEqual(result.returncode, 127)
        self.assertIn("Install > Terminal > Ghostty", result.stderr)

    def test_every_launch_path_uses_the_wrapper(self):
        # The session takes PATH from the login shell, so it is set there;
        # environment.d keeps XDG_DATA_DIRS, which the shell leaves alone.
        environment = (FILES / "usr/lib/environment.d/90-try-omarchy.conf").read_text()
        self.assertNotIn("\nPATH=", environment)
        self.assertIn("XDG_DATA_DIRS=/usr/share/try-omarchy/xdg:", environment)
        with tempfile.TemporaryDirectory(prefix="try-omarchy profile ") as directory:
            profile = Path(directory) / "try-omarchy.sh"
            shutil.copyfile(FILES / "etc/profile.d/try-omarchy.sh", profile)
            twice = subprocess.run(
                ["/bin/sh", "-c", '. "$1" && . "$1" && printf "%s\\n" "$PATH"', "sh", str(profile)],
                capture_output=True, text=True, check=True, env={**os.environ, "PATH": "/usr/bin:/bin"},
            )
        self.assertEqual(twice.stdout.strip(), "/usr/lib/try-omarchy/bin:/usr/bin:/bin")
        entry = configparser.ConfigParser(interpolation=None, strict=False)
        entry.optionxform = str
        entry.read(FILES / "usr/share/try-omarchy/ghostty/com.mitchellh.ghostty.desktop")
        for section in entry.sections():
            self.assertEqual(entry[section]["Exec"],
                             "/usr/lib/try-omarchy/bin/ghostty --gtk-single-instance=true", section)
        # Hidden until the Ghostty package is installed.
        self.assertEqual(entry["Desktop Entry"]["TryExec"], "/usr/bin/ghostty")
        self.assertEqual(entry["Desktop Entry"]["X-TerminalArgExec"], "-e")
        # Ghostty 1.3.1's unit, with the wrapper in place of /usr/bin/ghostty.
        drop_in = (FILES / "usr/lib/systemd/user/app-com.mitchellh.ghostty.service.d"
                   / "10-try-omarchy-software-gl.conf").read_text()
        self.assertIn("ExecStart=\nExecStart=/usr/lib/try-omarchy/bin/ghostty "
                      "--gtk-single-instance=true --initial-window=false\n", drop_in)
        # Stock notify-reload fails under systemd 262 (no SIGUSR2 handler at READY).
        self.assertIn("\nType=dbus\n", drop_in)


class GhosttyDesktopEntry(unittest.TestCase):
    SCRIPT = FILES / "usr/lib/try-omarchy/ghostty-desktop-entry"

    def run_script(self, installed, *args):
        tmp = Path(tempfile.mkdtemp())
        source = tmp / "ghostty/com.mitchellh.ghostty.desktop"
        source.parent.mkdir()
        source.write_text("[Desktop Entry]\n")
        ghostty = tmp / "ghostty-bin"
        if installed:
            ghostty.write_text("#!/bin/sh\n")
            ghostty.chmod(0o755)
        env = {"TRY_OMARCHY_GHOSTTY_ENTRY": str(source), "TRY_OMARCHY_XDG_APPLICATIONS": str(tmp / "xdg"),
               "TRY_OMARCHY_GHOSTTY": str(ghostty)}
        run(self.SCRIPT, *args, env=env)
        return tmp / "xdg/com.mitchellh.ghostty.desktop", source, env

    def test_entry_exists_only_while_ghostty_is_installed(self):
        # Omarchy's launcher ignores TryExec.
        link, source, env = self.run_script(installed=True)
        self.assertEqual(Path(os.readlink(link)), source)
        run(self.SCRIPT, env={**env, "TRY_OMARCHY_GHOSTTY": "/nonexistent"})
        self.assertFalse(link.is_symlink())
        link, _, env = self.run_script(installed=False)
        self.assertFalse(link.is_symlink())

    def test_remove_takes_the_link_away_before_the_package_goes(self):
        link, _, env = self.run_script(installed=True)
        run(self.SCRIPT, "--remove", env=env)
        self.assertFalse(link.is_symlink())

    def test_hooks_follow_ghostty_and_this_package(self):
        hooks = FILES / "usr/share/libalpm/hooks"
        after = (hooks / "try-omarchy-ghostty.hook").read_text()
        for line in ("Operation = Install", "Operation = Upgrade", "Operation = Remove",
                     "Target = usr/bin/ghostty", "Target = usr/lib/try-omarchy/ghostty-desktop-entry",
                     "When = PostTransaction", "Exec = /usr/lib/try-omarchy/ghostty-desktop-entry\n"):
            self.assertIn(line, after)
        before = (hooks / "try-omarchy-ghostty-remove.hook").read_text()
        self.assertIn("When = PreTransaction", before)
        self.assertIn("Exec = /usr/lib/try-omarchy/ghostty-desktop-entry --remove", before)
        self.assertIn('install -d "$pkgdir/usr/share/try-omarchy/xdg/applications"',
                      (PACKAGE / "PKGBUILD").read_text())


class Kitty(unittest.TestCase):
    WRAPPER = FILES / "usr/lib/try-omarchy/bin/kitty"

    def launch(self, *args):
        tmp = Path(tempfile.mkdtemp())
        stub = tmp / "kitty"
        stub.write_text('#!/bin/sh\necho "LIBGL_ALWAYS_SOFTWARE=$LIBGL_ALWAYS_SOFTWARE"\nprintf "%s\\n" "$@"\n')
        stub.chmod(0o755)
        return subprocess.run([str(self.WRAPPER), *args], capture_output=True, text=True, check=True,
                              env={**os.environ, "TRY_OMARCHY_KITTY": str(stub)}).stdout.splitlines()

    def test_kitty_renders_in_software_and_its_shells_do_not_inherit_it(self):
        # A bare env name leaves the variable empty (false to Mesa) in Kitty's children.
        self.assertEqual(self.launch("--title", "x", "-e", "htop"),
                         ["LIBGL_ALWAYS_SOFTWARE=1", "-o", "env=LIBGL_ALWAYS_SOFTWARE", "--title", "x", "-e", "htop"])
        # +kittens (the kitty-open desktop entry) and @ remote control stay first.
        self.assertEqual(self.launch("+open", "file"), ["LIBGL_ALWAYS_SOFTWARE=1", "+open", "file"])
        self.assertEqual(self.launch("@", "ls"), ["LIBGL_ALWAYS_SOFTWARE=1", "@", "ls"])


class TimedatectlShim(unittest.TestCase):
    def run_shim(self, *args, mac=True, select_ok=True):
        tmp = Path(tempfile.mkdtemp())
        log = tmp / "log"
        real = tmp / "timedatectl"
        real.write_text(f'#!/bin/sh\necho real "$@" >> "{log}"\n[ "$1" = list-timezones ] && printf "Asia/Tokyo\\nUTC\\n"\nexit 0\n')
        real.chmod(0o755)
        tool = tmp / "try-omarchy-timezone"
        tool.write_text("#!/bin/sh\n"
                        f'echo tool "$@" >> "{log}"\n'
                        f'[ "$1" = --mirror-label ] && {{ {"echo \"Same as macOS\"" if mac else "exit 1"}; exit $?; }}\n'
                        f'exit {0 if select_ok else 1}\n')
        tool.chmod(0o755)
        out = subprocess.run([str(LIB / "shims/timedatectl"), *args], capture_output=True, text=True, check=True,
                             env={**os.environ, "TRY_OMARCHY_TIMEDATECTL": str(real),
                                  "TRY_OMARCHY_TIMEZONE_COMMAND": str(tool)}).stdout.splitlines()
        return out, log.read_text().splitlines()

    def test_lists_same_as_macos_first(self):
        out, _ = self.run_shim("list-timezones")
        self.assertEqual(out, ["Same as macOS", "Asia/Tokyo", "UTC"])
        out, _ = self.run_shim("list-timezones", mac=False)
        self.assertEqual(out, ["Asia/Tokyo", "UTC"])

    def test_setup_choices_go_through_the_follow_policy(self):
        _, log = self.run_shim("set-timezone", "Same as macOS")
        self.assertEqual(log, ["tool --select Same as macOS"])
        _, log = self.run_shim("set-timezone", "Europe/Lisbon")
        self.assertEqual(log, ["tool --select Europe/Lisbon"])
        # If the policy tool can't apply it, the real command still gets the choice.
        _, log = self.run_shim("set-timezone", "Europe/Lisbon", select_ok=False)
        self.assertEqual(log, ["tool --select Europe/Lisbon", "real set-timezone Europe/Lisbon"])

    def test_everything_else_is_the_real_command(self):
        _, log = self.run_shim("show", "-p", "Timezone")
        self.assertEqual(log, ["real show -p Timezone"])

    def test_policy_tool_calls_the_real_command_by_path(self):
        tool = (FILES / "usr/bin/try-omarchy-timezone").read_text()
        self.assertIn('TIMEDATECTL = "/usr/bin/timedatectl"', tool)
        self.assertNotIn('["timedatectl"', tool)


class SetupFormDefaults(unittest.TestCase):
    def defaults(self, mode="follow", mac=True, stale=False):
        tmp = Path(tempfile.mkdtemp())
        environment = tmp / "run/setup-form.env"
        if stale:
            environment.parent.mkdir()
            environment.write_text('OMARCHY_FORM_TIMEZONE_DEFAULT="Same as macOS"\n')
        tool = tmp / "try-omarchy-timezone"
        tool.write_text("#!/bin/sh\n"
                        f'[ "$1" = --mirror-label ] && {{ {"echo \"Same as macOS\"" if mac else "exit 1"}; exit $?; }}\n'
                        f'[ "$1" = --mode ] && echo {mode}\n')
        tool.chmod(0o755)
        subprocess.run([str(LIB / "setup-form-defaults")], check=True,
                       env={**os.environ, "TRY_OMARCHY_SETUP_FORM_ENV": str(environment),
                            "TRY_OMARCHY_TIMEZONE_COMMAND": str(tool)})
        return environment.read_text() if environment.exists() else None

    def test_preselects_same_as_macos_until_the_guest_chooses(self):
        self.assertEqual(self.defaults(), 'OMARCHY_FORM_TIMEZONE_DEFAULT="Same as macOS"\n')
        self.assertIsNone(self.defaults(mode="fixed", stale=True))
        self.assertIsNone(self.defaults(mac=False, stale=True))

    def test_only_owner_setup_sees_it(self):
        drop_in = (FILES / "usr/lib/systemd/system/omarchy-provision-owner.service.d"
                   / "10-try-omarchy-native.conf").read_text()
        self.assertIn("Environment=PATH=/usr/lib/try-omarchy/shims:", drop_in)
        self.assertIn("ExecStartPre=-/usr/lib/try-omarchy/setup-form-defaults\n", drop_in)
        self.assertIn("EnvironmentFile=-/run/try-omarchy/setup-form.env\n", drop_in)
        self.assertIn("/run/try-omarchy/setup-form.env", (LIB / "setup-form-defaults").read_text())


class Hyprland(unittest.TestCase):
    def test_cursor_is_hidden_again_after_the_screensaver(self):
        profile = (FILES / "usr/share/try-omarchy/hyprland.lua").read_text()
        handler = profile[profile.index('hl.on("window.destroy"'):]
        self.assertIn("invisible = true", handler[:200])

    def test_italian_on_apple_models_is_current_qwerty(self):
        # xkeyboard-config's Apple Italian is the old QZERTY layout, where M types
        # a comma; guest/tests/package-install.sh compiles the keymaps.
        symbols = (FILES / "etc/xkb/symbols/macintosh_vndr/it").read_text()
        self.assertEqual(re.findall(r'^default\s+xkb_symbols "(\w+)"', symbols, re.M), ["basic"])
        self.assertIn('include "it(basic)"', symbols)


class AuthenticationState(unittest.TestCase):
    def setUp(self):
        self.broker = load(LIB / "native-authentication-broker", "broker")
        self.directory = Path(tempfile.mkdtemp()) / "try-omarchy"
        self.path = self.directory / "native-authentication.json"

    def save(self):
        self.broker.save_state(b"k" * 32, "a" * 64, self.path, enforce_root_owner=False)

    def test_pairing_keeps_the_shared_state_directory_usable_by_the_desktop_user(self):
        # The user checks that a pairing exists (1Password Touch ID) and reads
        # the time zone policy here; 0700 hid both.
        self.directory.mkdir(mode=0o700)
        self.save()
        self.assertEqual(stat.S_IMODE(self.directory.stat().st_mode), 0o755)
        self.assertEqual(stat.S_IMODE(self.path.stat().st_mode), 0o600)
        self.assertEqual(json.loads(self.path.read_text())["guestId"], "a" * 64)

    def test_an_unsafe_directory_is_still_refused(self):
        self.directory.parent.mkdir(exist_ok=True)
        self.directory.symlink_to(self.directory.parent)
        with self.assertRaises(Exception):
            self.save()

    def test_boot_repairs_directories_earlier_packages_locked(self):
        rule = (FILES / "usr/lib/tmpfiles.d/try-omarchy.conf").read_text()
        self.assertIn("\nd /var/lib/try-omarchy 0755 root root -\n", rule)


class OnePassword(unittest.TestCase):
    def test_enables_the_shipped_unit(self):
        command = (FILES / "usr/bin/try-omarchy-onepassword-touch-id").read_text()
        self.assertIn('unit="try-omarchy-onepassword-touch-id@$user.service"', command)
        unit = FILES / "usr/lib/systemd/system/try-omarchy-onepassword-touch-id@.service"
        self.assertTrue(unit.is_file())
        unit_text = unit.read_text()
        self.assertIn("try-omarchy-package-install.service", unit_text)
        self.assertIn("ExecStart=/usr/lib/try-omarchy/polkit-touch-id-agent --app 1password --user %i",
                      unit_text)
        self.assertIn("sudo systemctl enable --now", command)

    def test_pairs_touch_id_inline_when_unpaired_and_rejects_root(self):
        with tempfile.TemporaryDirectory() as directory:
            tmp = Path(directory)
            log = tmp / "calls"
            shims = tmp / "bin"
            shims.mkdir()
            executable = tmp / "1password"
            executable.write_text("#!/bin/sh\n")
            executable.chmod(0o755)
            pairing = tmp / "native-authentication.json"
            touch_id = tmp / "touch-id"
            touch_id.write_text(f'#!/bin/bash\nprintf "touch-id %s\\n" "$*" >>"{log}"\n'
                                f'[[ -n ${"{PAIR_CREATE:-}"} ]] && echo "{{}}" >"{pairing}"\n'
                                'exit "${PAIR_EXIT:-0}"\n')
            touch_id.chmod(0o755)
            (shims / "gum").write_text("#!/bin/bash\nexit 0\n")
            (shims / "omarchy").write_text("#!/bin/bash\nexit 0\n")
            (shims / "sudo").write_text('#!/bin/bash\nexec "$@"\n')
            (shims / "systemctl").write_text(f'#!/bin/bash\n[[ $1 == is-enabled ]] && exit 1\n'
                                             f'printf "systemctl %s\\n" "$*" >>"{log}"\n')
            for tool in shims.iterdir():
                tool.chmod(0o755)
            env = {
                "PATH": f"{shims}:{os.environ['PATH']}",
                "TRY_OMARCHY_ONEPASSWORD_USER": "test",
                "TRY_OMARCHY_ONEPASSWORD_EXECUTABLE": str(executable),
                "TRY_OMARCHY_PAIRING": str(pairing),
                "TRY_OMARCHY_TOUCH_ID": str(touch_id),
            }
            root_result = run(FILES / "usr/bin/try-omarchy-onepassword-touch-id", "enable",
                              env={**env, "TRY_OMARCHY_ONEPASSWORD_USER": "root"}, check=False)
            self.assertNotEqual(root_result.returncode, 0)

            canceled = run(FILES / "usr/bin/try-omarchy-onepassword-touch-id", "enable",
                           env={**env, "PAIR_EXIT": "130"}, check=False)
            self.assertEqual(canceled.returncode, 130)

            run(FILES / "usr/bin/try-omarchy-onepassword-touch-id", "enable",
                env={**env, "PAIR_CREATE": "1"})
            self.assertEqual(log.read_text().splitlines()[-2:], [
                "touch-id enable",
                "systemctl enable --now try-omarchy-onepassword-touch-id@test.service",
            ])

    def test_post_upgrade_restarts_running_polkit_touch_id_agents(self):
        with tempfile.TemporaryDirectory() as directory:
            tmp = Path(directory)
            log = tmp / "calls"
            systemctl = tmp / "systemctl"
            systemctl.write_text('#!/bin/bash\nprintf \'%s\\n\' "$*" >>"$TEST_LOG"\n')
            systemctl.chmod(0o755)
            vercmp = tmp / "vercmp"
            vercmp.write_text('#!/usr/bin/python3\nimport re, sys\n'
                              'a, b = (tuple(map(int, re.split(r"[.-]", v))) for v in sys.argv[1:3])\n'
                              'print((a > b) - (a < b))\n')
            vercmp.chmod(0o755)
            env = {**os.environ, "PATH": f"{tmp}:{os.environ['PATH']}", "TEST_LOG": str(log)}
            log.write_text("")
            subprocess.run(["/bin/bash", "-c", 'source "$1"; post_upgrade 0.1.0-59 0.1.0-58', "bash",
                            str(PACKAGE / "try-omarchy.install")], check=True, capture_output=True, env=env)
            calls = log.read_text().splitlines()
            restart = ("try-restart --no-block try-omarchy-onepassword-touch-id@*.service "
                       "try-omarchy-bitwarden-touch-id@*.service")
            self.assertIn("daemon-reload", calls)
            self.assertIn(restart, calls)
            self.assertLess(calls.index("daemon-reload"), calls.index(restart))

            log.write_text("")
            subprocess.run(["/bin/bash", "-c", 'source "$1"; post_upgrade 0.1.0-60 0.1.0-59', "bash",
                            str(PACKAGE / "try-omarchy.install")], check=True, capture_output=True, env=env)
            self.assertNotIn(restart, log.read_text().splitlines())


class Bitwarden(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp())
        self.log = self.tmp / "calls"
        self.bin = self.tmp / "bin"
        self.bin.mkdir()
        self.executable = self.tmp / "bitwarden-app"
        self.executable.write_text("#!/bin/sh\n")
        self.executable.chmod(0o755)
        self.pairing = self.tmp / "native-authentication.json"
        self.pairing.write_text("{}\n")
        self.touch_id = self.tmp / "touch-id"
        self.touch_id.write_text(f'#!/bin/bash\nprintf "touch-id %s\\n" "$*" >>"{self.log}"\n'
                                 f'[[ -n ${"{PAIR_CREATE:-}"} ]] && echo "{{}}" >"{self.pairing}"\n'
                                 'exit "${PAIR_EXIT:-0}"\n')
        self.touch_id.chmod(0o755)
        self.policy_source = FILES / "usr/share/try-omarchy/com.bitwarden.Bitwarden.policy"
        self.policy_target = self.tmp / "etc/polkit-1/actions/com.bitwarden.Bitwarden.policy"
        self.wants_dir = self.tmp / "wants"
        self.wants_dir.mkdir()
        self.pkaction_present = self.tmp / "pkaction-present"
        self.polkit_reloaded = self.tmp / "polkit-reloaded"
        self.polkit_restarted = self.tmp / "polkit-restarted"
        (self.bin / "gum").write_text("#!/bin/bash\nexit 0\n")
        (self.bin / "omarchy").write_text("#!/bin/bash\nexit 0\n")
        (self.bin / "pkaction").write_text(f'''#!/bin/bash
[[ -e "{self.pkaction_present}" ]] && exit 0
[[ ${"{PKACTION_BROKEN:-0}"} == 1 ]] && exit 1
if [[ ${"{PKACTION_NEEDS_RESTART:-0}"} == 1 ]]; then
  [[ -e "{self.polkit_restarted}" ]] || exit 1
else
  [[ -e "{self.polkit_reloaded}" || -e "{self.polkit_restarted}" ]] || exit 1
fi
[[ -f "{self.policy_target}" ]] && grep -Fq "<action id=\\"$2\\">" "{self.policy_target}"
''')
        (self.bin / "systemctl").write_text(f'''#!/bin/bash
for unit in "$@"; do :; done
if [[ $1 == is-enabled ]]; then
  [[ -e "{self.wants_dir}/$unit" ]]
  exit $?
fi
printf 'systemctl %s\\n' "$*" >>"{self.log}"
case $1 in
  enable)
    if [[ ${"{ENABLE_MODIFY_POLICY:-0}"} == 1 ]]; then
      printf '<!-- edited -->\\n' >"{self.policy_target}"
      exit 1
    fi
    [[ ${"{ENABLE_FAIL:-0}"} == 1 ]] && exit 1
    touch "{self.wants_dir}/$unit"
    ;;
  disable) rm -f "{self.wants_dir}/$unit" ;;
  try-reload-or-restart)
    if [[ -f "{self.policy_target}" ]]; then touch "{self.polkit_reloaded}"; else rm -f "{self.polkit_reloaded}"; fi
    ;;
  try-restart)
    if [[ -f "{self.policy_target}" ]]; then touch "{self.polkit_restarted}"; else rm -f "{self.polkit_restarted}" "{self.polkit_reloaded}"; fi
    ;;
esac
''')
        for tool in self.bin.iterdir():
            tool.chmod(0o755)
        self.env = {
            "PATH": f"{self.bin}:{os.environ['PATH']}",
            "TRY_OMARCHY_BITWARDEN_USER": "test",
            "TRY_OMARCHY_BITWARDEN_EXECUTABLE": str(self.executable),
            "TRY_OMARCHY_PAIRING": str(self.pairing),
            "TRY_OMARCHY_TOUCH_ID": str(self.touch_id),
            "TRY_OMARCHY_BITWARDEN_POLICY_SOURCE": str(self.policy_source),
            "TRY_OMARCHY_BITWARDEN_POLICY_TARGET": str(self.policy_target),
            "TRY_OMARCHY_BITWARDEN_WANTS_DIR": str(self.wants_dir),
            "TRY_OMARCHY_SUDO": "",
        }

    def test_enables_the_shipped_unit(self):
        command = (FILES / "usr/bin/try-omarchy-bitwarden-touch-id").read_text()
        self.assertIn('unit="try-omarchy-bitwarden-touch-id@$user.service"', command)
        unit = FILES / "usr/lib/systemd/system/try-omarchy-bitwarden-touch-id@.service"
        self.assertTrue(unit.is_file())
        unit_text = unit.read_text()
        self.assertIn("try-omarchy-package-install.service", unit_text)
        self.assertIn("ExecStart=/usr/lib/try-omarchy/polkit-touch-id-agent --app bitwarden --user %i",
                      unit_text)
        self.assertIn('<action id="com.bitwarden.Bitwarden.unlock">', self.policy_source.read_text())
        self.assertIn("<allow_active>auth_self</allow_active>", self.policy_source.read_text())

    def test_installs_missing_polkit_policy_and_removes_it_on_disable(self):
        result = run(FILES / "usr/bin/try-omarchy-bitwarden-touch-id", "enable", env=self.env)
        self.assertTrue(self.policy_target.is_file())
        self.assertEqual(self.policy_target.read_text(), self.policy_source.read_text())
        run(self.bin / "pkaction", "--action-id", "com.bitwarden.Bitwarden.unlock", env=self.env)
        self.assertEqual(self.log.read_text().splitlines(), [
            "systemctl try-reload-or-restart polkit.service",
            "systemctl enable --now try-omarchy-bitwarden-touch-id@test.service",
        ])
        self.assertLess(
            result.stdout.index("Touch ID unlock is enabled for Bitwarden."),
            result.stdout.index("File > Settings > Security > Unlock with system authentication"),
        )
        self.assertNotIn("lock and unlock once", result.stdout)

        run(FILES / "usr/bin/try-omarchy-bitwarden-touch-id", "disable", env=self.env)
        self.assertFalse(self.policy_target.exists())
        self.assertNotEqual(
            run(self.bin / "pkaction", "--action-id", "com.bitwarden.Bitwarden.unlock",
                env=self.env, check=False).returncode,
            0,
        )
        self.assertEqual(self.log.read_text().splitlines()[-2:], [
            "systemctl disable --now try-omarchy-bitwarden-touch-id@test.service",
            "systemctl try-reload-or-restart polkit.service",
        ])

    def test_keeps_shared_policy_while_another_user_remains_enabled_and_repairs_missing_policy(self):
        run(FILES / "usr/bin/try-omarchy-bitwarden-touch-id", "enable", env=self.env)
        other_env = {**self.env, "TRY_OMARCHY_BITWARDEN_USER": "other"}
        run(FILES / "usr/bin/try-omarchy-bitwarden-touch-id", "enable", env=other_env)
        self.assertTrue(self.policy_target.is_file())

        run(FILES / "usr/bin/try-omarchy-bitwarden-touch-id", "disable", env=self.env)
        self.assertTrue(self.policy_target.is_file())
        run(self.bin / "pkaction", "--action-id", "com.bitwarden.Bitwarden.unlock", env=other_env)

        self.policy_target.unlink()
        self.polkit_reloaded.unlink(missing_ok=True)
        run(FILES / "usr/bin/try-omarchy-bitwarden-touch-id", "enable", env=other_env)
        self.assertTrue(self.policy_target.is_file())
        run(self.bin / "pkaction", "--action-id", "com.bitwarden.Bitwarden.unlock", env=other_env)

        run(FILES / "usr/bin/try-omarchy-bitwarden-touch-id", "disable", env=other_env)
        self.assertFalse(self.policy_target.exists())

    def test_restarts_polkit_when_reload_does_not_register_and_fails_when_unregistered(self):
        run(FILES / "usr/bin/try-omarchy-bitwarden-touch-id", "enable",
            env={**self.env, "PKACTION_NEEDS_RESTART": "1"})
        self.assertEqual(self.log.read_text().splitlines(), [
            "systemctl try-reload-or-restart polkit.service",
            "systemctl try-restart polkit.service",
            "systemctl enable --now try-omarchy-bitwarden-touch-id@test.service",
        ])

        run(FILES / "usr/bin/try-omarchy-bitwarden-touch-id", "disable", env=self.env)
        self.log.write_text("")
        failed = run(FILES / "usr/bin/try-omarchy-bitwarden-touch-id", "enable",
                     env={**self.env, "PKACTION_BROKEN": "1"}, check=False)
        self.assertNotEqual(failed.returncode, 0)
        self.assertFalse((self.wants_dir / "try-omarchy-bitwarden-touch-id@test.service").exists())
        self.assertFalse(self.policy_target.exists())

    def test_rolls_back_newly_installed_policy_on_unit_failure_only_when_safe(self):
        failed = run(FILES / "usr/bin/try-omarchy-bitwarden-touch-id", "enable",
                     env={**self.env, "ENABLE_FAIL": "1"}, check=False)
        self.assertNotEqual(failed.returncode, 0)
        self.assertFalse((self.wants_dir / "try-omarchy-bitwarden-touch-id@test.service").exists())
        self.assertFalse(self.policy_target.exists())
        self.assertNotEqual(
            run(self.bin / "pkaction", "--action-id", "com.bitwarden.Bitwarden.unlock",
                env=self.env, check=False).returncode,
            0,
        )

        modified = run(FILES / "usr/bin/try-omarchy-bitwarden-touch-id", "enable",
                       env={**self.env, "ENABLE_MODIFY_POLICY": "1"}, check=False)
        self.assertNotEqual(modified.returncode, 0)
        self.assertEqual(self.policy_target.read_text(), "<!-- edited -->\n")

        self.policy_target.write_text(self.policy_source.read_text())
        self.polkit_reloaded.unlink(missing_ok=True)
        preexisting = run(FILES / "usr/bin/try-omarchy-bitwarden-touch-id", "enable",
                          env={**self.env, "PKACTION_BROKEN": "1"}, check=False)
        self.assertNotEqual(preexisting.returncode, 0)
        self.assertTrue(self.policy_target.is_file())

        preexisting_unit_fail = run(FILES / "usr/bin/try-omarchy-bitwarden-touch-id", "enable",
                                    env={**self.env, "ENABLE_FAIL": "1"}, check=False)
        self.assertNotEqual(preexisting_unit_fail.returncode, 0)
        self.assertTrue(self.policy_target.is_file())

        self.policy_target.unlink()
        self.polkit_reloaded.unlink(missing_ok=True)
        (self.wants_dir / "try-omarchy-bitwarden-touch-id@other.service").touch()
        other_user_fail = run(FILES / "usr/bin/try-omarchy-bitwarden-touch-id", "enable",
                              env={**self.env, "ENABLE_FAIL": "1"}, check=False)
        self.assertNotEqual(other_user_fail.returncode, 0)
        self.assertFalse((self.wants_dir / "try-omarchy-bitwarden-touch-id@test.service").exists())
        self.assertTrue(self.policy_target.is_file())
        run(self.bin / "pkaction", "--action-id", "com.bitwarden.Bitwarden.unlock", env=self.env)

    def test_skips_policy_when_already_registered_and_keeps_user_edited_policy(self):
        self.pkaction_present.touch()
        run(FILES / "usr/bin/try-omarchy-bitwarden-touch-id", "enable", env=self.env)
        self.assertFalse(self.policy_target.exists())
        self.assertEqual(self.log.read_text().splitlines(), [
            "systemctl enable --now try-omarchy-bitwarden-touch-id@test.service",
        ])

        self.policy_target.parent.mkdir(parents=True, exist_ok=True)
        self.policy_target.write_text("<!-- custom -->\n")
        run(FILES / "usr/bin/try-omarchy-bitwarden-touch-id", "disable", env=self.env)
        self.assertEqual(self.policy_target.read_text(), "<!-- custom -->\n")

    def test_refuses_to_clobber_custom_policy_or_follow_symlinks(self):
        self.policy_target.parent.mkdir(parents=True, exist_ok=True)
        self.policy_target.write_text("<!-- custom -->\n")
        result = run(FILES / "usr/bin/try-omarchy-bitwarden-touch-id", "enable", env=self.env, check=False)
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(self.policy_target.read_text(), "<!-- custom -->\n")

        self.policy_target.unlink()
        self.policy_target.symlink_to(self.policy_source)
        result = run(FILES / "usr/bin/try-omarchy-bitwarden-touch-id", "enable", env=self.env, check=False)
        self.assertNotEqual(result.returncode, 0)
        self.assertTrue(self.policy_target.is_symlink())

        (self.wants_dir / "try-omarchy-bitwarden-touch-id@test.service").touch()
        run(FILES / "usr/bin/try-omarchy-bitwarden-touch-id", "disable", env=self.env)
        self.assertTrue(self.policy_target.is_symlink())

    def test_pairs_touch_id_inline_when_unpaired(self):
        self.pairing.unlink()
        canceled = run(FILES / "usr/bin/try-omarchy-bitwarden-touch-id", "enable",
                       env={**self.env, "PAIR_EXIT": "130"}, check=False)
        self.assertEqual(canceled.returncode, 130)
        self.assertFalse(self.policy_target.exists())

        missing = run(FILES / "usr/bin/try-omarchy-bitwarden-touch-id", "enable",
                      env=self.env, check=False)
        self.assertEqual(missing.returncode, 1)
        self.assertFalse(self.policy_target.exists())

        self.log.write_text("")
        run(FILES / "usr/bin/try-omarchy-bitwarden-touch-id", "enable",
            env={**self.env, "PAIR_CREATE": "1"})
        self.assertEqual(self.log.read_text().splitlines(), [
            "touch-id enable",
            "systemctl try-reload-or-restart polkit.service",
            "systemctl enable --now try-omarchy-bitwarden-touch-id@test.service",
        ])

    def test_rejects_root_account(self):
        result = run(
            FILES / "usr/bin/try-omarchy-bitwarden-touch-id", "enable",
            env={**self.env, "TRY_OMARCHY_BITWARDEN_USER": "root"}, check=False,
        )
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("not root", result.stderr)
        self.assertFalse(self.log.exists())


class UnlockAuthenticationProtocol(unittest.TestCase):
    def setUp(self):
        self.broker = load(LIB / "native-authentication-broker", "broker")
        self.tmp = Path(tempfile.mkdtemp())
        self.private_key = self.tmp / "key.pem"
        self.public_key_der = self.tmp / "pub.der"
        subprocess.run([str(self.broker.OPENSSL), "ecparam", "-name", "prime256v1", "-genkey", "-noout",
                        "-out", str(self.private_key)], check=True, stdout=subprocess.DEVNULL,
                       stderr=subprocess.DEVNULL)
        subprocess.run([str(self.broker.OPENSSL), "pkey", "-in", str(self.private_key), "-pubout", "-outform", "DER",
                        "-out", str(self.public_key_der)], check=True, stdout=subprocess.DEVNULL,
                       stderr=subprocess.DEVNULL)
        self.public_key = self.public_key_der.read_bytes()[len(self.broker.P256_SPKI_PREFIX):]

    def sign(self, request):
        import hashlib
        issued_at = 1_788_623_100
        expires_at = issued_at + self.broker.APPROVAL_LIFETIME_SECONDS
        key_id = hashlib.sha256(self.public_key).hexdigest()
        response = {
            **request,
            "type": "authorization-result",
            "approved": True,
            "issuedAt": issued_at,
            "expiresAt": expires_at,
            "keyId": key_id,
            "publicKey": base64.b64encode(self.public_key).decode("ascii"),
        }
        payload = self.broker.authorization_payload(request, response)
        sig = subprocess.run([str(self.broker.OPENSSL), "dgst", "-sha256", "-sign", str(self.private_key)],
                             input=payload, capture_output=True, check=True).stdout
        response["signature"] = base64.b64encode(sig).decode("ascii")
        return response

    def test_unlock_approvals_are_bound_to_their_app_action_and_identity(self):
        for operation, service, other_service in (
            ("onepassword-unlock", "com.1password.1Password.unlock", "com.bitwarden.Bitwarden.unlock"),
            ("bitwarden-unlock", "com.bitwarden.Bitwarden.unlock", "com.1password.1Password.unlock"),
        ):
            with self.subTest(operation=operation):
                request = self.broker.make_request(
                    operation, guest_id="ef" * 32, user="test", requesting_user="test",
                    service=service, tty="",
                )
                response = self.sign(request)
                self.broker.verify_approval(
                    request, response, pinned_public_key=self.public_key, now=response["issuedAt"],
                )
                for field, value in (
                    ("service", "sudo"), ("service", other_service),
                    ("requestingUser", "other"), ("tty", "/dev/pts/4"),
                ):
                    with self.assertRaises(self.broker.AuthorizationError):
                        self.broker.validate_request({**request, field: value})
                for field, value in (
                    ("user", "other"), ("challenge", "cd" * 32),
                    ("requestId", "33333333-3333-4333-8333-333333333333"),
                ):
                    with self.assertRaises(self.broker.AuthorizationError):
                        self.broker.verify_approval(
                            {**request, field: value}, {**response, field: value},
                            pinned_public_key=self.public_key, now=response["issuedAt"],
                        )
                with self.assertRaises(self.broker.AuthorizationError):
                    self.broker.verify_approval(
                        request, response, pinned_public_key=self.public_key,
                        now=response["expiresAt"] + 1,
                    )


class PolkitTouchIdAgent(unittest.TestCase):
    def setUp(self):
        self.agent = load(LIB / "polkit-touch-id-agent", "polkit_touch_id_agent")

    def harness(self, app="bitwarden", *, alive=True, active=True, sender=True, canceled=False):
        import threading
        from types import SimpleNamespace
        service = self.agent.Agent.__new__(self.agent.Agent)
        service.app = app
        service.profile = self.agent.PROFILES[app]
        service.user = SimpleNamespace(pw_uid=1000, pw_name="test")
        service.GLib = SimpleNamespace(Variant=lambda signature, value: value,
                                       idle_add=lambda callback, *args: callback(*args))
        service.call = mock.Mock()
        service.active = mock.Mock(return_value=active)
        service.authority_sender = mock.Mock(return_value=sender)
        service.run_child = mock.Mock(return_value=True)
        service.lock = threading.Lock()
        request = {"process": SimpleNamespace(alive=lambda: alive),
                   "sender": ":1.25", "cancel": threading.Event(),
                   "invocation": mock.Mock()}
        if canceled:
            request["cancel"].set()
        service.pending = {"cookie": request}
        return service, request

    def test_only_matching_unlock_action_uses_touch_id(self):
        for app, expected_op in (("1password", "onepassword-unlock"), ("bitwarden", "bitwarden-unlock")):
            with self.subTest(app=app):
                service, request = self.harness(app)
                service.authenticate("cookie", service.profile.unlock_action, "Authenticate",
                                     [("unix-user", {"uid": 1000})], request)
                self.assertEqual(service.run_child.call_count, 1)
                self.assertIn(expected_op, service.run_child.call_args.args[0])
                service.call.assert_called_once_with(
                    "AuthenticationAgentResponse2",
                    (1000, "cookie", ("unix-user", {"uid": 1000})),
                )
                request["invocation"].return_value.assert_called_once_with(None)

    def test_other_apps_actions_and_users_fall_back_to_password_dialog(self):
        for app, other_action in (
            ("bitwarden", "com.1password.1Password.unlock"),
            ("1password", "com.bitwarden.Bitwarden.unlock"),
        ):
            for action, uid in ((other_action, 1000), ("org.freedesktop.policykit.exec", 1000),
                                (self.agent.PROFILES[app].unlock_action, 1001)):
                with self.subTest(app=app, action=action, uid=uid):
                    service, request = self.harness(app)
                    service.authenticate("cookie", action, "Authenticate",
                                         [("unix-user", {"uid": uid})], request)
                    self.assertEqual(service.run_child.call_count, 1)
                    args = service.run_child.call_args.args[0]
                    self.assertTrue(args[0].endswith("polkit-password-dialog"))
                    self.assertEqual(args[1:], ["--app", app])
                    service.call.assert_not_called()

    def test_denied_touch_id_falls_back_without_forging_a_response(self):
        service, request = self.harness("bitwarden")
        service.run_child.side_effect = [False, True]
        service.authenticate("cookie", service.profile.unlock_action, "Authenticate",
                             [("unix-user", {"uid": 1000})], request)
        self.assertEqual(service.run_child.call_count, 2)
        service.call.assert_not_called()

    def test_cancellation_and_invalid_state_prevent_approval(self):
        for options in ({"canceled": True}, {"alive": False}, {"active": False}, {"sender": False}):
            with self.subTest(options=options):
                service, request = self.harness("bitwarden", **options)
                service.authenticate("cookie", service.profile.unlock_action, "Authenticate",
                                     [("unix-user", {"uid": 1000})], request)
                service.call.assert_not_called()

    def test_untrusted_dbus_caller_is_rejected(self):
        service, _ = self.harness("bitwarden", sender=False)
        invocation = mock.Mock()
        parameters = mock.Mock()
        service.handle(None, ":1.99", "/dev/tryomarchy/Bitwarden/42", self.agent.AGENT_INTERFACE,
                       "BeginAuthentication", parameters, invocation)
        parameters.unpack.assert_not_called()
        service.run_child.assert_not_called()
        invocation.return_dbus_error.assert_called_once()

    def test_stat_parser_handles_parentheses_and_spaces(self):
        fields = ["S"] + ["0"] * 18 + ["123456"] + ["0"] * 4
        self.assertEqual(self.agent.process_start_time("42 (Bitwarden (main)) " + " ".join(fields)), 123456)


class ImportPrevious(unittest.TestCase):
    """try-omarchy-import-previous against a fake, already mounted old disk."""

    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp())
        self.old = self.tmp / "previous"
        self.home = self.tmp / "home"
        self.home.mkdir()
        old_home = self.old / "home/dudas"
        for path in ("Documents/notes.txt", "projects/app/main.go", ".ssh/id_ed25519", ".gitconfig",
                     ".config/git/ignore", ".config/hypr/hyprland.conf", ".cache/big"):
            (old_home / path).parent.mkdir(parents=True, exist_ok=True)
            (old_home / path).write_text(path)
        (old_home / "Mac").symlink_to("/mnt/mac")  # the old shared-folder link
        (old_home / "Shared").mkdir()
        (self.home / "Shared").symlink_to("/mnt/mac")  # this VM's shared-folder link
        local = self.old / "var/lib/pacman/local"
        # The earlier image's packages were installed before its owner's home
        # existed (a birth time of 1000); the user's own after.
        log = []
        for name, reason, when in (("neovim", None, 2000), ("glibc", "1", 2000), ("htop", None, 2000),
                                   ("spotify", None, 2000), ("vulkan-swrast", None, 500),
                                   ("linux-aarch64", None, 2000), ("try-omarchy-runtime", None, 2000)):
            (local / f"{name}-1").mkdir(parents=True)
            desc = f"%NAME%\n{name}\n\n" + (f"%REASON%\n{reason}\n\n" if reason else "")
            (local / f"{name}-1/desc").write_text(desc)
            log.append(f"[{when}] [ALPM] installed {name} (1-1)\n")
        (self.old / "var/log").mkdir(parents=True)
        (self.old / "var/log/pacman.log").write_text("".join(log))
        self.log = self.tmp / "log"
        bin_dir = self.tmp / "bin"
        bin_dir.mkdir()
        for name, body in (("findmnt", "exit 0"), ("rsync", 'printf "%s\\n" "$@" >>"$TEST_LOG"'),
                           ("pacman", 'case $1 in -Qq) printf "glibc\\nneovim\\n" ;; -Slq) printf "htop\\nneovim\\n" ;;'
                                      ' *) printf "pacman %s\\n" "$*" >>"$TEST_LOG" ;; esac'),
                           # GNU stat's birth time and date -d, with plain seconds standing in for stamps.
                           ("stat", 'echo 1000'), ("date", 'echo "$2"')):
            (bin_dir / name).write_text(f"#!/bin/bash\n{body}\n")
            (bin_dir / name).chmod(0o755)
        self.env = {"HOME": str(self.home), "PATH": f"{bin_dir}:{os.environ['PATH']}", "TEST_LOG": str(self.log),
                    "TRY_OMARCHY_SUDO": "", "TRY_OMARCHY_PREVIOUS_MOUNT": str(self.old)}

    def run_import(self, *args):
        return subprocess.run([str(FILES / "usr/bin/try-omarchy-import-previous"), *args], capture_output=True,
                              text=True, check=True, env={**os.environ, **self.env})

    def test_copies_visible_files_and_portable_settings_without_replacing(self):
        self.run_import()
        args = self.log.read_text().splitlines()
        self.assertIn("--ignore-existing", args)
        self.assertEqual(args[-1], f"{self.home}/")
        old_home = self.old / "home/dudas"
        copied = sorted(arg.removeprefix(f"{old_home}/./") for arg in args if arg.startswith(f"{old_home}/./"))
        # Not the old Omarchy configuration, caches, nor through either shared-folder link.
        self.assertEqual(copied, [".config/git", ".gitconfig", ".ssh", "Documents", "projects"])

    def test_dry_run_and_user_choice(self):
        self.run_import("--dry-run", "--from", "dudas")
        self.assertIn("--dry-run", self.log.read_text().splitlines())
        with self.assertRaises(subprocess.CalledProcessError):
            self.run_import("--from", "someone")

    def test_packages_installs_only_what_the_user_installed(self):
        result = self.run_import("--packages")
        self.assertEqual(self.log.read_text(), "pacman -S --needed htop\n")
        self.assertIn("spotify", result.stdout)
        for name in ("try-omarchy-runtime", "linux-aarch64", "vulkan-swrast"):
            self.assertNotIn(name, result.stdout)


class DiskTuning(unittest.TestCase):
    """tune-disk converts single-disk DUP metadata once and tunes bare factory zstd."""

    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.tmp)
        self.bin = self.tmp / "bin"
        self.bin.mkdir()
        self.log = self.tmp / "log"
        self.fstab = self.tmp / "fstab"
        self.stamp = self.tmp / "state/btrfs-metadata-single-applied"

    def write_tool(self, name, body):
        path = self.bin / name
        path.write_text(f"#!/bin/bash\n{body}\n")
        path.chmod(0o755)

    def run_tune(self, *, fstype="btrfs", root_source="/dev/vda2[/@]", root_uuid="abc",
                 mount_opts="rw,noatime,compress=zstd:3,subvol=/@",
                 btrfs_df="Data, single: total=12.00GiB, used=8.00GiB\nSystem, DUP: total=32.00MiB, used=16.00KiB\nMetadata, DUP: total=512.00MiB, used=240.00MiB\n",
                 post_df=None,
                 dev_count=1, show_rc=0,
                 balance_status="No balance found on '/'\n", balance_status_rc=0,
                 unalloc_bytes=2 * 1024 * 1024 * 1024, usage_rc=0,
                 fstab_text="UUID=abc / btrfs rw,noatime,compress=zstd,subvol=/@ 0 0\nUUID=abc /home btrfs rw,noatime,compress=zstd,subvol=/@home 0 0\n",
                 balance_rc=0, mount_rc=0, stamp_exists=False, stamp_path=None,
                 blkid_map=None):
        self.log.write_text("")
        self.fstab.write_text(fstab_text)
        stamp = stamp_path if stamp_path is not None else self.stamp
        if stamp.exists() and not stamp.is_dir():
            stamp.unlink()
        if stamp_exists:
            stamp.parent.mkdir(parents=True, exist_ok=True)
            stamp.write_text("")
        df_state = self.tmp / "df_calls"
        df_state.write_text("0")
        post_df_text = post_df if post_df is not None else (
            "Data, single: total=12.00GiB, used=8.00GiB\n"
            "System, single: total=32.00MiB, used=16.00KiB\n"
            "Metadata, single: total=512.00MiB, used=240.00MiB\n"
        )
        show_lines = "\n".join(f"\tdevid    {i} size 62.00GiB used 12.00GiB path /dev/vda2"
                               for i in range(1, dev_count + 1))
        self.write_tool("findmnt", f'''
case "$2" in
  FSTYPE) echo "{fstype}" ;;
  OPTIONS) echo "{mount_opts}" ;;
  SOURCE) echo "{root_source}" ;;
  UUID) echo "{root_uuid}" ;;
esac
''')
        blkid_cases = "\n".join(
            f'  {spec!r}) printf "%s\\n" {dev!r}; exit 0 ;;'
            for spec, dev in (blkid_map or {}).items()
        )
        self.write_tool("blkid", f'''
if [[ $1 == -t && $3 == -o && $4 == device ]]; then
  case "$2" in
{blkid_cases}
  esac
fi
exit 1
''')
        self.write_tool("btrfs", f'''
case "$1 $2" in
  "filesystem df")
    n=$(cat "{df_state}")
    echo $((n + 1)) >"{df_state}"
    if ((n == 0)); then
      cat <<'EOF'
{btrfs_df}EOF
    else
      cat <<'EOF'
{post_df_text}EOF
    fi
    ;;
  "filesystem show")
    cat <<'EOF'
Label: 'omarchy'  uuid: abc
{show_lines}
EOF
    exit {show_rc}
    ;;
  "balance status")
    printf '%s' '{balance_status}'
    exit {balance_status_rc}
    ;;
  "device usage")
    cat <<'EOF'
/dev/vda2, ID: 1
   Device size:           66571993088
   Device slack:                    0
   Data,single:           12884901888
   Metadata,DUP:           1073741824
   System,DUP:               67108864
   Unallocated:           {unalloc_bytes}
EOF
    exit {usage_rc}
    ;;
  "balance start")
    printf "btrfs %s\\n" "$*" >>"$TEST_LOG"
    exit {balance_rc}
    ;;
esac
''')
        self.write_tool("mount", f'printf "mount %s\\n" "$*" >>"$TEST_LOG"\nexit {mount_rc}')
        env = {
            "PATH": f"{self.bin}:{os.environ['PATH']}",
            "TEST_LOG": str(self.log),
            "TRY_OMARCHY_FSTAB": str(self.fstab),
            "TRY_OMARCHY_DISK_STAMP": str(stamp),
        }
        return run(LIB / "tune-disk", env=env)

    def test_sysctl_drop_in_sets_writeback_threshold(self):
        name = "99-try-omarchy-disk.conf"
        self.assertGreater(name, "99-omarchy-sysctl.conf")
        conf = (FILES / "usr/lib/sysctl.d" / name).read_text()
        self.assertEqual(conf.strip(), "vm.dirty_background_bytes = 8388608")

    def test_converts_dup_metadata_once_and_remounts_with_live_source(self):
        result = self.run_tune()
        self.assertEqual(result.stderr, "")
        self.assertTrue(self.stamp.exists())
        self.assertEqual(self.log.read_text().splitlines(), [
            "btrfs balance start -mprofiles=dup,convert=single,soft -sprofiles=dup,convert=single,soft -f /",
            "mount -o remount,compress=zstd:1,noatime /dev/vda2 /",
        ])

    def test_remount_preserves_live_vfs_restrictions(self):
        single_df = "Data, single: total=12.00GiB\nSystem, single: total=32.00MiB\nMetadata, single: total=512.00MiB\n"
        self.run_tune(
            btrfs_df=single_df,
            mount_opts="rw,nosuid,nodev,noexec,nosymfollow,noatime,compress=zstd:3,subvol=/@",
        )
        self.assertEqual(self.log.read_text().splitlines(), [
            "mount -o remount,compress=zstd:1,nosuid,nodev,noexec,nosymfollow,noatime /dev/vda2 /",
        ])

    def test_stamp_preserves_admin_restored_dup_on_later_boots(self):
        result = self.run_tune(stamp_exists=True, mount_opts="rw,noatime,compress=zstd:1,subvol=/@")
        self.assertEqual(result.stderr, "")
        self.assertEqual(self.log.read_text(), "")

    def test_noop_and_stamps_when_already_single_and_zstd1(self):
        self.run_tune(
            mount_opts="rw,noatime,compress=zstd:1,subvol=/@",
            btrfs_df="Data, single: total=12.00GiB\nSystem, single: total=32.00MiB\nMetadata, single: total=512.00MiB\n",
        )
        self.assertTrue(self.stamp.exists())
        self.assertEqual(self.log.read_text(), "")

    def test_does_not_stamp_on_unrecognized_btrfs_df_output(self):
        self.run_tune(
            mount_opts="rw,noatime,compress=zstd:1,subvol=/@",
            btrfs_df="Data, single: total=12.00GiB\n",
        )
        self.assertFalse(self.stamp.exists())
        self.assertEqual(self.log.read_text(), "")

    def test_skips_readonly_and_non_btrfs_roots(self):
        self.run_tune(mount_opts="ro,noatime,compress=zstd:3,subvol=/@factory")
        self.assertFalse(self.stamp.exists())
        self.assertEqual(self.log.read_text(), "")
        self.run_tune(fstype="ext4", mount_opts="rw,noatime")
        self.assertFalse(self.stamp.exists())
        self.assertEqual(self.log.read_text(), "")

    def test_skips_balance_on_low_unallocated_multidevice_or_active_balance(self):
        for kwargs in (
            {"unalloc_bytes": 256 * 1024 * 1024},
            {"usage_rc": 1},
            {"dev_count": 2},
            {"show_rc": 1},
            {"balance_status": "Balance on '/' is running\n", "balance_status_rc": 1},
            {"balance_status": "Balance on '/' is paused\n", "balance_status_rc": 2},
        ):
            with self.subTest(kwargs=kwargs):
                self.run_tune(**kwargs)
                self.assertFalse(self.stamp.exists())
                self.assertEqual(self.log.read_text().splitlines(), [
                    "mount -o remount,compress=zstd:1,noatime /dev/vda2 /",
                ])

    def test_incomplete_balance_does_not_write_stamp(self):
        dup_df = "Data, single: total=12.00GiB\nSystem, single: total=32.00MiB\nMetadata, DUP: total=512.00MiB\n"
        result = self.run_tune(post_df=dup_df)
        self.assertFalse(self.stamp.exists())
        self.assertIn("did not reach single-only profile", result.stderr)

    def test_respects_explicit_conflicting_or_ambiguous_fstab_choices(self):
        single_df = "Data, single: total=12.00GiB\nSystem, single: total=32.00MiB\nMetadata, single: total=512.00MiB\n"
        cases = (
            ("explicit zstd:3", "UUID=abc / btrfs rw,noatime,compress=zstd:3,subvol=/@ 0 0\n"),
            ("explicit no", "UUID=abc / btrfs rw,noatime,compress=no,subvol=/@ 0 0\n"),
            ("explicit lzo", "UUID=abc / btrfs rw,noatime,compress=lzo,subvol=/@ 0 0\n"),
            ("compress-force", "UUID=abc / btrfs rw,noatime,compress-force=zstd,subvol=/@ 0 0\n"),
            ("no compress", "UUID=abc / btrfs rw,noatime,subvol=/@ 0 0\n"),
            ("duplicate directives", "UUID=abc / btrfs rw,noatime,compress=zstd,compress=zstd:3,subvol=/@ 0 0\n"),
            ("multiple roots", "UUID=abc / btrfs rw,noatime,compress=zstd,subvol=/@ 0 0\nUUID=def / btrfs rw,compress=zstd:3,subvol=/@alt 0 0\n"),
            ("missing subvol", "UUID=abc / btrfs rw,noatime,compress=zstd 0 0\n"),
            ("mismatched subvol", "UUID=abc / btrfs rw,noatime,compress=zstd,subvol=/@custom 0 0\n"),
            ("mismatched root device", "UUID=other / btrfs rw,noatime,compress=zstd,subvol=/@ 0 0\n"),
            ("home overrides compression via UUID", "UUID=abc / btrfs rw,noatime,compress=zstd,subvol=/@ 0 0\nUUID=abc /home btrfs rw,noatime,compress=no,subvol=/@home 0 0\n"),
            ("unterminated home override", "UUID=abc / btrfs rw,noatime,compress=zstd,subvol=/@ 0 0\nUUID=abc /home btrfs rw,noatime,compress=zstd:3,subvol=/@home 0 0"),
            ("home overrides compression via device path", "UUID=abc / btrfs rw,noatime,compress=zstd,subvol=/@ 0 0\n/dev/vda2 /home btrfs rw,noatime,compress=no,subvol=/@home 0 0\n"),
            ("home overrides compression via unresolvable LABEL", "UUID=abc / btrfs rw,noatime,compress=zstd,subvol=/@ 0 0\nLABEL=unknown /home btrfs rw,noatime,compress=no,subvol=/@home 0 0\n"),
        )
        for label, fstab_text in cases:
            with self.subTest(label=label):
                self.run_tune(btrfs_df=single_df, fstab_text=fstab_text)
                self.assertEqual(self.log.read_text(), "")

    def test_detects_device_aliases_and_allows_separate_btrfs_disks(self):
        single_df = "Data, single: total=12.00GiB\nSystem, single: total=32.00MiB\nMetadata, single: total=512.00MiB\n"
        dev_dir = self.tmp / "dev"
        dev_dir.mkdir()
        real_dev = dev_dir / "vda2"
        real_dev.write_text("")
        alias_dev = dev_dir / "by-uuid-abc"
        alias_dev.symlink_to(real_dev)

        self.run_tune(
            root_source=f"{real_dev}[/@]",
            btrfs_df=single_df,
            fstab_text=f"UUID=abc / btrfs rw,noatime,compress=zstd,subvol=/@ 0 0\n{alias_dev} /home btrfs rw,noatime,compress=no,subvol=/@home 0 0\n",
        )
        self.assertEqual(self.log.read_text(), "")

        self.run_tune(
            root_source=f"{real_dev}[/@]",
            btrfs_df=single_df,
            blkid_map={"PARTUUID=root-part": str(alias_dev)},
            fstab_text="UUID=abc / btrfs rw,noatime,compress=zstd,subvol=/@ 0 0\nPARTUUID=root-part /home btrfs rw,noatime,compress=no,subvol=/@home 0 0\n",
        )
        self.assertEqual(self.log.read_text(), "")

        self.run_tune(
            root_source=f"{real_dev}[/@]",
            btrfs_df=single_df,
            fstab_text=f"{alias_dev} / btrfs rw,noatime,compress=zstd,subvol=/@ 0 0\nUUID=other /mnt/usb btrfs rw,noatime,compress=no,subvol=/@usb 0 0\n/dev/vdb1 /mnt/data btrfs rw,noatime,compress=zstd:3,subvol=/@data 0 0\n",
        )
        self.assertEqual(self.log.read_text().splitlines(), [
            f"mount -o remount,compress=zstd:1,noatime {real_dev} /",
        ])

    def test_logs_warning_and_exits_zero_on_tool_failure(self):
        result = self.run_tune(balance_rc=1, mount_rc=1)
        self.assertFalse(self.stamp.exists())
        self.assertIn("skipped btrfs single-metadata balance", result.stderr)
        self.assertIn("skipped btrfs compress=zstd:1 remount", result.stderr)

    def test_post_upgrade_enables_and_starts_disk_tuning_once(self):
        self.write_tool("systemctl", '''
printf "systemctl %s\\n" "$*" >>"$TEST_LOG"
if [[ $1 == is-enabled && $2 == try-omarchy-disk-tuning.service ]]; then
  echo "$DISK_STATE"
fi
''')
        self.write_tool("vercmp", 'python3 -c \'import re, sys; a, b = (tuple(map(int, re.split(r"[.-]", v))) for v in sys.argv[1:3]); print((a > b) - (a < b))\' "$@"')
        for old, state, expect_start in (("0.1.0-59", "enabled", True), ("0.1.0-59", "disabled", False), ("0.1.0-60", "enabled", False)):
            with self.subTest(old=old, state=state):
                self.log.write_text("")
                subprocess.run(["/bin/bash", "-c", 'source "$1"; post_upgrade 0.1.0-60 "$2"', "bash",
                                str(PACKAGE / "try-omarchy.install"), old], check=True,
                               capture_output=True, text=True, env={
                                   **os.environ, "PATH": f"{self.bin}:{os.environ['PATH']}",
                                   "TEST_LOG": str(self.log), "DISK_STATE": state,
                               })
                lines = self.log.read_text().splitlines()
                if old == "0.1.0-59":
                    self.assertIn("systemctl preset try-omarchy-disk-tuning.service", lines)
                    if expect_start:
                        self.assertIn("systemctl start --no-block try-omarchy-disk-tuning.service", lines)
                    else:
                        self.assertNotIn("systemctl start --no-block try-omarchy-disk-tuning.service", lines)
                else:
                    self.assertNotIn("systemctl preset try-omarchy-disk-tuning.service", lines)


class MacShareMountTests(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp(prefix="mac-share-test-"))
        self.addCleanup(shutil.rmtree, self.tmp, True)
        self.bin = self.tmp / "bin"
        self.bin.mkdir()
        self.log = self.tmp / "mounts.log"
        self.mount_point = self.tmp / "mnt/mac"
        self.virtiofs_root = self.tmp / "sys/fs/virtiofs"
        self.virtio_root = self.tmp / "sys/bus/virtio/drivers/9pnet_virtio"
        self.virtio_devices = self.tmp / "sys/bus/virtio/devices"
        self.cmdline = self.tmp / "cmdline"
        self.cmdline.write_text("omarchy.shared_folder_name=V29yaw\n")
        for path in (self.virtiofs_root, self.virtio_root, self.virtio_devices):
            path.mkdir(parents=True)
        for name, body in (
            ("modprobe", "exit 0"),
            ("mountpoint", "exit 1"),
            ("install", 'mkdir -p "${@: -1}"'),
            ("mount", 'printf "%s\\n" "$*" >>"$TEST_LOG"; if [[ ${FAIL_VIRTIOFS:-0} == 1 && $* == *"-t virtiofs "* ]]; then exit 1; fi; exit 0'),
        ):
            script = self.bin / name
            script.write_text(f"#!/bin/bash\n{body}\n")
            script.chmod(0o755)
        self.env = {
            **os.environ,
            "PATH": f"{self.bin}:{os.environ['PATH']}",
            "TEST_LOG": str(self.log),
            "OMARCHY_MAC_SHARE_MOUNT_POINT": str(self.mount_point),
            "OMARCHY_MAC_SHARE_VIRTIOFS_ROOT": str(self.virtiofs_root),
            "OMARCHY_MAC_SHARE_VIRTIO_ROOT": str(self.virtio_root),
            "OMARCHY_MAC_SHARE_VIRTIO_DEVICES_ROOT": str(self.virtio_devices),
            "OMARCHY_MAC_SHARE_CMDLINE": str(self.cmdline),
        }

    def run_share(self, *args, extra_env=None):
        return subprocess.run(
            [str(FILES / "usr/bin/omarchy-native-mac-share"), *args],
            capture_output=True,
            text=True,
            check=True,
            env={**self.env, **(extra_env or {})},
        )

    def test_prefers_virtiofs_when_available(self):
        (self.virtiofs_root / "0").mkdir()
        (self.virtiofs_root / "0/tag").write_text("mac\n")
        (self.virtio_root / "virtio1").mkdir()
        (self.virtio_root / "virtio1/mount_tag").write_bytes(b"mac\x00")
        self.run_share("--mount")
        self.assertEqual(self.log.read_text().splitlines(), [f"-t virtiofs mac {self.mount_point}"])

    def test_falls_back_to_9p_readahead_when_virtiofs_mount_fails(self):
        (self.virtiofs_root / "0").mkdir()
        (self.virtiofs_root / "0/tag").write_text("mac\n")
        (self.virtio_root / "virtio1").mkdir()
        (self.virtio_root / "virtio1/mount_tag").write_bytes(b"mac\x00")
        self.run_share("--mount", extra_env={"FAIL_VIRTIOFS": "1"})
        self.assertEqual(
            self.log.read_text().splitlines(),
            [
                f"-t virtiofs mac {self.mount_point}",
                f"-t 9p -o trans=virtio,version=9p2000.L,msize=1048576,cache=readahead mac {self.mount_point}",
            ],
        )

    def test_mounts_9p_readahead_when_only_9p_device_exists(self):
        (self.virtio_root / "virtio1").mkdir()
        (self.virtio_root / "virtio1/mount_tag").write_bytes(b"mac\x00")
        self.run_share("--mount")
        self.assertEqual(
            self.log.read_text().splitlines(),
            [f"-t 9p -o trans=virtio,version=9p2000.L,msize=1048576,cache=readahead mac {self.mount_point}"],
        )

    def _run_upgrade_hook(self, fstype, umount_ok, has_virtiofs, old_version="0.1.0-61", new_version="0.1.0-62", source="mac"):
        calls = self.tmp / "upgrade.log"
        calls.write_text("")
        for name, body in (
            ("systemctl", "exit 0"),
            ("vercmp", '#!/usr/bin/python3\nimport re, sys\na, b = (tuple(map(int, re.split(r"[.-]", v))) for v in sys.argv[1:3])\nprint((a > b) - (a < b))'),
            ("findmnt", f'if [[ $* == *FSTYPE,SOURCE* ]]; then echo "{fstype} {source}"; else echo "{fstype}"; fi'),
            ("umount", f'printf "umount %s\\n" "$*" >>"$UPGRADE_LOG"; exit {0 if umount_ok else 1}'),
            ("fake-mac-share", 'printf "share %s\\n" "$*" >>"$UPGRADE_LOG"; exit 0'),
        ):
            script = self.bin / name
            script.write_text(f"{body}\n" if body.startswith("#!") else f"#!/bin/bash\n{body}\n")
            script.chmod(0o755)
        tag_dir = self.virtiofs_root / "0"
        if has_virtiofs:
            tag_dir.mkdir(exist_ok=True)
            (tag_dir / "tag").write_text("mac\n")
        elif tag_dir.exists():
            shutil.rmtree(tag_dir)
        subprocess.run(
            ["/bin/bash", "-c", 'source "$1"; post_upgrade "$2" "$3"', "bash",
             str(PACKAGE / "try-omarchy.install"), new_version, old_version],
            check=True,
            capture_output=True,
            text=True,
            env={
                **self.env,
                "UPGRADE_LOG": str(calls),
                "OMARCHY_MAC_SHARE_BIN": str(self.bin / "fake-mac-share"),
            },
        )
        return calls.read_text().splitlines()

    def test_upgrade_hook_remounts_non_busy_9p_share_to_virtiofs(self):
        self.assertEqual(
            self._run_upgrade_hook("9p", umount_ok=True, has_virtiofs=True),
            [f"umount {self.mount_point}", "share --mount"],
        )

    def test_upgrade_hook_keeps_busy_or_non_9p_or_legacy_app_share_alone(self):
        self.assertEqual(
            self._run_upgrade_hook("9p", umount_ok=True, has_virtiofs=True, source="other"),
            [],
        )
        self.assertEqual(
            self._run_upgrade_hook("9p", umount_ok=False, has_virtiofs=True),
            [f"umount {self.mount_point}"],
        )
        self.assertEqual(
            self._run_upgrade_hook("9p", umount_ok=True, has_virtiofs=False),
            [],
        )
        self.assertEqual(
            self._run_upgrade_hook("virtiofs", umount_ok=True, has_virtiofs=True),
            [],
        )


if __name__ == "__main__":
    unittest.main()
