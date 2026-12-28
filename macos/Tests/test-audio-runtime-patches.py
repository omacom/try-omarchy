#!/usr/bin/env python3
"""Pins, order, naming and the main-loop QoS of the audio runtime patches."""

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
PATCHES = ROOT / "macos/patches"
BUILDER = ROOT / "macos/build-qemu-gpu-runtime.sh"
AUDIO = {
    "hda_no_catch_up_patch": "qemu-hda-no-catch-up.patch",
    "audio_capture_thread_patch": "qemu-sdl-audio-capture-thread.patch",
    "audio_playback_thread_patch": "qemu-sdl-audio-playback-thread.patch",
    "main_loop_qos_patch": "qemu-darwin-main-loop-qos.patch",
}


def apply_line(variable: str) -> str:
    return f'patch -d "$source_dir" -p1 -f -i "${variable}"'


def added(name: str) -> str:
    return "\n".join(line[1:] for line in (PATCHES / name).read_text(encoding="utf-8").splitlines()
                     if line.startswith("+") and not line.startswith("+++"))


class AudioRuntimePatchTests(unittest.TestCase):
    def test_builder_pins_each_patch(self) -> None:
        builder = BUILDER.read_text(encoding="utf-8")
        for variable, name in AUDIO.items():
            pinned = re.search(rf"^{variable}_sha256=([a-f0-9]{{64}})$", builder, re.M)
            self.assertIsNotNone(pinned, variable)
            self.assertEqual(hashlib.sha256((PATCHES / name).read_bytes()).hexdigest(), pinned.group(1), name)
            self.assertIn(f'"${variable}" "${variable}_sha256"', builder)

    def test_threading_and_pacing_follow_the_audio_route_and_recovery(self) -> None:
        builder = BUILDER.read_text(encoding="utf-8")
        order = [builder.index(apply_line(v)) for v in (
            "audio_device_patch", "audio_recovery_patch", "hda_no_catch_up_patch",
            "audio_capture_thread_patch", "audio_playback_thread_patch")]
        self.assertEqual(order, sorted(order))
        self.assertIn(apply_line("main_loop_qos_patch"), builder)

    def test_code_speaks_as_try_omarchy_and_credits_omacvm(self) -> None:
        for name in AUDIO.values():
            text = (PATCHES / name).read_text(encoding="utf-8")
            self.assertNotRegex(added(name), r"(?i)omacvm", name)
            self.assertIn("Adapted from OmacVM's patch of the same name (MIT,", text, name)
        self.assertIn('"Try Omarchy: HDA sound pacing %s"', added("qemu-hda-no-catch-up.patch"))
        self.assertIn("Try Omarchy: sound: the Mac's audio device works again", added("qemu-sdl-audio-playback-thread.patch"))

    def test_main_loop_qos_compiles_and_honours_the_opt_out(self) -> None:
        code = added("qemu-darwin-main-loop-qos.patch")
        function = code[code.index("static void tryomarchy_main_loop_qos(void)"):]
        function = function[: function.index("\n}\n") + 3]
        with tempfile.TemporaryDirectory() as directory:
            work = Path(directory)
            source = work / "qos.c"
            # QEMU runs its main loop on a thread of its own (qemu_main), which
            # starts below user-interactive; a process's first thread doesn't.
            source.write_text(
                "#include <pthread.h>\n#include <pthread/qos.h>\n#include <stdio.h>\n#include <stdlib.h>\n"
                "#include <string.h>\n\n"
                f"{function}\n"
                "static void *qemu_main(void *opaque)\n{\n    (void)opaque;\n    tryomarchy_main_loop_qos();\n"
                "    printf(\"%d\\n\", qos_class_self() == QOS_CLASS_USER_INTERACTIVE);\n    return NULL;\n}\n\n"
                "int main(void)\n{\n    pthread_t thread;\n    pthread_attr_t attributes;\n\n"
                "    pthread_attr_init(&attributes);\n"
                "    pthread_attr_set_qos_class_np(&attributes, QOS_CLASS_DEFAULT, 0);\n"
                "    pthread_create(&thread, &attributes, qemu_main, NULL);\n"
                "    pthread_join(thread, NULL);\n    return 0;\n}\n",
                encoding="utf-8",
            )
            binary = work / "qos"
            subprocess.run(shlex.split(os.environ.get("CC", "cc")) + [
                "-Wall", "-Wextra", "-Werror", str(source), "-o", str(binary)], check=True)
            environment = {k: v for k, v in os.environ.items() if k != "TRYOMARCHY_MAIN_LOOP_QOS"}
            raised = subprocess.run([str(binary)], capture_output=True, text=True, check=True, env=environment)
            self.assertEqual(raised.stderr.strip(), "Try Omarchy: main loop QoS: user-interactive")
            self.assertEqual(raised.stdout.strip(), "1")
            kept = subprocess.run([str(binary)], capture_output=True, text=True, check=True,
                                  env={**environment, "TRYOMARCHY_MAIN_LOOP_QOS": "default"})
            self.assertEqual(kept.stderr.strip(), "Try Omarchy: main loop QoS: default")
            self.assertEqual(kept.stdout.strip(), "0")

    def test_hda_pacing_covers_frame_jitter_and_caps_long_stalls(self) -> None:
        patched = "\n".join(
            line[1:] for line in (PATCHES / "qemu-hda-no-catch-up.patch").read_text(encoding="utf-8").splitlines()
            if line[:1] in (" ", "+") and not line.startswith("+++")
        )
        start = patched.index("#define HDA_PACE_BURST")
        end = patched.index("\n}\n", start) + 3
        pace_impl = patched[start:end]
        with tempfile.TemporaryDirectory() as directory:
            work = Path(directory)
            source = work / "pace.c"
            source.write_text(
                """
#include <assert.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>

#define B_SIZE 8192
#define SCALE_MS 1000000LL
#define NANOSECONDS_PER_SECOND 1000000000LL
#define MIN(a, b) ((a) < (b) ? (a) : (b))

typedef struct { const char *name; } Node;
typedef struct { bool pace; } HDAAudioState;
typedef struct {
    Node *node;
    HDAAudioState *state;
    int64_t wpos;
    int64_t buft_start;
    bool primed;
    int64_t run_ns;
    int64_t pace_ns;
    int64_t budget;
} HDAAudioStream;

static int64_t test_bps = 48000 * 4;
static int64_t forgiven_events = 0;
static int64_t forgiven_bytes = 0;

static inline int64_t muldiv64(int64_t a, int64_t b, int64_t c)
{
    return (int64_t)((__int128)a * (__int128)b / (__int128)c);
}

static inline int64_t hda_bytes_per_second(HDAAudioStream *st)
{
    (void)st;
    return test_bps;
}

static void trace_hda_audio_pace_forgive(const char *name, int64_t excess)
{
    (void)name;
    forgiven_events++;
    forgiven_bytes += excess;
}

""" + pace_impl + """

static void run_rate_checks(int64_t bps)
{
    Node node = { "out" };
    HDAAudioState state = { .pace = true };
    HDAAudioStream st = { .node = &node, .state = &state, .run_ns = 0, .buft_start = 0 };
    test_bps = bps;
    forgiven_events = 0;
    forgiven_bytes = 0;

    /* Prime past HDA_PACE_PRIME (250 ms). */
    int64_t t = 250 * SCALE_MS;
    st.wpos = muldiv64(t, bps, NANOSECONDS_PER_SECOND) & -4;
    (void)hda_audio_output_pace(&st, t, st.wpos, 0);
    assert(st.primed);

    /* Normal 15 ms VirGL frame jitter must not forgive any real-time audio. */
    for (int i = 0; i < 40; i++) {
        t += 15 * SCALE_MS;
        int64_t wanted = muldiv64(t - st.buft_start, bps, NANOSECONDS_PER_SECOND) & -4;
        int64_t to_transfer = wanted - st.wpos;
        int64_t got = hda_audio_output_pace(&st, t, wanted, to_transfer);
        assert(got == to_transfer);
        st.wpos += got;
        st.budget -= got;
    }
    assert(forgiven_events == 0);

    /* A 4 ms hda_timer_sync_adjust pull plus 15 ms jitter fits within the half-ring burst. */
    st.buft_start -= 4 * SCALE_MS;
    t += 15 * SCALE_MS;
    int64_t wanted = muldiv64(t - st.buft_start, bps, NANOSECONDS_PER_SECOND) & -4;
    int64_t to_transfer = wanted - st.wpos;
    assert(to_transfer <= B_SIZE / 2);
    int64_t got = hda_audio_output_pace(&st, t, wanted, to_transfer);
    assert(got == to_transfer);
    assert(forgiven_events == 0);
    /* Partial backend consumption leaves the remainder available on the next tick. */
    int64_t half = (got / 2) & -4;
    st.wpos += half;
    st.budget -= half;
    got = hda_audio_output_pace(&st, t, wanted, wanted - st.wpos);
    assert(got == wanted - st.wpos);
    assert(forgiven_events == 0);
    st.wpos += got;
    st.budget -= got;

    /* Repeated 1 ms hda_timer_sync_adjust pulls stay within the +1/8 catch-up refill rate. */
    for (int i = 0; i < 6; i++) {
        st.buft_start -= 1 * SCALE_MS;
        t += 15 * SCALE_MS;
        wanted = muldiv64(t - st.buft_start, bps, NANOSECONDS_PER_SECOND) & -4;
        to_transfer = wanted - st.wpos;
        got = hda_audio_output_pace(&st, t, wanted, to_transfer);
        assert(got == to_transfer);
        assert(forgiven_events == 0);
        st.wpos += got;
        st.budget -= got;
    }

    /* Exceeding the half-ring burst (e.g. 24 ms combined delay + adjustment at 48 kHz) caps at B_SIZE / 2. */
    st.buft_start -= 4 * SCALE_MS;
    t += 20 * SCALE_MS;
    wanted = muldiv64(t - st.buft_start, bps, NANOSECONDS_PER_SECOND) & -4;
    to_transfer = wanted - st.wpos;
    got = hda_audio_output_pace(&st, t, wanted, MIN(B_SIZE, to_transfer));
    assert(got <= B_SIZE / 2);
    st.wpos += got;
    st.budget -= got;
    int64_t base_forgives = forgiven_events;

    /* A long 80 ms stall caps the burst at B_SIZE / 2 and forgives the excess. */
    t += 80 * SCALE_MS;
    wanted = muldiv64(t - st.buft_start, bps, NANOSECONDS_PER_SECOND) & -4;
    got = hda_audio_output_pace(&st, t, wanted, MIN(B_SIZE, wanted - st.wpos));
    assert(got == B_SIZE / 2);
    assert(forgiven_events == base_forgives + 1);
    assert(forgiven_bytes > 0);
    st.wpos += got;
    st.budget -= got;

    /* Simulated 1 s Mac sleep/wake caps cleanly and resumes normal 10 ms ticks without extra forgives. */
    t += 1000 * SCALE_MS;
    wanted = muldiv64(t - st.buft_start, bps, NANOSECONDS_PER_SECOND) & -4;
    got = hda_audio_output_pace(&st, t, wanted, MIN(B_SIZE, wanted - st.wpos));
    assert(got == B_SIZE / 2);
    assert(forgiven_events == base_forgives + 2);
    st.wpos += got;
    st.budget -= got;
    for (int i = 0; i < 10; i++) {
        t += 10 * SCALE_MS;
        wanted = muldiv64(t - st.buft_start, bps, NANOSECONDS_PER_SECOND) & -4;
        to_transfer = wanted - st.wpos;
        got = hda_audio_output_pace(&st, t, wanted, to_transfer);
        assert(got == to_transfer);
        st.wpos += got;
        st.budget -= got;
    }
    assert(forgiven_events == base_forgives + 2);
}

int main(void)
{
    run_rate_checks(48000 * 4);
    run_rate_checks(44100 * 4);
    return 0;
}
""",
                encoding="utf-8",
            )
            binary = work / "pace"
            subprocess.run(shlex.split(os.environ.get("CC", "cc")) + [
                "-std=gnu11", "-Wall", "-Wextra", "-Werror",
                "-fsanitize=address,undefined", str(source), "-o", str(binary)], check=True)
            subprocess.run([str(binary)], check=True)


if __name__ == "__main__":
    unittest.main()
