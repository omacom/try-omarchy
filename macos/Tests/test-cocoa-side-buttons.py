#!/usr/bin/env python3
"""Compile the Cocoa other-button mapping without AppKit and check where it is used."""

from __future__ import annotations

import hashlib
import os
from pathlib import Path
import re
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[2]
PATCH = ROOT / "macos/patches/qemu-cocoa-side-buttons.patch"
BUILDER = ROOT / "macos/build-qemu-gpu-runtime.sh"


def patched_cocoa() -> str:
    """ui/cocoa.m as the patch leaves it, hunk by hunk."""
    section = PATCH.read_text(encoding="utf-8").split("+++ b/ui/cocoa.m\n", 1)[1]
    return "\n".join(
        line[1:] if line[:1] in " +" else line
        for line in section.splitlines()
        if not line.startswith("-")
    )


def extract(source: str, start: str, end: str) -> str:
    begin = source.index(start)
    return source[begin:source.index(end, begin) + len(end)]


HARNESS = r"""
#include <assert.h>

typedef long NSInteger;
typedef enum {
    INPUT_BUTTON_LEFT,
    INPUT_BUTTON_MIDDLE,
    INPUT_BUTTON_RIGHT,
    INPUT_BUTTON_WHEEL_UP,
    INPUT_BUTTON_WHEEL_DOWN,
    INPUT_BUTTON_SIDE,
    INPUT_BUTTON_EXTRA,
} InputButton;

@@MAPPING@@

int main(void)
{
    assert(cocoa_other_mouse_button(2) == INPUT_BUTTON_MIDDLE);
    assert(cocoa_other_mouse_button(3) == INPUT_BUTTON_SIDE);
    assert(cocoa_other_mouse_button(4) == INPUT_BUTTON_EXTRA);
    assert(cocoa_other_mouse_button(5) == INPUT_BUTTON_MIDDLE);
    assert(cocoa_other_mouse_button(31) == INPUT_BUTTON_MIDDLE);
    return 0;
}
"""


class CocoaSideButtonTests(unittest.TestCase):
    def test_back_and_forward_buttons_map_to_side_and_extra(self) -> None:
        mapping = extract(patched_cocoa(), "static InputButton cocoa_other_mouse_button(", "\n}\n")
        with tempfile.TemporaryDirectory() as directory:
            work = Path(directory)
            (work / "mapping.c").write_text(HARNESS.replace("@@MAPPING@@", mapping), encoding="utf-8")
            subprocess.run([os.environ.get("CC", "cc"), "-std=c11", "-Wall", "-Werror",
                            "-o", str(work / "mapping"), str(work / "mapping.c")], check=True)
            subprocess.run([str(work / "mapping")], check=True)

    def test_other_button_handlers_use_the_event_button_number(self) -> None:
        cocoa = patched_cocoa()
        for handler, down in (("otherMouseDown", "true"), ("otherMouseUp", "false")):
            body = extract(cocoa, f"- (void) {handler}:(NSEvent *)event\n{{", "\n}\n")
            self.assertIn("button:cocoa_other_mouse_button([event buttonNumber])", body)
            self.assertIn(f"down:{down}];", body)
            self.assertNotIn("INPUT_BUTTON_MIDDLE", body)

    def test_ungrab_releases_side_and_extra(self) -> None:
        raise_all = extract(patched_cocoa(), "qemu_input_queue_btn(head->dcl.con, INPUT_BUTTON_LEFT", "    });")
        for button in ("LEFT", "RIGHT", "MIDDLE", "SIDE", "EXTRA"):
            self.assertIn(f"qemu_input_queue_btn(head->dcl.con, INPUT_BUTTON_{button}, false);", raise_all)

    def test_runtime_verifies_and_applies_it_after_the_release_key(self) -> None:
        builder = BUILDER.read_text(encoding="utf-8")
        expected = re.search(r"^side_buttons_patch_sha256=([a-f0-9]{64})$", builder, re.M)
        self.assertIsNotNone(expected)
        self.assertEqual(hashlib.sha256(PATCH.read_bytes()).hexdigest(), expected.group(1))
        self.assertIn('verify_file_sha "Try Omarchy Cocoa side-buttons patch"', builder)
        applied = re.findall(r'^patch -d "\$source_dir" -p1 -f -i "\$(\w+)"$', builder, re.M)
        self.assertEqual(applied[-4:], ["release_key_patch", "side_buttons_patch", "fullscreen_launch_patch",
                                        "fullscreen_title_bar_patch"])


if __name__ == "__main__":
    unittest.main()
