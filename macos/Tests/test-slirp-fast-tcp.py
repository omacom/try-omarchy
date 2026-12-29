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
#include <stdio.h>
#include <string.h>
#include <sys/event.h>
#include <unistd.h>

#define POLL_IN  1
#define POLL_OUT 2

typedef struct { int fd; int events; int idx; } KqReg;

static void sync_with_receipts(int kq, KqReg *desired, int ndes,
                               KqReg *installed, int *ninst) {
    struct kevent changes[16];
    struct kevent receipts[16];
    int nch = 0;

    for (int i = 0; i < ndes; i++) {
        int prev = 0;
        for (int j = 0; j < *ninst; j++) {
            if (installed[j].fd == desired[i].fd) {
                prev = installed[j].events;
                break;
            }
        }
        if ((desired[i].events & POLL_IN) && !(prev & POLL_IN)) {
            EV_SET(&changes[nch++], desired[i].fd, EVFILT_READ,
                   EV_ADD | EV_RECEIPT, 0, 0, (void *)(intptr_t)i);
        }
        if ((desired[i].events & POLL_OUT) && !(prev & POLL_OUT)) {
            EV_SET(&changes[nch++], desired[i].fd, EVFILT_WRITE,
                   EV_ADD | EV_RECEIPT, 0, 0, (void *)(intptr_t)i);
        }
    }

    KqReg next[16];
    memcpy(next, desired, (size_t)ndes * sizeof(KqReg));
    if (nch > 0) {
        int nr = kevent(kq, changes, nch, receipts, nch, NULL);
        if (nr != nch) {
            return;
        }
        for (int i = 0; i < nr; i++) {
            if ((receipts[i].flags & EV_ERROR) && receipts[i].data != 0 &&
                (changes[i].flags & EV_ADD)) {
                int bit = (changes[i].filter == EVFILT_READ) ? POLL_IN :
                          (changes[i].filter == EVFILT_WRITE) ? POLL_OUT : 0;
                for (int k = 0; k < ndes; k++) {
                    if (next[k].fd == (int)changes[i].ident) {
                        next[k].events &= ~bit;
                    }
                }
            }
        }
    }
    memcpy(installed, next, (size_t)ndes * sizeof(KqReg));
    *ninst = ndes;
}

int main(void) {
    int kq = kqueue();
    assert(kq >= 0);

    int fds[2];
    assert(pipe(fds) == 0);
    int closed_fd = dup(fds[0]);
    assert(closed_fd >= 0);
    close(closed_fd);

    KqReg desired[2] = {
        { .fd = closed_fd, .events = POLL_IN, .idx = 0 },
        { .fd = fds[0], .events = POLL_IN, .idx = 1 },
    };
    KqReg installed[16];
    int ninst = 0;
    sync_with_receipts(kq, desired, 2, installed, &ninst);
    assert(ninst == 2);
    /* Failed registration for closed_fd must NOT be recorded as installed. */
    assert(installed[0].events == 0);
    assert(installed[1].events == POLL_IN);

    /* Valid fd still receives readable events despite sibling EV_ERROR. */
    assert(write(fds[1], "x", 1) == 1);
    struct kevent ev;
    struct timespec ts = { 0, 100 * 1000 * 1000 };
    assert(kevent(kq, NULL, 0, &ev, 1, &ts) == 1);
    assert((int)ev.ident == fds[0]);
    assert(ev.filter == EVFILT_READ);

    close(fds[0]);
    close(fds[1]);
    close(kq);
    return 0;
}
"""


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
    def test_darwin_kqueue_receipt_error_does_not_strand_registration(self):
        with tempfile.TemporaryDirectory(prefix="omarchy-kq-test-") as temporary:
            root = Path(temporary)
            source = root / "kq-test.c"
            binary = root / "kq-test"
            source.write_text(DARWIN_KQ_HARNESS)
            subprocess.run(["cc", "-std=c99", "-Wall", "-Wextra", "-Werror",
                            str(source), "-o", str(binary)], check=True)
            subprocess.run([str(binary)], check=True)


if __name__ == "__main__":
    unittest.main()
