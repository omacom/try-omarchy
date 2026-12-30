#!/usr/bin/env python3
"""Pins, cross-layer contracts, and live C verification for VirGL fast graphics."""

from __future__ import annotations

import hashlib
import os
from pathlib import Path
import re
import shlex
import shutil
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[2]
PATCHES = ROOT / "macos/patches"
FENCE_PATCH = PATCHES / "qemu-darwin-gpu-fence-poll.patch"
VIRGL_FAST_PATCH = PATCHES / "virgl-fast-graphics.patch"
BUILDER = ROOT / "macos/build-qemu-gpu-runtime.sh"
REGRESSIONS = ROOT / "macos/Tests/virgl/run-regressions.py"
FAST_C_TEST = ROOT / "macos/Tests/virgl/test-fast-graphics.c"


def resolve_c_compiler() -> list[str]:
    configured = os.environ.get("CC")
    if configured:
        parts = shlex.split(configured)
        if parts and shutil.which(parts[0]):
            return parts
    for candidate in ("cc", "clang", "gcc"):
        found = shutil.which(candidate)
        if found:
            return [found]
    raise AssertionError("no C compiler (cc, clang, or gcc) available in PATH")


def extract_qemu_hunk_function(patch_text: str, fn_prefix: str) -> str:
    """Reconstruct a patched function body from added/context lines of a unified diff."""
    lines = patch_text.splitlines()
    start = None
    for i, line in enumerate(lines):
        if line.startswith(("+", " ")) and fn_prefix in line:
            start = i
            break
    if start is None:
        raise AssertionError(f"could not locate {fn_prefix} in patch")
    out = []
    depth = 0
    seen_brace = False
    for line in lines[start:]:
        if line.startswith("-"):
            continue
        if line.startswith(("@@ ", "diff --git ")):
            break
        code = line[1:] if line.startswith(("+", " ")) else line
        out.append(code)
        depth += code.count("{") - code.count("}")
        if "{" in code:
            seen_brace = True
        if seen_brace and depth == 0:
            break
    return "\n".join(out) + "\n"


QEMU_BEHAVIOR_HARNESS = r"""
#include <assert.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>

#define VIRTIO_GPU_FLAG_INFO_RING_IDX (1u << 1)
#define VIRTIO_GPU_RESP_OK_NODATA 0x1100u

typedef struct virtio_gpu_ctrl_hdr {
    uint32_t flags;
    uint64_t fence_id;
    uint32_t ctx_id;
    uint8_t ring_idx;
} virtio_gpu_ctrl_hdr;

typedef struct virtio_gpu_ctrl_command {
    virtio_gpu_ctrl_hdr cmd_hdr;
    struct virtio_gpu_ctrl_command *next;
} virtio_gpu_ctrl_command;

typedef struct virtio_gpu_virgl_context_fence {
    uint32_t ctx_id;
    uint32_t ring_idx;
    uint64_t fence_id;
    struct virtio_gpu_virgl_context_fence *next;
} virtio_gpu_virgl_context_fence;

typedef struct CmdHead {
    virtio_gpu_ctrl_command *head;
} CmdHead;

typedef struct FenceHead {
    virtio_gpu_virgl_context_fence *head;
} FenceHead;

typedef struct VirtIOGPU {
    CmdHead fenceq;
    CmdHead cmdq;
    int inflight;
    struct { int conf; } parent_obj;
} VirtIOGPU;

typedef struct VirtIOGPUGL {
    VirtIOGPU parent;
    FenceHead async_fenceq;
    int poll_fd;
} VirtIOGPUGL;

static VirtIOGPUGL g_dev;
static int g_fd_handler_calls;
static int g_active_fd = -1;
static void (*g_active_cb)(void *);
static int g_poll_calls;
static int g_cmdq_calls;
static int g_resp_count;
static uint64_t g_resp_fences[16];
static int g_render_ready = 1;

static VirtIOGPUGL *VIRTIO_GPU_GL(VirtIOGPU *g) { (void)g; return &g_dev; }
static void g_free(void *p) { free(p); }
static bool virtio_gpu_stats_enabled(int conf) { (void)conf; return true; }
static void trace_virtio_gpu_fence_resp(uint64_t id) { (void)id; }
static void trace_virtio_gpu_dec_inflight_fences(int n) { (void)n; }
static void virgl_renderer_poll(void) { g_poll_calls++; }
static bool virtio_gpu_virgl_update_render_state(VirtIOGPU *g) { (void)g; return g_render_ready != 0; }
static void virtio_gpu_process_cmdq(VirtIOGPU *g) { (void)g; g_cmdq_calls++; }
static void virtio_gpu_ctrl_response_nodata(VirtIOGPU *g, virtio_gpu_ctrl_command *cmd, uint32_t resp)
{
    (void)g;
    assert(resp == VIRTIO_GPU_RESP_OK_NODATA);
    g_resp_fences[g_resp_count++] = cmd->cmd_hdr.fence_id;
}
static void qemu_set_fd_handler(int fd, void (*cb)(void *), void *wr, void *opaque)
{
    (void)wr;
    (void)opaque;
    g_fd_handler_calls++;
    if (cb) {
        g_active_fd = fd;
        g_active_cb = cb;
    } else if (g_active_fd == fd) {
        g_active_fd = -1;
        g_active_cb = NULL;
    }
}

#define QSLIST_HEAD(name, type) FenceHead
#define QSLIST_FIRST(h) ((h)->head)
#define QSLIST_EMPTY(h) ((h)->head == NULL)
#define QSLIST_REMOVE_HEAD(h, field) do { (h)->head = (h)->head->field; } while (0)
#define QSLIST_MOVE_ATOMIC(dst, src) do { (dst)->head = (src)->head; (src)->head = NULL; } while (0)
#define QTAILQ_EMPTY(h) ((h)->head == NULL)
#define QTAILQ_FOREACH_SAFE(var, h, field, next_var) \
    for ((var) = (h)->head; (var) && (((next_var) = (var)->field), 1); (var) = (next_var))
#define QTAILQ_REMOVE(h, elm, field) do { \
    virtio_gpu_ctrl_command **pp = &(h)->head; \
    while (*pp && *pp != (elm)) pp = &(*pp)->field; \
    assert(*pp == (elm)); \
    *pp = (elm)->field; \
} while (0)

__PATCHED_FUNCTIONS__

static void push_cmd(CmdHead *h, uint64_t fence_id, bool is_ctx, uint32_t ctx_id, uint8_t ring_idx)
{
    virtio_gpu_ctrl_command *c = calloc(1, sizeof(*c));
    c->cmd_hdr.fence_id = fence_id;
    c->cmd_hdr.flags = is_ctx ? VIRTIO_GPU_FLAG_INFO_RING_IDX : 0;
    c->cmd_hdr.ctx_id = ctx_id;
    c->cmd_hdr.ring_idx = ring_idx;
    virtio_gpu_ctrl_command **pp = &h->head;
    while (*pp) pp = &(*pp)->next;
    *pp = c;
}

static void push_fence(FenceHead *h, uint64_t fence_id, uint32_t ctx_id, uint32_t ring_idx)
{
    virtio_gpu_virgl_context_fence *f = calloc(1, sizeof(*f));
    f->fence_id = fence_id;
    f->ctx_id = ctx_id;
    f->ring_idx = ring_idx;
    f->next = h->head;
    h->head = f;
}

int main(void)
{
    /* 1. poll_fd lifecycle: register, dedup, replace, callback, unregister. */
    g_dev.poll_fd = -1;
    virtio_gpu_virgl_set_poll_fd(&g_dev.parent, 7);
    assert(g_dev.poll_fd == 7 && g_active_fd == 7 && g_fd_handler_calls == 1);
    virtio_gpu_virgl_set_poll_fd(&g_dev.parent, 7);
    assert(g_fd_handler_calls == 1);
    g_active_cb(&g_dev.parent);
    assert(g_poll_calls == 1 && g_cmdq_calls == 1);
    virtio_gpu_virgl_set_poll_fd(&g_dev.parent, 9);
    assert(g_dev.poll_fd == 9 && g_active_fd == 9 && g_fd_handler_calls == 3);
    virtio_gpu_virgl_set_poll_fd(&g_dev.parent, -1);
    assert(g_dev.poll_fd == -1 && g_active_fd == -1 && g_active_cb == NULL);

    /* 2. Context fence must NOT retire global fence; global fence retires multiple global cmds and decrements inflight per cmd. */
    push_cmd(&g_dev.parent.fenceq, 5, false, 0, 0);
    push_cmd(&g_dev.parent.fenceq, 10, false, 0, 0);
    push_cmd(&g_dev.parent.fenceq, 8, true, 2, 1);
    push_cmd(&g_dev.parent.fenceq, 8, true, 3, 1);
    g_dev.parent.inflight = 4;

    /* Put a pending cmd in cmdq to ensure BH drains cmdq. */
    push_cmd(&g_dev.parent.cmdq, 99, false, 0, 0);
    g_cmdq_calls = 0;

    /* Retire ctx=2, ring=1, fence=10: must ONLY retire (ctx=2, ring=1, fence=8), NOT global fences 5/10 or ctx=3! */
    push_fence(&g_dev.async_fenceq, 10, 2, 1);
    virtio_gpu_virgl_async_fence_bh(&g_dev.parent);
    assert(g_resp_count == 1 && g_resp_fences[0] == 8);
    assert(g_dev.parent.inflight == 3);
    assert(g_cmdq_calls == 1);

    /* Retire global fence=10 (ring_idx == UINT32_MAX): must retire both global fences 5 and 10, decrementing inflight twice, leaving ctx=3 intact! */
    push_fence(&g_dev.async_fenceq, 10, 0, UINT32_MAX);
    virtio_gpu_virgl_async_fence_bh(&g_dev.parent);
    assert(g_resp_count == 3 && g_resp_fences[1] == 5 && g_resp_fences[2] == 10);
    assert(g_dev.parent.inflight == 1);

    /* Retire remaining ctx=3 fence. */
    push_fence(&g_dev.async_fenceq, 8, 3, 1);
    virtio_gpu_virgl_async_fence_bh(&g_dev.parent);
    assert(g_resp_count == 4 && g_dev.parent.inflight == 0 && QTAILQ_EMPTY(&g_dev.parent.fenceq));

    free(g_dev.parent.cmdq.head);
    puts("PASS: QEMU async_fence_bh separation/inflight/cmdq and poll_fd lifecycle");
    return 0;
}
"""


class VirGLFastGraphicsContractTests(unittest.TestCase):
    def test_builder_pins_verifies_and_applies_patches_in_order(self) -> None:
        self.assertTrue(FENCE_PATCH.is_file())
        self.assertTrue(VIRGL_FAST_PATCH.is_file())
        self.assertTrue(FAST_C_TEST.is_file())
        builder = BUILDER.read_text(encoding="utf-8")

        for variable, patch_file, target_dir in (
            ("fence_poll_patch", FENCE_PATCH, "$source_dir"),
            ("virgl_fast_graphics_patch", VIRGL_FAST_PATCH, "$virgl_source"),
        ):
            self.assertIn(f'{variable}="$native_dir/patches/{patch_file.name}"', builder)
            pinned = re.search(rf"^{variable}_sha256=([a-f0-9]{{64}})$", builder, re.M)
            self.assertIsNotNone(pinned, variable)
            self.assertEqual(
                hashlib.sha256(patch_file.read_bytes()).hexdigest(),
                pinned.group(1),
                patch_file.name,
            )
            self.assertIn(f'"${variable}" "${variable}_sha256"', builder)
            self.assertIn(f'patch -d "{target_dir}" -p1 -f -i "${variable}"', builder)

        virgl_applied = re.findall(r'^patch -d "\$virgl_source" -p1 -f -i "\$(\w+)"$', builder, re.M)
        self.assertLess(
            virgl_applied.index("virgl_2d_view_array_sampler_patch"),
            virgl_applied.index("virgl_fast_graphics_patch"),
        )

        regressions = REGRESSIONS.read_text(encoding="utf-8")
        self.assertIn('run_test("test-fast-graphics", "vrend_renderer.c")', regressions)

    def test_qemu_patch_enables_darwin_async_fences_and_safe_teardown(self) -> None:
        patch_text = FENCE_PATCH.read_text(encoding="utf-8")
        added = "\n".join(
            line[1:]
            for line in patch_text.splitlines()
            if line.startswith("+") and not line.startswith("+++")
        )
        self.assertIn("#if VIRGL_CHECK_VERSION(1, 1, 2) && defined(CONFIG_DARWIN)", added)
        self.assertIn("} else if (!virtio_gpu_venus_enabled(g->parent_obj.conf)) {", added)
        self.assertIn("flags |= VIRGL_RENDERER_ASYNC_FENCE_CB;", added)
        self.assertIn("flags |= VIRGL_RENDERER_THREAD_SYNC;", added)
        self.assertIn("virtio_gpu_virgl_set_poll_fd(g, virgl_renderer_get_poll_fd());", added)
        self.assertIn("virtio_gpu_virgl_set_poll_fd(g, -1);", added)
        self.assertIn("if (f_is_ctx != cmd_is_ctx)", added)
        self.assertIn("gl->poll_fd = -1;", added)
        self.assertIn("if (gl->poll_fd >= 0)", added)
        unrealize_section = patch_text.split("virtio_gpu_gl_device_unrealize", 1)[1].split("diff --git", 1)[0]
        self.assertIn("+        virtio_gpu_virgl_set_poll_fd(g, -1);", unrealize_section)
        self.assertIn("+        virgl_renderer_cleanup(NULL);", unrealize_section)
        self.assertIn("-        virgl_renderer_cleanup(NULL);", unrealize_section)

    def test_qemu_patch_async_fence_and_poll_fd_live_c_behavior(self) -> None:
        patch_text = FENCE_PATCH.read_text(encoding="utf-8")
        poll_cb_fn = extract_qemu_hunk_function(patch_text, "static void virtio_gpu_virgl_poll_fd_cb(")
        set_poll_fn = extract_qemu_hunk_function(patch_text, "void virtio_gpu_virgl_set_poll_fd(")
        # Reconstruct the full async_fence_bh body across both adjacent hunks in the patch.
        bh_section = patch_text.split("static void virtio_gpu_virgl_async_fence_bh", 1)[1]
        hunk1, rest = bh_section.split("\n@@ ", 1)
        hunk2 = rest.split("\n@@ ", 1)[0]
        bh_lines = [
            "static void virtio_gpu_virgl_async_fence_bh(void *opaque)",
            "{",
            "    VirtIOGPU *g = opaque;",
            "    VirtIOGPUGL *gl = VIRTIO_GPU_GL(g);",
            "    struct virtio_gpu_virgl_context_fence *f;",
            "    struct virtio_gpu_ctrl_command *cmd, *tmp;",
            "    QSLIST_HEAD(, virtio_gpu_virgl_context_fence) async_fenceq;",
            "    QSLIST_MOVE_ATOMIC(&async_fenceq, &gl->async_fenceq);",
            "    while (!QSLIST_EMPTY(&async_fenceq)) {",
            "        f = QSLIST_FIRST(&async_fenceq);",
        ]
        for line in hunk1.splitlines()[1:]:
            if line.startswith("-"):
                continue
            bh_lines.append(line[1:] if line.startswith(("+", " ")) else line)
        bh_lines.append("                if (cmd->cmd_hdr.ctx_id != f->ctx_id) {")
        for line in hunk2.splitlines()[1:]:
            if line.startswith("-"):
                continue
            bh_lines.append(line[1:] if line.startswith(("+", " ")) else line)
        bh_fn = "\n".join(bh_lines) + "\n"

        source = QEMU_BEHAVIOR_HARNESS.replace(
            "__PATCHED_FUNCTIONS__",
            poll_cb_fn + "\n" + set_poll_fn + "\n" + bh_fn,
        )
        with tempfile.TemporaryDirectory() as td:
            c_file = Path(td) / "test_qemu_fence.c"
            exe = Path(td) / "test_qemu_fence"
            c_file.write_text(source, encoding="utf-8")
            compiler = resolve_c_compiler()
            subprocess.run(
                [*compiler, "-std=c11", "-Wall", "-Wextra", "-Werror", str(c_file), "-o", str(exe)],
                check=True,
            )
            res = subprocess.run([str(exe)], capture_output=True, text=True, check=True)
            self.assertIn("PASS: QEMU async_fence_bh separation/inflight/cmdq and poll_fd lifecycle", res.stdout)

    def test_virgl_patch_preserves_async_fence_pbo_and_cache_invariants(self) -> None:
        added = "\n".join(
            line[1:]
            for line in VIRGL_FAST_PATCH.read_text(encoding="utf-8").splitlines()
            if line.startswith("+") and not line.startswith("+++")
        )
        for symbol in (
            "vrend_eventfd_init",
            "vrend_eventfd_close",
            "vrend_eventfd_signal",
            "vrend_eventfd_flush",
            "fence_retiring_ctx",
            "fence_retire_cond",
            "stop_sync_thread_flag",
            "poll_video_seq",
            "poll_video_ready",
            "QOS_CLASS_USER_INTERACTIVE",
            "vrend_iov_cursor",
            "GL_PIXEL_UNPACK_BUFFER",
            "upload_pbo",
            "program_delete_gen",
            "buffer_delete_gen",
            "gl_frontface_valid",
            "depth_range_valid",
            "ctx->sub->vbo_dirty = false;",
        ):
            self.assertIn(symbol, added, f"missing expected symbol {symbol}")
        self.assertIn("if (!has_eventfd() && (flags & VIRGL_RENDERER_RENDER_SERVER))", added)
        self.assertIn("flags &= ~(VIRGL_RENDERER_THREAD_SYNC | VIRGL_RENDERER_ASYNC_FENCE_CB);", added)
        self.assertIn("if (!vrend_state.sync_thread)", added)
        self.assertIn("list_first_entry(&vrend_state.fence_wait_list", added)


if __name__ == "__main__":
    unittest.main()
