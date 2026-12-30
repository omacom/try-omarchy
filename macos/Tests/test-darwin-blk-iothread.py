#!/usr/bin/env python3
"""Compile the patched Darwin block IOThread helper and verify dispatch rules."""
from pathlib import Path
import hashlib
import os
import re
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
PATCH = ROOT / 'macos/patches/qemu-darwin-blk-iothread.patch'
BUILDER = ROOT / 'macos/build-qemu-gpu-runtime.sh'

HARNESS = r'''
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>

#define coroutine_fn
#define FTYPE_FILE 0
#define FTYPE_CD 1
#define O_DIRECT 0x4000
#define QEMU_AIO_READ 0x0001
#define QEMU_AIO_WRITE 0x0002
#define QEMU_AIO_IOCTL 0x0004
#define QEMU_AIO_FLUSH 0x0008
#define QEMU_AIO_DISCARD 0x0010
#define QEMU_AIO_WRITE_ZEROES 0x0020
#define QEMU_AIO_COPY_RANGE 0x0040
#define QEMU_AIO_TRUNCATE 0x0080
#define QEMU_AIO_ZONE_REPORT 0x0100
#define QEMU_AIO_ZONE_MGMT 0x0200
#define QEMU_AIO_ZONE_APPEND 0x0400
#define QEMU_AIO_TYPE_MASK \
    (QEMU_AIO_READ | QEMU_AIO_WRITE | QEMU_AIO_IOCTL | QEMU_AIO_FLUSH | \
     QEMU_AIO_DISCARD | QEMU_AIO_WRITE_ZEROES | QEMU_AIO_COPY_RANGE | \
     QEMU_AIO_TRUNCATE | QEMU_AIO_ZONE_REPORT | QEMU_AIO_ZONE_MGMT | \
     QEMU_AIO_ZONE_APPEND)
#define QEMU_AIO_MISALIGNED 0x1000

typedef struct AioContext { int id; } AioContext;
typedef struct BDRVRawState {
    int type;
    int open_flags;
    bool is_regular_file:1;
} BDRVRawState;
typedef struct BlockDriverState { void *opaque; } BlockDriverState;
typedef struct RawPosixAIOData {
    BlockDriverState *bs;
    int aio_type;
    uint64_t aio_nbytes;
} RawPosixAIOData;
typedef int ThreadPoolFunc(void *arg);

static AioContext main_ctx = { .id = 0 };
static AioContext io_ctx = { .id = 1 };
static AioContext *current_ctx = &io_ctx;
static bool current_bql_locked;
static int inline_calls;
static int pool_calls;
static int fake_inline_ret;
static int fake_pool_ret;

static AioContext *qemu_get_current_aio_context(void) { return current_ctx; }
static AioContext *qemu_get_aio_context(void) { return &main_ctx; }
static bool bql_locked(void) { return current_bql_locked; }

static int handle_aiocb_rw(void *opaque)
{
    (void)opaque;
    inline_calls++;
    return fake_inline_ret;
}

static int handle_aiocb_flush(void *opaque)
{
    (void)opaque;
    inline_calls++;
    return fake_inline_ret;
}

static int handle_aiocb_discard(void *opaque)
{
    (void)opaque;
    inline_calls++;
    return fake_inline_ret;
}

static int handle_aiocb_write_zeroes(void *opaque)
{
    (void)opaque;
    inline_calls++;
    return fake_inline_ret;
}

static int handle_aiocb_copy_range(void *opaque)
{
    (void)opaque;
    inline_calls++;
    return fake_inline_ret;
}

static int thread_pool_submit_co(ThreadPoolFunc *func, void *arg)
{
    (void)func;
    (void)arg;
    pool_calls++;
    return fake_pool_ret;
}

/* PATCHED_FUNCTIONS */

static int failures;

static void expect_dispatch(const char *name, AioContext *ctx, bool bql,
                            ThreadPoolFunc *func, void *arg,
                            bool want_inline, int ret_val)
{
    current_ctx = ctx;
    current_bql_locked = bql;
    inline_calls = 0;
    pool_calls = 0;
    fake_inline_ret = want_inline ? ret_val : -999;
    fake_pool_ret = want_inline ? -999 : ret_val;

    int got = raw_thread_pool_submit(func, arg);
    int want_inline_calls = want_inline ? 1 : 0;
    int want_pool_calls = want_inline ? 0 : 1;
    if (inline_calls != want_inline_calls || pool_calls != want_pool_calls || got != ret_val) {
        fprintf(stderr, "FAIL %s: inline=%d (want %d) pool=%d (want %d) ret=%d (want %d)\n",
                name, inline_calls, want_inline_calls, pool_calls, want_pool_calls, got, ret_val);
        failures++;
    }
}

int main(void)
{
    BDRVRawState reg_state = { .type = FTYPE_FILE, .open_flags = 0, .is_regular_file = true };
    BDRVRawState hdev_state = { .type = FTYPE_FILE, .open_flags = 0, .is_regular_file = false };
    BDRVRawState direct_state = { .type = FTYPE_FILE, .open_flags = O_DIRECT, .is_regular_file = true };
    BDRVRawState cd_state = { .type = FTYPE_CD, .open_flags = 0, .is_regular_file = false };

    BlockDriverState reg_bs = { .opaque = &reg_state };
    BlockDriverState hdev_bs = { .opaque = &hdev_state };
    BlockDriverState direct_bs = { .opaque = &direct_state };
    BlockDriverState cd_bs = { .opaque = &cd_state };
    BlockDriverState null_opaque_bs = { .opaque = NULL };

    RawPosixAIOData wr_small = { .bs = &reg_bs, .aio_type = QEMU_AIO_WRITE, .aio_nbytes = 4096 };
    RawPosixAIOData wr_max = { .bs = &reg_bs, .aio_type = QEMU_AIO_WRITE, .aio_nbytes = 4 * 1024 * 1024 };
    RawPosixAIOData wr_over = { .bs = &reg_bs, .aio_type = QEMU_AIO_WRITE, .aio_nbytes = 4 * 1024 * 1024 + 1 };
    RawPosixAIOData wr_misaligned = { .bs = &reg_bs, .aio_type = QEMU_AIO_WRITE | QEMU_AIO_MISALIGNED, .aio_nbytes = 4096 };
    RawPosixAIOData zone_app = { .bs = &reg_bs, .aio_type = QEMU_AIO_ZONE_APPEND, .aio_nbytes = 128 * 1024 };
    RawPosixAIOData rd_max = { .bs = &reg_bs, .aio_type = QEMU_AIO_READ, .aio_nbytes = 65536 };
    RawPosixAIOData rd_over = { .bs = &reg_bs, .aio_type = QEMU_AIO_READ, .aio_nbytes = 65537 };
    RawPosixAIOData rd_misaligned = { .bs = &reg_bs, .aio_type = QEMU_AIO_READ | QEMU_AIO_MISALIGNED, .aio_nbytes = 4096 };
    RawPosixAIOData flush_req = { .bs = &reg_bs, .aio_type = QEMU_AIO_FLUSH, .aio_nbytes = 0 };
    RawPosixAIOData bad_flush_req = { .bs = &reg_bs, .aio_type = QEMU_AIO_WRITE, .aio_nbytes = 0 };
    RawPosixAIOData copy_req = { .bs = &reg_bs, .aio_type = QEMU_AIO_COPY_RANGE, .aio_nbytes = 4096 };
    RawPosixAIOData zero_req = { .bs = &reg_bs, .aio_type = QEMU_AIO_WRITE_ZEROES, .aio_nbytes = 4096 };
    RawPosixAIOData hdev_wr = { .bs = &hdev_bs, .aio_type = QEMU_AIO_WRITE, .aio_nbytes = 4096 };
    RawPosixAIOData direct_wr = { .bs = &direct_bs, .aio_type = QEMU_AIO_WRITE, .aio_nbytes = 4096 };
    RawPosixAIOData cd_wr = { .bs = &cd_bs, .aio_type = QEMU_AIO_WRITE, .aio_nbytes = 4096 };
    RawPosixAIOData null_bs_wr = { .bs = NULL, .aio_type = QEMU_AIO_WRITE, .aio_nbytes = 4096 };
    RawPosixAIOData null_op_wr = { .bs = &null_opaque_bs, .aio_type = QEMU_AIO_WRITE, .aio_nbytes = 4096 };

    expect_dispatch("main_ctx_write", &main_ctx, false, handle_aiocb_rw, &wr_small, false, 0);
    expect_dispatch("null_ctx_write", NULL, false, handle_aiocb_rw, &wr_small, false, 0);
    expect_dispatch("bql_locked_write", &io_ctx, true, handle_aiocb_rw, &wr_small, false, 0);
    expect_dispatch("null_arg_flush", &io_ctx, false, handle_aiocb_flush, NULL, false, 0);
    expect_dispatch("null_bs_write", &io_ctx, false, handle_aiocb_rw, &null_bs_wr, false, 0);
    expect_dispatch("null_opaque_write", &io_ctx, false, handle_aiocb_rw, &null_op_wr, false, 0);
    expect_dispatch("hdev_not_regular", &io_ctx, false, handle_aiocb_rw, &hdev_wr, false, 0);
    expect_dispatch("direct_io_write", &io_ctx, false, handle_aiocb_rw, &direct_wr, false, 0);
    expect_dispatch("non_file_cd", &io_ctx, false, handle_aiocb_rw, &cd_wr, false, 0);

    expect_dispatch("iothread_write_small", &io_ctx, false, handle_aiocb_rw, &wr_small, true, 0);
    expect_dispatch("iothread_write_4m", &io_ctx, false, handle_aiocb_rw, &wr_max, true, -5);
    expect_dispatch("iothread_write_over_4m", &io_ctx, false, handle_aiocb_rw, &wr_over, false, 0);
    expect_dispatch("iothread_write_misaligned", &io_ctx, false, handle_aiocb_rw, &wr_misaligned, false, 0);
    expect_dispatch("iothread_zone_append", &io_ctx, false, handle_aiocb_rw, &zone_app, true, 0);
    expect_dispatch("iothread_read_64k", &io_ctx, false, handle_aiocb_rw, &rd_max, true, 0);
    expect_dispatch("iothread_read_over_64k", &io_ctx, false, handle_aiocb_rw, &rd_over, false, 0);
    expect_dispatch("iothread_read_misaligned", &io_ctx, false, handle_aiocb_rw, &rd_misaligned, false, 0);
    expect_dispatch("iothread_flush", &io_ctx, false, handle_aiocb_flush, &flush_req, true, -5);
    expect_dispatch("iothread_flush_bad_type", &io_ctx, false, handle_aiocb_flush, &bad_flush_req, false, 0);
    expect_dispatch("iothread_rw_copy_type", &io_ctx, false, handle_aiocb_rw, &copy_req, false, 0);
    expect_dispatch("iothread_discard", &io_ctx, false, handle_aiocb_discard, &wr_small, false, 0);
    expect_dispatch("iothread_write_zeroes", &io_ctx, false, handle_aiocb_write_zeroes, &zero_req, false, 0);
    expect_dispatch("iothread_copy_range", &io_ctx, false, handle_aiocb_copy_range, &copy_req, false, 0);

    return failures ? 1 : 0;
}
'''


def extract_patched_functions(patch_text: str) -> str:
    hunks = patch_text.split('@@ ')
    if len(hunks) < 5:
        raise AssertionError('expected four hunks in patch')
    body = hunks[-1].split('\n', 1)[1]
    lines = []
    started = False
    for line in body.splitlines():
        if line.startswith('-'):
            continue
        code = line[1:] if line.startswith(('+', ' ')) else line
        if code.startswith('#ifdef __APPLE__'):
            started = True
        if started:
            lines.append(code)
            if code == '}' and 'thread_pool_submit_co' in '\n'.join(lines[-5:]):
                break
    return '\n'.join(lines)


class DarwinBlkIOThreadTests(unittest.TestCase):
    def test_builder_pins_and_applies_patch(self):
        builder = BUILDER.read_text(encoding='utf-8')
        digest = hashlib.sha256(PATCH.read_bytes()).hexdigest()
        match = re.search(r'^blk_iothread_patch_sha256=([0-9a-f]{64})$', builder, re.M)
        self.assertIsNotNone(match)
        self.assertEqual(match.group(1), digest)
        self.assertIn('patch -d "$source_dir" -p1 -f -i "$blk_iothread_patch"', builder)

    def test_inline_dispatch_rules(self):
        extracted = extract_patched_functions(PATCH.read_text(encoding='utf-8'))
        self.assertIn('raw_darwin_should_run_inline', extracted)
        self.assertIn('raw_thread_pool_submit', extracted)
        source = HARNESS.replace('/* PATCHED_FUNCTIONS */', extracted)
        with tempfile.TemporaryDirectory() as tmp:
            src = Path(tmp) / 'test.c'
            exe = Path(tmp) / 'test'
            src.write_text(source, encoding='utf-8')
            cc = os.environ.get('CC', 'cc')
            subprocess.run([cc, '-Wall', '-Wextra', '-Werror', '-D__APPLE__',
                            str(src), '-o', str(exe)], check=True)
            subprocess.run([str(exe)], check=True)


if __name__ == '__main__':
    unittest.main()
