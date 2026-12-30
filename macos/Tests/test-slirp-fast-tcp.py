#!/usr/bin/env python3
"""Contract and Darwin kqueue regression checks for fast slirp TCP patches."""
import hashlib
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import unittest

NATIVE = Path(__file__).resolve().parents[1]
BUILD_SCRIPT = NATIVE / "build-qemu-gpu-runtime.sh"
SLIRP_PATCH = NATIVE / "patches/libslirp-fast-tcp.patch"
QEMU_PATCH = NATIVE / "patches/qemu-slirp-fast-tcp.patch"

DARWIN_KQ_HARNESS = r"""
#include <assert.h>
#include <errno.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdlib.h>
#include <sys/event.h>
#include <sys/socket.h>
#include <unistd.h>

#define SLIRP_POLL_IN  1
#define SLIRP_POLL_OUT 2

#define TRUE true
#define FALSE false
typedef unsigned int guint;
typedef struct {
    void *data;
    guint len;
    size_t stride;
} GArray;

#define g_array_new(z, c, size) g_array_sized_new(z, c, size, 0)
#define g_array_index(a, type, i) (((type *)(a)->data)[i])
#define g_array_append_val(a, v) do { \
    g_array_set_size(a, (a)->len + 1); \
    g_array_index(a, __typeof__(v), (a)->len - 1) = (v); \
} while (0)

static GArray *g_array_sized_new(bool zero, bool clear, size_t stride, guint capacity)
{
    assert(!zero && !clear);
    GArray *a = calloc(1, sizeof(*a));
    a->stride = stride;
    a->data = malloc(capacity * stride);
    return a;
}

static void g_array_set_size(GArray *a, guint len)
{
    a->data = realloc(a->data, a->stride * len);
    a->len = len;
}

static void g_array_free(GArray *a, bool free_data)
{
    assert(free_data);
    free(a->data);
    free(a);
}

typedef struct {
    int kq;
    GArray *poll_entries;
    GArray *kq_regs;
} SlirpState;

@@KQUEUE_SOURCE@@

int main(void)
{
    SlirpState s = {
        .kq = kqueue(),
        .poll_entries = g_array_new(false, false, sizeof(SlirpPollEntry)),
        .kq_regs = g_array_new(false, false, sizeof(SlirpKqReg)),
    };
    assert(s.kq >= 0);
    int pair[2];
    assert(socketpair(AF_UNIX, SOCK_STREAM, 0, pair) == 0);
    int first = dup(pair[0]);
    assert(first >= 0);

    SlirpPollEntry removed = { .fd = first, .events = SLIRP_POLL_IN };
    SlirpPollEntry reader = { .fd = pair[0], .events = SLIRP_POLL_IN };
    SlirpPollEntry writer = { .fd = pair[1], .events = SLIRP_POLL_OUT };
    g_array_append_val(s.poll_entries, removed);
    g_array_append_val(s.poll_entries, reader);
    g_array_append_val(s.poll_entries, writer);
    net_slirp_kq_sync(&s);
    assert(s.kq_regs->len == 3);
    assert(g_array_index(s.kq_regs, SlirpKqReg, 0).events == SLIRP_POLL_IN);

    assert(close(first) == 0);
    SlirpPollEntry stale = { .fd = first, .events = SLIRP_POLL_OUT };
    s.poll_entries->len = 0;
    g_array_append_val(s.poll_entries, reader);
    g_array_append_val(s.poll_entries, writer);
    g_array_append_val(s.poll_entries, stale);
    net_slirp_kq_sync(&s);
    assert(s.kq_regs->len == 3);
    assert(g_array_index(s.kq_regs, SlirpKqReg, 0).events == SLIRP_POLL_IN);
    assert(g_array_index(s.kq_regs, SlirpKqReg, 1).events == SLIRP_POLL_OUT);
    assert(g_array_index(s.kq_regs, SlirpKqReg, 2).events == 0);

    assert(write(pair[1], "x", 1) == 1);

    struct kevent events[2];
    struct timespec timeout = { 0, 100 * 1000 * 1000 };
    assert(kevent(s.kq, NULL, 0, events, 2, &timeout) == 2);
    for (int i = 0; i < 2; i++) {
        int idx = (int)(intptr_t)events[i].udata;
        assert(idx == 0 || idx == 1);
        assert(events[i].ident == (uintptr_t)pair[idx]);
        assert(events[i].filter == (idx == 0 ? EVFILT_READ : EVFILT_WRITE));
    }
    assert(events[0].udata != events[1].udata);

    close(pair[0]);
    close(pair[1]);
    close(s.kq);
    g_array_free(s.kq_regs, true);
    g_array_free(s.poll_entries, true);
    return 0;
}
"""


def patched_kqueue_source():
    source = "\n".join(line[1:] for line in QEMU_PATCH.read_text().splitlines()
                       if line.startswith("+"))
    types = source.index("typedef struct SlirpPollEntry {")
    end_types = source.index("#endif", types)
    sync = source.index("static void net_slirp_kq_sync(")
    end_sync = source.index("\n}\n", sync) + 2
    return source[types:end_types] + source[sync:end_sync]


class SlirpFastTcpPatchTests(unittest.TestCase):
    def test_patch_checksum_pins_and_application(self):
        script = BUILD_SCRIPT.read_text()
        for variable, path_var, patch in (
            ("slirp_fast_tcp_patch_sha256", "slirp_fast_tcp_patch", SLIRP_PATCH),
            ("qemu_slirp_fast_tcp_patch_sha256", "qemu_slirp_fast_tcp_patch", QEMU_PATCH),
        ):
            with self.subTest(patch=patch.name):
                self.assertTrue(patch.is_file(), f"missing {patch}")
                pin = re.search(rf"^{variable}=([0-9a-f]{{64}})$", script, re.M)
                self.assertIsNotNone(pin, f"missing pin {variable}")
                self.assertEqual(pin.group(1), hashlib.sha256(patch.read_bytes()).hexdigest())
                self.assertIn(f'"${path_var}"', script)
                self.assertIn('patch -d ', script)

    def test_libslirp_patch_exports_offload_api_and_safety_checks(self):
        patch = SLIRP_PATCH.read_text()
        for symbol in (
            "slirp_set_offload",
            "slirp_set_offload_iov",
            "slirp_input_offload",
            "slirp_input_offload_iov",
            "slirp_fasttimo",
            "slirp_needs_fasttimo",
        ):
            self.assertIn(f"+    {symbol};", patch)
        for required in (
            "+++ b/test/tcp-fast-test.c",
            "test('tcp-fast', tcpfasttest",
            "int seg_len = ti->ti_len;",
            "ipb[8] == 0",
            "ip6b[7] == 0",
            "tp->t_dupacks = 0;",
            "tcp_pseudo_csum(so->so_ffamily, &stack_ti, tcp_len)",
            "tcp_pseudo_csum(so->so_ffamily, ti, tcp_len)",
            "m->m_offload_flags = 0;",
        ):
            self.assertIn(required, patch)
        self.assertNotIn("slirp_flush_tx", patch)
        self.assertNotIn("sbappend_iov_deferred", patch)

    def test_qemu_patch_wires_offload_kqueue_and_virtio_tx_lifecycle(self):
        patch = QEMU_PATCH.read_text()
        for required in (
            "net_slirp_receive_iov",
            "net_slirp_send_packet_offload_iov",
            "net_slirp_set_vnet_hdr_len",
            "net_slirp_set_offload",
            "net_slirp_io_thread",
            "rcu_register_thread()",
            "rcu_unregister_thread()",
            "timer_new_ns(QEMU_CLOCK_VIRTUAL",
            "EV_RECEIPT",
            "rc->data != ENOENT && rc->data != EBADF",
            "deadline_us",
            "virtio_net_tx_notify_cb",
            "virtio_net_queue_reset",
            "virtio_net_reset",
            "virtio_net_pre_save",
        ):
            self.assertIn(required, patch)
        self.assertNotIn("SLIRP-XRAY", patch)
        self.assertNotIn("slirp_flush_tx", patch)
        self.assertNotIn("kq_idle_forever", patch)

    @unittest.skipUnless(sys.platform == "darwin", "kqueue EV_RECEIPT harness requires Darwin")
    def test_darwin_kqueue_reindexes_live_sockets_despite_failed_registration(self):
        with tempfile.TemporaryDirectory(prefix="omarchy-kq-test-") as temporary:
            root = Path(temporary)
            source = root / "kq-test.c"
            binary = root / "kq-test"
            source.write_text(DARWIN_KQ_HARNESS.replace("@@KQUEUE_SOURCE@@", patched_kqueue_source()))
            subprocess.run(["cc", "-std=c99", "-Wall", "-Wextra", "-Werror",
                            str(source), "-o", str(binary)], check=True)
            subprocess.run([str(binary)], check=True)


if __name__ == "__main__":
    unittest.main()
