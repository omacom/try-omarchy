#!/usr/bin/env python3
"""Check the Cocoa full-screen launch patch and compile its helpers."""

from __future__ import annotations

import hashlib
import os
from pathlib import Path
import re
import shlex
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[2]
PATCH = ROOT / "macos/patches/qemu-cocoa-fullscreen-launch.patch"
MULTI_DISPLAY_PATCH = ROOT / "macos/patches/qemu-cocoa-multi-display.patch"
BUILDER = ROOT / "macos/build-qemu-gpu-runtime.sh"


def patched(path: Path = PATCH) -> str:
    lines = path.read_text(encoding="utf-8").splitlines()
    body = lines[next(i for i, line in enumerate(lines) if line.startswith("@@")):]
    return "\n".join(line[1:] for line in body if line[:1] in (" ", "+"))


def lines(prefix: str) -> str:
    return "\n".join(
        line[1:]
        for line in PATCH.read_text(encoding="utf-8").splitlines()
        if line.startswith(prefix) and not line.startswith(prefix * 3)
    )


def block(text: str, start: str) -> str:
    begin = text.index(start + "\n{")
    return text[begin: text.index("\n}\n", begin) + 3]


class CocoaFullscreenLaunchTests(unittest.TestCase):
    def test_builder_verifies_and_applies_patch_after_side_buttons(self) -> None:
        builder = BUILDER.read_text(encoding="utf-8")
        expected = re.search(r"^fullscreen_launch_patch_sha256=([a-f0-9]{64})$", builder, re.M)
        self.assertIsNotNone(expected)
        self.assertEqual(hashlib.sha256(PATCH.read_bytes()).hexdigest(), expected.group(1))
        self.assertIn('verify_file_sha "Try Omarchy Cocoa full-screen launch patch"', builder)
        applied = re.findall(r'^patch -d "\$source_dir" -p1 -f -i "\$(\w+)"$', builder, re.M)
        self.assertEqual(applied[-3:], ["side_buttons_patch", "fullscreen_launch_patch",
                                        "fullscreen_title_bar_patch"])

    def test_resizable_is_set_before_adding_heads_and_entering_full_screen(self) -> None:
        text = patched()
        removed = lines("-")
        self.assertIn("heads[i].window.styleMask |= NSWindowStyleMaskResizable;", removed)
        set_resizable = text.index("heads[0].window.styleMask |= NSWindowStyleMaskResizable;")
        clear_aspect = text.index("[heads[0].window setContentResizeIncrements:NSMakeSize(1, 1)];")
        add_heads = text.index("cocoa_add_heads(controller);")
        self.assertLess(set_resizable, clear_aspect)
        self.assertLess(clear_aspect, add_heads)
        multi = MULTI_DISPLAY_PATCH.read_text(encoding="utf-8")
        self.assertLess(multi.index("cocoa_add_heads(controller);"),
                        multi.index("cocoa_enter_full_screen(0);"))

    def test_resize_window_declared_and_quiet_while_full_screen_is_wanted_or_entering(self) -> None:
        text = patched()
        self.assertIn("- (void) resizeWindow;", text)
        resize = text[text.index("NSWindowStyleMask styleMask = [[self window] styleMask];"):]
        guard = resize.index("if ((styleMask & NSWindowStyleMaskFullScreen) ||\n"
                             "        head->full_screen_entering || (head->full_screen_wanted && head->full_screen_retry_pending)) {")
        resizable = resize.index("if (styleMask & NSWindowStyleMaskResizable) {")
        self.assertLess(guard, resizable)

    def test_late_full_screen_failure_recovers_and_avoids_stuck_flag(self) -> None:
        text = patched()
        self.assertIn("bool full_screen_retry_pending;", text)
        self.assertIn("head->full_screen_wanted = false;\n"
                      "        cocoa_apply_zoom_to_fit(head->window);\n"
                      "        [head->view resizeWindow];", text)
        self.assertIn("if (!head->full_screen_retry_pending) {", text)
        self.assertIn("head->full_screen_retry_pending = false;\n"
                      "            cocoa_enter_full_screen(index);", text)
        self.assertIn("head->full_screen_entering = false;\n"
                      "    warn_report(\"Try Omarchy: display %u failed to enter full screen (active %d, level %ld)\",\n"
                      "                head->index + 1, [NSApp isActive], (long)[window level]);\n"
                      "    if (head->full_screen_wanted) {\n"
                      "        if (!head->full_screen_retry_pending) {\n"
                      "            cocoa_enter_full_screen(head->index);\n"
                      "        }\n"
                      "    } else {\n"
                      "        cocoa_apply_zoom_to_fit(window);\n"
                      "        [head->view resizeWindow];\n"
                      "    }", text)

    def test_zoom_to_fit_leaves_full_screen_windows_alone_until_exit(self) -> None:
        text = patched()
        helper = block(text, "static void cocoa_apply_zoom_to_fit(NSWindow *window)")
        self.assertIn("styleMask |= NSWindowStyleMaskResizable;", helper)
        self.assertIn("styleMask &= ~NSWindowStyleMaskResizable;", helper)
        toggle = block(text, "- (void)zoomToFit:(id) sender")
        self.assertIn("zoom_to_fit_enabled = !zoom_to_fit_enabled;", toggle)
        self.assertIn("if (([window styleMask] & NSWindowStyleMaskFullScreen) ||\n"
                      "            heads[i].full_screen_entering || (heads[i].full_screen_wanted && heads[i].full_screen_retry_pending)) {\n"
                      "            continue;\n        }", toggle)
        self.assertIn("cocoa_apply_zoom_to_fit(window);", toggle)
        self.assertIn("[view setNotchLeaving:false];\n"
                      "    cocoa_apply_zoom_to_fit([view window]);\n"
                      "    [view resizeWindow];", text)

    def test_mouse_exit_in_camera_strip(self) -> None:
        method = block(patched(), "- (void) mouseExited:(NSEvent *)event")
        vm_has_keyboard = block(patched(MULTI_DISPLAY_PATCH), "- (bool) vmHasTheKeyboard")
        source = """
#import <AppKit/AppKit.h>
#include <stdbool.h>
#include <assert.h>

static NSPoint point;
static bool keyboard_released, active, key, other_head_key, immersive, covered;
static NSInteger level;
static CGFloat cocoa_notch_strip(NSScreen *screen) { return screen ? 38 : 0; }
static bool cocoa_head_window_is_key(void) { return key || other_head_key; }

@interface Probe : NSObject {
@public
    BOOL isAbsoluteEnabled, isMouseGrabbed, menuTracking, notchLeaving;
    struct { bool full_screen_entering; } *head;
}
@end
@implementation Probe
- (NSWindow *)window { return (NSWindow *)self; }
- (NSScreen *)screen { return (NSScreen *)self; }
- (NSRect)frame { return NSMakeRect(-1710, 40, 1710, 1112); }
- (BOOL)isActive { return active; }
- (BOOL)isKeyWindow { return key; }
- (NSInteger)level { return level; }
- (bool)usesImmersivePointerTracking { return immersive; }
- (bool)coversNotch { return covered; }
- (void)ungrabMouse { isMouseGrabbed = NO; }
+ (NSPoint)mouseLocation { return point; }
#undef NSApp
#define NSApp self
#define NSEvent Probe
""" + vm_has_keyboard + method + """
@end

int main(void) {
    Probe *p = [Probe new];
    p->head = calloc(1, sizeof *p->head);
    p->isAbsoluteEnabled = YES;
    for (int i = 0; i < 14; ++i) {
        p->isMouseGrabbed = YES;
        point = NSMakePoint(-1690, 1133);
        if (i == 1) point.y = 1152;
        if (i == 3) point.y = 1100;
        if (i == 4) point.x = 1;
        active = i != 5;
        key = i != 2 && i != 6;
        other_head_key = i == 2;
        level = i == 7 ? NSNormalWindowLevel : NSStatusWindowLevel;
        immersive = i != 8;
        covered = i != 9;
        keyboard_released = i == 10;
        p->menuTracking = i == 11;
        p->notchLeaving = i == 12;
        p->head->full_screen_entering = i == 13;
        [p mouseExited:nil];
        assert(p->isMouseGrabbed == (i < 3));
    }
    free(p->head);
    [p release];
    return 0;
}
"""
        with tempfile.TemporaryDirectory() as directory:
            binary = Path(directory) / "exit"
            compiler = shlex.split(os.environ.get("CC", "cc"))
            subprocess.run(compiler + ["-Wall", "-Werror", "-x", "objective-c", "-",
                                       "-framework", "AppKit", "-o", str(binary)],
                           input=source, text=True, check=True)
            subprocess.run([str(binary)], check=True)

    def test_window_server_bounds_check_and_aspect_clear_compile_and_run(self) -> None:
        text = patched()
        self.assertIn("bool notchBoundsWarned;", text)
        self.assertIn("if (covered && !head->full_screen_entering && !notchLeaving)", text)
        self.assertIn("} else if (!covered || notchLeaving) {\n        notchBoundsWarned = false;", text)
        self.assertIn("if (differs && !notchBoundsWarned)", text)
        self.assertIn("warn_report(\"Try Omarchy: WindowServer bounds", text)
        helper = block(text, "static bool cocoa_window_server_bounds(NSWindow *window, CGRect *bounds)")
        with tempfile.TemporaryDirectory() as directory:
            work = Path(directory)
            source = work / "ws_bounds.m"
            source.write_text(
                f"""
#import <AppKit/AppKit.h>
#include <assert.h>
#include <stdbool.h>

{helper}

int main(void)
{{
    CGRect bounds = CGRectZero;
    assert(!cocoa_window_server_bounds(nil, &bounds));
    @autoreleasepool {{
        NSWindow *window = [[NSWindow alloc]
            initWithContentRect:NSMakeRect(0, 0, 640, 360)
                      styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable
                        backing:NSBackingStoreBuffered
                          defer:YES];
        [window setContentAspectRatio:NSMakeSize(16, 9)];
        assert(NSEqualSizes([window contentAspectRatio], NSMakeSize(16, 9)));
        window.styleMask |= NSWindowStyleMaskResizable;
        [window setContentResizeIncrements:NSMakeSize(1, 1)];
        assert(NSEqualSizes([window contentAspectRatio], NSZeroSize));
        assert(NSEqualSizes([window contentResizeIncrements], NSMakeSize(1, 1)));
        [window release];
    }}
    return 0;
}}
""",
                encoding="utf-8",
            )
            compiler = shlex.split(os.environ.get("CC", "cc"))
            binary = work / "ws_bounds"
            subprocess.run(
                compiler + ["-fno-objc-arc", "-mmacosx-version-min=15.0", "-Wall", "-Wextra",
                            "-Werror", str(source), "-framework", "AppKit", "-o", str(binary)],
                check=True,
            )
            subprocess.run([str(binary)], check=True)


if __name__ == "__main__":
    unittest.main()
