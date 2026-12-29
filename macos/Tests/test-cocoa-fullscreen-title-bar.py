#!/usr/bin/env python3
"""Check, place and run the Cocoa full-screen title bar patch."""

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
PATCH = ROOT / "macos/patches/qemu-cocoa-fullscreen-title-bar.patch"
BUILDER = ROOT / "macos/build-qemu-gpu-runtime.sh"


def patched() -> str:
    """The patched side of every hunk: context and added lines."""
    lines = PATCH.read_text(encoding="utf-8").splitlines()
    body = lines[next(i for i, line in enumerate(lines) if line.startswith("@@")):]
    return "\n".join(line[1:] for line in body if line[:1] in (" ", "+"))


def added() -> str:
    return "\n".join(
        line[1:]
        for line in PATCH.read_text(encoding="utf-8").splitlines()
        if line.startswith("+") and not line.startswith("+++")
    )


def block(text: str, start: str) -> str:
    """A definition (not a declaration): start, its body, its closing brace."""
    begin = text.index(start + "\n{")
    return text[begin: text.index("\n}\n", begin) + 3]


LOOKUP = "static NSWindow *cocoa_full_screen_title_bar(NSWindow *window)"
UPDATE = "- (void) updateNotchTitleBar"
HIDE = "- (void) hideNotchTitleBar"
RESTORE = "- (void) restoreNotchTitleBar"
OBSERVE = ("- (void) observeValueForKeyPath:(NSString *)keyPath ofObject:(id)object\n"
           "                         change:(NSDictionary *)change context:(void *)context")
FAILED_EXIT = "- (void)windowDidFailToExitFullScreen:(NSWindow *)window"
NEXT_TURN = ("    dispatch_async(dispatch_get_main_queue(), ^{\n"
             "        [view updateNotchTitleBar];\n"
             "    });\n")


class CocoaFullscreenTitleBarTests(unittest.TestCase):
    def test_builder_verifies_and_applies_patch_last(self) -> None:
        builder = BUILDER.read_text(encoding="utf-8")
        digest = hashlib.sha256(PATCH.read_bytes()).hexdigest()
        self.assertIn(f"\nfullscreen_title_bar_patch_sha256={digest}\n", builder)
        self.assertIn("[[ -f $fullscreen_title_bar_patch && ! -L $fullscreen_title_bar_patch ]]", builder)
        self.assertIn('verify_file_sha "Try Omarchy Cocoa full-screen title bar patch"', builder)
        applied = re.findall(r'^patch -d "\$source_dir" -p1 -f -i "\$(\w+)"$', builder, re.M)
        self.assertEqual(applied[-2:], ["fullscreen_launch_patch", "fullscreen_title_bar_patch"])

    def test_public_appkit_only_and_appkits_window_stays_in_place(self) -> None:
        text = added()
        for private in ("NSClassFromString", "NSSelectorFromString", "NSToolbarFullScreenWindow",
                        "method_setImplementation", "method_exchangeImplementations", "objc_",
                        "dlsym", "SLS", "CGS"):
            self.assertNotIn(private, text)
        for change in ("orderOut", "removeChildWindow", "setParentWindow", "setStyleMask",
                       "styleMask", "setFrame", "close]"):
            self.assertNotIn(change, text)

    def test_title_bar_is_the_close_buttons_window_only_as_a_child(self) -> None:
        lookup = block(patched(), LOOKUP)
        self.assertIn("[[window standardWindowButton:NSWindowCloseButton] window]", lookup)
        self.assertIn("if (!titleBar || titleBar == window || [titleBar parentWindow] != window) {\n"
                      "        return nil;", lookup)

    def test_hidden_only_while_covering_the_strip_and_not_in_a_transition(self) -> None:
        update = block(patched(), UPDATE)
        self.assertIn("if (![self coversNotch] || head->full_screen_entering || notchLeaving) {\n"
                      "        [self restoreNotchTitleBar];\n        return;", update)
        self.assertNotIn("setAlphaValue", block(patched(), RESTORE))

    def test_level_and_reveal_updates_keep_it_hidden(self) -> None:
        text = patched()
        level = text[text.index("    } else if (!covered || notchLeaving) {"):]
        self.assertIn("    [self updateNotchTitleBar];", level[:level.index("\n}\n")])
        reveal = text[text.index("    if (reveal != notchReveal) {"):]
        self.assertIn("        [self updateNotchLevel];\n    } else {\n        [self updateNotchTitleBar];",
                      reveal[:reveal.index("\n}\n")])
        dealloc = text[text.index('COCOA_DEBUG("QemuCocoaView: dealloc\\n");'):]
        self.assertLess(dealloc.index("[self restoreNotchTitleBar];"), dealloc.index("CFRelease(eventsTap);"))

    def test_geometry_changes_look_again_on_the_next_main_queue_turn(self) -> None:
        text = patched()
        self.assertEqual(text.count(NEXT_TURN), 1)
        geometry = text[text.index("    [view updateUIInfo];\n    [view updateNotchLevel];\n"):]
        self.assertIn(NEXT_TURN + "}\n", geometry[:geometry.index("\n}\n") + 3])

    def test_a_failed_exit_clears_leaving(self) -> None:
        self.assertIn(FAILED_EXIT, added())
        self.assertIn("[cocoa_view_of_window(window) setNotchLeaving:false];", block(patched(), FAILED_EXIT))

    def test_title_bar_hides_and_comes_back(self) -> None:
        text = patched()
        lookup = block(text, LOOKUP)
        methods = "\n".join(block(text, start) for start in (UPDATE, HIDE, RESTORE, OBSERVE))
        failed_exit = block(text, FAILED_EXIT)
        self.assertIn(NEXT_TURN, text)
        with tempfile.TemporaryDirectory() as directory:
            work = Path(directory)
            source = work / "title_bar.m"
            source.write_text(
                f"""
#import <AppKit/AppKit.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>

#define CHECK(condition) \\
    do {{ if (!(condition)) {{ \\
        fprintf(stderr, "line %d: %s\\n", __LINE__, #condition); exit(1); \\
    }} }} while (0)

typedef struct {{ bool full_screen_entering; }} QemuCocoaHead;

@interface TestView : NSView
{{
@public
    QemuCocoaHead *head;
    bool covers;
    bool notchLeaving;
    NSWindow *notchTitleBar;
    BOOL notchTitleBarIgnoredMouse;
    void (^gone)(void);
}}
- (void) updateNotchTitleBar;
- (void) hideNotchTitleBar;
- (void) restoreNotchTitleBar;
- (void) setNotchLeaving:(bool)leaving;
@end

{lookup}
static char cocoa_title_bar_alpha_context;

@implementation TestView
- (bool) coversNotch
{{
    return covers;
}}

- (void) dealloc
{{
    [self restoreNotchTitleBar];
    gone();
    [gone release];
    [super dealloc];
}}

- (void) setNotchLeaving:(bool)leaving
{{
    notchLeaving = leaving;
    [self updateNotchTitleBar];
}}

{methods}
@end

static TestView *cocoa_view_of_window(NSWindow *window)
{{
    return (TestView *)[window contentView];
}}

@interface TestDelegate : NSObject <NSWindowDelegate>
@end

@implementation TestDelegate
{failed_exit}
@end

static void look_again(TestView *view)
{{
{NEXT_TURN}}}

static void run_main_queue(void)
{{
    __block bool done = false;

    dispatch_async(dispatch_get_main_queue(), ^{{ done = true; }});
    for (int i = 0; i < 100 && !done; i++) {{
        CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.05, true);
    }}
    CHECK(done);
}}

static NSWindow *make_window(NSWindowStyleMask style)
{{
    NSWindow *window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 640, 360)
                                                   styleMask:style
                                                     backing:NSBackingStoreBuffered
                                                       defer:YES];
    [window setReleasedWhenClosed:NO];
    return window;
}}

static bool hidden(NSWindow *bar)
{{
    return [bar alphaValue] == 0 && [bar ignoresMouseEvents] && [[bar contentView] isHidden];
}}

static bool usable(NSWindow *bar)
{{
    return ![bar ignoresMouseEvents] && ![[bar contentView] isHidden];
}}

int main(void)
{{
    @autoreleasepool {{
        [NSApplication sharedApplication];
        QemuCocoaHead head = {{ false }};
        NSWindow *window = make_window(NSWindowStyleMaskTitled | NSWindowStyleMaskClosable);
        NSWindow *bar = make_window(NSWindowStyleMaskBorderless);
        NSWindow *next = make_window(NSWindowStyleMaskBorderless);
        __block bool view_gone = false;

        @autoreleasepool {{
            TestView *view = [[TestView alloc] initWithFrame:NSMakeRect(0, 0, 640, 360)];
            NSButton *button = [window standardWindowButton:NSWindowCloseButton];

            view->head = &head;
            view->gone = [^{{ view_gone = true; }} copy];
            [window setContentView:view];

            /* The title bar is still in the VM's window: nothing to hide. */
            view->covers = true;
            CHECK(cocoa_full_screen_title_bar(window) == nil);
            [view updateNotchTitleBar];
            CHECK(view->notchTitleBar == nil && [window alphaValue] == 1 && usable(window));

            /* The close button's window is not the VM window's child. */
            [[bar contentView] addSubview:button];
            CHECK([[window standardWindowButton:NSWindowCloseButton] window] == bar);
            CHECK(cocoa_full_screen_title_bar(window) == nil);
            [view updateNotchTitleBar];
            CHECK(view->notchTitleBar == nil && [bar alphaValue] == 1 && usable(bar));

            /* AppKit attaches it after the notification; the next turn finds it. */
            look_again(view);
            [bar setParentWindow:window];
            CHECK(cocoa_full_screen_title_bar(window) == bar);
            CHECK(view->notchTitleBar == nil && usable(bar));
            run_main_queue();
            CHECK(view->notchTitleBar == bar && hidden(bar));

            /* A turn that runs once the way out has begun leaves it alone. */
            look_again(view);
            [view setNotchLeaving:true];
            [bar setAlphaValue:1];
            run_main_queue();
            CHECK(view->notchTitleBar == nil && [bar alphaValue] == 1 && usable(bar));
            view->notchLeaving = false;

            /* Below the strip and while entering, AppKit keeps its title bar. */
            view->covers = false;
            [view updateNotchTitleBar];
            CHECK([bar alphaValue] == 1 && usable(bar));
            view->covers = true;
            head.full_screen_entering = true;
            [view updateNotchTitleBar];
            CHECK([bar alphaValue] == 1 && usable(bar));
            head.full_screen_entering = false;

            [view updateNotchTitleBar];
            CHECK(hidden(bar));
            [bar setAlphaValue:1];
            CHECK(hidden(bar));
            [view updateNotchTitleBar];
            CHECK(hidden(bar));

            /* Leaving gives it back, and AppKit's fade runs undisturbed. */
            view->notchLeaving = true;
            [view updateNotchTitleBar];
            CHECK(view->notchTitleBar == nil && usable(bar));
            [bar setAlphaValue:0.5];
            CHECK([bar alphaValue] == 0.5);

            /* A failed exit is still over the strip: hide it again. */
            TestDelegate *delegate = [[TestDelegate alloc] init];
            CHECK([delegate respondsToSelector:@selector(windowDidFailToExitFullScreen:)]);
            [delegate windowDidFailToExitFullScreen:window];
            [delegate release];
            CHECK(!view->notchLeaving && view->notchTitleBar == bar && hidden(bar));

            /* A new title bar window takes over; the old one is let go. */
            [view updateNotchTitleBar];
            CHECK(hidden(bar));
            [[next contentView] addSubview:button];
            [next setParentWindow:window];
            [view updateNotchTitleBar];
            CHECK(view->notchTitleBar == next && hidden(next) && usable(bar));

            /* Off the strip while still in full screen. */
            view->covers = false;
            [view updateNotchTitleBar];
            CHECK(view->notchTitleBar == nil && usable(next));
            [next setAlphaValue:1];
            CHECK([next alphaValue] == 1);

            /* The view can go first. */
            view->covers = true;
            [view updateNotchTitleBar];
            CHECK(hidden(next));
            [window setContentView:nil];
            [view release];
        }}
        CHECK(view_gone);
        [next setAlphaValue:1];
        CHECK([next alphaValue] == 1 && usable(next));

        CHECK(![window isVisible] && ![bar isVisible] && ![next isVisible]);
        [next setParentWindow:nil];
        [bar setParentWindow:nil];
    }}
    return 0;
}}
""",
                encoding="utf-8",
            )
            compiler = shlex.split(os.environ.get("CC", "cc"))
            binary = work / "title_bar"
            subprocess.run(
                compiler + ["-fno-objc-arc", "-mmacosx-version-min=15.0", "-Wall", "-Wextra", "-Werror",
                            "-Wno-unused-parameter", str(source), "-framework", "AppKit", "-o", str(binary)],
                check=True,
            )
            result = subprocess.run([str(binary)], capture_output=True, text=True)
            self.assertEqual(result.returncode, 0, result.stderr)


if __name__ == "__main__":
    unittest.main()
