#!/usr/bin/env python3
"""Exercise the actual VirGL row copy and Cocoa cursor callbacks without booting a VM."""

from __future__ import annotations

import hashlib
import os
from pathlib import Path
import shlex
import subprocess
import sys
import tempfile
import unittest


MACOS = Path(__file__).resolve().parents[1]
COCOA = MACOS / "patches/qemu-cocoa-native-cursor.patch"
VIRGL = MACOS / "patches/virgl-cursor-orientation.patch"


def patched(path: Path) -> str:
    return "\n".join(
        line[1:] for line in path.read_text(encoding="utf-8").splitlines()
        if line.startswith((" ", "+")) and not line.startswith("+++")
    )


def native_branch(source: str, marker: str) -> str:
    start = source.rindex("    if (native_pointer_enabled) {", 0, source.index(marker))
    return source[start:source.index("\n    }", start) + len("\n    }")]


class NativeCursorTests(unittest.TestCase):
    def test_cursor_tracking_leaves_input_and_activation_to_appkit(self) -> None:
        changes = "\n".join(line[1:] for line in COCOA.read_text(encoding="utf-8").splitlines()
                            if line.startswith(("+", "-")) and not line.startswith(("+++", "---")))
        self.assertIn("options |= NSTrackingCursorUpdate;", changes)
        self.assertIn("[super cursorUpdate:event]", changes)
        resume = patched(COCOA).split("[self raiseAllKeys];", 1)[1].split("\n}", 1)[0]
        self.assertIn("else if (native_pointer_enabled)", resume)
        self.assertIn("[heads[i].view refreshNativePointer:YES]", resume)
        self.assertNotRegex(changes, r"\b(?:CGS|SLS)[A-Z]|\bactivate(?:\]|[A-Z])")
        for token in ("NSTrackingActiveAlways", "dlsym", "CursorRectsWhenInactive",
                      "handleMouseEvent:", "qemu_input_", "grabMouse]", "keyboard_released =",
                      "makeKey", "orderFront", "orderWindow:"):
            self.assertNotIn(token, changes)

    def test_runtime_checks_both_patches_before_applying_them(self) -> None:
        builder = (MACOS / "build-qemu-gpu-runtime.sh").read_text(encoding="utf-8")
        for patch, name, tree in (
            (COCOA, "native_cursor_patch", "source_dir"),
            (VIRGL, "cursor_orientation_patch", "virgl_source"),
        ):
            with self.subTest(patch=patch.name):
                self.assertIn(f"{name}_sha256={hashlib.sha256(patch.read_bytes()).hexdigest()}", builder)
                check = f'verify_file_sha "{patch.name}" "${name}" "${name}_sha256"'
                apply = f'patch -d "${tree}" -p1 -f -i "${name}"'
                self.assertLess(builder.index(check), builder.index(apply))

    @unittest.skipUnless(sys.platform == "darwin", "requires AppKit")
    def test_shape_orientation_hotspot_motion_and_focus(self) -> None:
        cocoa, virgl = patched(COCOA), patched(VIRGL)
        start = cocoa.index("- (BOOL)nativePointerHere\n{")
        focus = cocoa[start:cocoa.index("\n}", start) + 2]
        shape = cocoa[cocoa.index("static bool cocoa_native_shape_valid"):
                      cocoa.index("@implementation QemuCocoaView")]
        fields = cocoa[cocoa.index("    bool placed;"):cocoa.index("    int desktop_x;")]
        rows = virgl[virgl.index("for (h = 0;"):].rstrip()
        source = (HARNESS.replace("@@SHAPE@@", shape)
                  .replace("@@FOCUS@@", focus)
                  .replace("@@FIELDS@@", fields)
                  .replace("@@DEFINE@@", native_branch(cocoa, "head->cursor_dirty = true;"))
                  .replace("@@MOVE@@", native_branch(cocoa, "head->cursor_dirty = false;"))
                  .replace("@@ROWS@@", rows))
        with tempfile.TemporaryDirectory() as directory:
            main = Path(directory) / "cursor.m"
            binary = Path(directory) / "cursor"
            main.write_text(source, encoding="utf-8")
            compiler = shlex.split(os.environ.get("CC", "cc"))
            subprocess.run(compiler + ["-Wall", "-Wextra", "-Werror", "-fblocks", "-framework", "AppKit",
                                       str(main), "-o", str(binary)], check=True)
            subprocess.run([str(binary)], check=True)


HARNESS = r"""
#import <AppKit/AppKit.h>
#include <assert.h>

@@SHAPE@@

static void copy_rows(void *data, void *data2, bool top)
{
    struct {
        struct { unsigned width0, height0; } base;
        bool y_0_top;
    } resource = {{64, 64}, top}, *res = &resource;
    unsigned h, blsize = 4;
    @@ROWS@@
    }
}

static void test_cursor(bool top)
{
    uint32_t guest[64][64] = {0}, pixels[64][64], output[64][64];
    guest[top ? 59 : 4][6] = 0xff146af2;
    guest[top ? 18 : 45][32] = 0xfffd8430;
    copy_rows(guest, pixels, top);
    NSData *data = [NSData dataWithBytes:pixels length:sizeof pixels];
    NSSize scale = NSMakeSize(.5, .5);
    NSCursor *cursor = cocoa_native_pointer(data, 64, 64, 6, 4, scale);
    assert(cursor && NSEqualSizes(cursor.image.size, NSMakeSize(32, 32)));
    assert(NSEqualPoints(cursor.hotSpot, NSMakePoint(3, 2)));
    CGImageRef image = [cursor.image CGImageForProposedRect:NULL context:nil hints:nil];
    assert(image && CGImageGetWidth(image) == 64 && CGImageGetHeight(image) == 64);
    CGColorSpaceRef rgb = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGContextRef ctx = CGBitmapContextCreate(output, 64, 64, 8, 64*4, rgb,
        (CGBitmapInfo)kCGBitmapByteOrder32Little | (CGBitmapInfo)kCGImageAlphaPremultipliedFirst);
    assert(ctx);
    CGContextSetBlendMode(ctx, kCGBlendModeCopy);
    CGContextDrawImage(ctx, CGRectMake(0, 0, 64, 64), image);
    assert(output[4][6] == 0xff146af2 && output[45][32] == 0xfffd8430);
    assert(output[59][6] == 0 && output[18][32] == 0);
    CGContextRelease(ctx);
    CGColorSpaceRelease(rgb);

    cursor = cocoa_native_pointer(data, 64, 64, 6, 4, NSMakeSize(1, .5));
    assert(NSEqualSizes(cursor.image.size, NSMakeSize(64, 32)));
    assert(NSEqualPoints(cursor.hotSpot, NSMakePoint(6, 2)));
    assert(!cocoa_native_pointer(data, 64, 64, 64, 1, scale));
    assert(!cocoa_native_pointer(data, 64, 64, 1, -1, scale));
    assert(!cocoa_native_pointer(data, 128, 64, 1, 1, scale));
    assert(!cocoa_native_pointer(data, 64, 64, 1, 1, NSZeroSize));
    assert(!cocoa_native_shape_valid(129, 1, 1, 0));
}

typedef struct {
    int width, height, hot_x, hot_y;
    uint32_t data[4];
} QEMUCursor;

static bool native_pointer_enabled = true;
static int reads, updates;
static dispatch_block_t pending;
static QEMUCursor shape = {2, 2, 0, 1, {0, 0, 0, 0xff123456}};
static QEMUCursor expected;

static QEMUCursor *qemu_console_get_cursor(void *con)
{
    assert(con == &shape);
    reads++;
    return &shape;
}

static bool keyboard_released, menuTracking, isAbsoluteEnabled = true;
static NSInteger topWindow = 1;

@interface TestView : NSObject
@property (getter=isActive) BOOL active;
@property BOOL vmHasTheKeyboard;
@end
@implementation TestView
- (id)window { return self; }
- (BOOL)isVisible { return YES; }
- (BOOL)isOnActiveSpace { return YES; }
- (id)attachedSheet { return nil; }
- (id)modalWindow { return nil; }
- (NSInteger)windowNumber { return 1; }
+ (NSInteger)windowNumberAtPoint:(NSPoint)p belowWindowWithWindowNumber:(NSInteger)n { return topWindow; }
+ (NSPoint)mouseLocation { return NSMakePoint(5, 5); }
- (NSPoint)convertPointFromScreen:(NSPoint)p { return p; }
- (NSPoint)convertPoint:(NSPoint)p fromView:(id)view { return p; }
- (NSRect)visibleRect { return NSMakeRect(0, 0, 10, 10); }

#define NSApp self
#define NSWindow TestView
#define NSEvent TestView
@@FOCUS@@
#undef NSEvent
#undef NSWindow
#undef NSApp

- (void)nativePixels:(NSData *)pixels width:(int)width height:(int)height
               hotX:(int)hotX hotY:(int)hotY
{
    updates++;
    assert(width == expected.width && height == expected.height);
    assert(hotX == expected.hot_x && hotY == expected.hot_y);
    assert(pixels.length == sizeof expected.data);
    assert(!memcmp(pixels.bytes, expected.data, sizeof expected.data));
}
@end

static void test_pointer_focus(TestView *view)
{
    view.vmHasTheKeyboard = YES;
    assert(![view nativePointerHere]);
    view.active = YES;
    assert([view nativePointerHere]);
    view.vmHasTheKeyboard = NO;
    assert(![view nativePointerHere]);
    view.vmHasTheKeyboard = YES;
    keyboard_released = true;
    assert(![view nativePointerHere]);
    keyboard_released = false;
    assert([view nativePointerHere]);
    topWindow = 2;
    assert(![view nativePointerHere]);
    topWindow = 1;
    assert([view nativePointerHere]);
}

typedef struct {
@@FIELDS@@
    TestView *view;
} Head;

static void enqueue(dispatch_block_t task)
{
    assert(!pending);
    pending = [task copy];
}

static void deliver(void)
{
    assert(pending);
    pending();
    [pending release];
    pending = nil;
}

#define dispatch_async(queue, task) enqueue(task)
static void define(Head *head)
{
@@DEFINE@@
    abort();
}

static void move(Head *head, bool on)
{
    struct { void *con; } listener = {&shape}, *dcl = &listener;
@@MOVE@@
    abort();
}
#undef dispatch_async

static void update(Head *head, bool on)
{
    define(head);
    assert(!pending);
    move(head, on);
}

int main(void)
{
    @autoreleasepool {
        test_cursor(false);
        test_cursor(true);
        Head head = {.view = [[TestView alloc] init]};
        test_pointer_focus(head.view);
        expected = shape;
        update(&head, true);
        // The guest can reuse its storage while the main queue is busy.
        shape.data[3] = 0;
        deliver();
        NSData *original = head.cursor_pixels;
        assert(original);

        for (int i = 0; i < 1000; i++) move(&head, true);
        assert(!pending && reads == 1 && updates == 1);
        // Disabling the hardware cursor plane must keep the last Mac shape.
        shape.data[3] = 0xff989898;
        update(&head, false);
        move(&head, false);
        move(&head, true);
        assert(!pending && reads == 1 && head.cursor_pixels == original);
        shape = expected;
        update(&head, true);
        assert(!pending && head.cursor_pixels == original);

        // Zero alpha also means no change, even with nonzero RGB.
        shape.data[3] = 0x00123456;
        update(&head, true);
        assert(!pending && head.cursor_pixels == original);
        shape = expected;
        update(&head, true);
        assert(!pending && head.cursor_pixels == original);

        // A changed final pixel or a hotspot alone requires a new shape.
        shape.data[3] = 0xff989898;
        expected = shape;
        update(&head, true);
        deliver();
        update(&head, true);
        assert(!pending && updates == 2);
        shape.hot_x = 1;
        expected = shape;
        update(&head, true);
        deliver();
        assert(updates == 3);
        [head.cursor_pixels release];
        [head.view release];
    }
    return 0;
}
"""


if __name__ == "__main__":
    unittest.main()
