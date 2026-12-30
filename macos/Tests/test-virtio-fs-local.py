#!/usr/bin/env python3
"""Compile and exercise the local virtio-fs FUSE core shipped in the QEMU patch."""

import hashlib
from pathlib import Path
import re
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[2]
PATCH = ROOT / "macos/patches/qemu-virtio-fs-local.patch"
BUILDER = ROOT / "macos/build-qemu-gpu-runtime.sh"


def added_file(path):
    section = PATCH.read_text().split(f"diff --git a/{path} b/{path}\n", 1)[1]
    section = section.split("\ndiff --git ", 1)[0]
    return "".join(
        line[1:] + "\n"
        for line in section.splitlines()
        if line.startswith("+") and not line.startswith("+++")
    )


C_TEST_HARNESS = r'''
#include <assert.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/resource.h>
#include <sys/stat.h>
#include <unistd.h>

#include "hw/virtio/virtio-fs-local-core.h"

static _Atomic uint64_t g_unique = 1;

static size_t send_op(VirtIOFSLocalCore *core, uint32_t opcode, uint64_t nodeid,
                      const void *req_body, size_t req_len,
                      void *resp_buf, size_t resp_cap, int32_t *err_out)
{
    struct fuse_in_header hdr = {
        .len = (uint32_t)(sizeof(hdr) + req_len),
        .opcode = opcode,
        .unique = atomic_fetch_add(&g_unique, 1),
        .nodeid = nodeid,
        .uid = 1000,
        .gid = 1000,
        .pid = 42,
    };
    struct iovec in_iov[2] = {
        { .iov_base = &hdr, .iov_len = sizeof(hdr) },
        { .iov_base = (void *)req_body, .iov_len = req_len },
    };
    struct iovec out_iov[1] = {
        { .iov_base = resp_buf, .iov_len = resp_cap },
    };
    size_t n = virtio_fs_local_core_handle(core, in_iov, req_len ? 2 : 1,
                                           out_iov, resp_cap ? 1 : 0);
    if (err_out) {
        if (n >= sizeof(struct fuse_out_header)) {
            struct fuse_out_header oh;
            memcpy(&oh, resp_buf, sizeof(oh));
            assert(oh.unique == hdr.unique);
            assert(oh.len == n);
            *err_out = oh.error;
        } else {
            *err_out = 0;
        }
    }
    return n;
}

static size_t send_op_two(VirtIOFSLocalCore *core, uint32_t opcode,
                          uint64_t nodeid,
                          const void *a, size_t alen,
                          const void *b, size_t blen,
                          void *resp_buf, size_t resp_cap, int32_t *err_out)
{
    struct fuse_in_header hdr = {
        .len = (uint32_t)(sizeof(hdr) + alen + blen),
        .opcode = opcode,
        .unique = atomic_fetch_add(&g_unique, 1),
        .nodeid = nodeid,
    };
    struct iovec in_iov[3] = {
        { .iov_base = &hdr, .iov_len = sizeof(hdr) },
        { .iov_base = (void *)a, .iov_len = alen },
        { .iov_base = (void *)b, .iov_len = blen },
    };
    struct iovec out_iov[1] = {
        { .iov_base = resp_buf, .iov_len = resp_cap },
    };
    size_t n = virtio_fs_local_core_handle(core, in_iov, 3, out_iov, 1);
    assert(n >= sizeof(struct fuse_out_header));
    struct fuse_out_header oh;
    memcpy(&oh, resp_buf, sizeof(oh));
    assert(oh.unique == hdr.unique);
    assert(oh.len == n);
    *err_out = oh.error;
    return n;
}

static void test_translations(void)
{
    assert(virtio_fs_local_errno_to_linux(0) == 0);
    assert(virtio_fs_local_errno_to_linux(ENOENT) == 2);
    assert(virtio_fs_local_errno_to_linux(EAGAIN) == 11);
    assert(virtio_fs_local_errno_to_linux(EDEADLK) == 35);
    assert(virtio_fs_local_errno_to_linux(ENAMETOOLONG) == 36);
    assert(virtio_fs_local_errno_to_linux(ENOSYS) == 38);
    assert(virtio_fs_local_errno_to_linux(ENOTEMPTY) == 39);
    assert(virtio_fs_local_errno_to_linux(ELOOP) == 40);
    assert(virtio_fs_local_errno_to_linux(EOPNOTSUPP) == 95);
    assert(virtio_fs_local_errno_to_linux(ESTALE) == 116);

    /* Linux aarch64 O_WRONLY|O_APPEND under writeback upgrades to O_RDWR and strips O_APPEND. */
    int wb = virtio_fs_local_oflags_to_host(1U | (1U << 10), true);
    assert((wb & O_ACCMODE) == O_RDWR);
    assert((wb & O_APPEND) == 0);
    assert((wb & O_NOFOLLOW) != 0);
    assert((wb & O_CLOEXEC) != 0);

    int nowb = virtio_fs_local_oflags_to_host(1U | (1U << 10), false);
    assert((nowb & O_ACCMODE) == O_WRONLY);
    assert((nowb & O_APPEND) != 0);

    /* Linux aarch64 O_DIRECTORY is bit 14, O_CREAT bit 6, O_EXCL bit 7, O_TRUNC bit 9. */
    int dflags = virtio_fs_local_oflags_to_host((1U << 14) | (1U << 6) | (1U << 7) | (1U << 9), false);
    assert((dflags & O_DIRECTORY) != 0);
    assert((dflags & O_CREAT) != 0);
    assert((dflags & O_EXCL) != 0);
    assert((dflags & O_TRUNC) != 0);
}

typedef struct StressArgs {
    VirtIOFSLocalCore *core;
    uint64_t dir_nodeid;
    int worker_id;
} StressArgs;

static void *stress_worker(void *opaque)
{
    StressArgs *a = opaque;
    uint8_t resp[4096];
    int32_t err = 0;

    for (int i = 0; i < 40; i++) {
        char name[64];
        snprintf(name, sizeof(name), "t%d-f%d", a->worker_id, i);
        struct fuse_create_in cin = {
            .flags = 1U | (1U << 6) | (1U << 7), /* O_WRONLY|O_CREAT|O_EXCL */
            .mode = S_IFREG | 0600,
        };
        size_t n = send_op_two(a->core, FUSE_CREATE, a->dir_nodeid,
                               &cin, sizeof(cin), name, strlen(name) + 1,
                               resp, sizeof(resp), &err);
        assert(err == 0);
        assert(n == sizeof(struct fuse_out_header) + sizeof(struct fuse_entry_out) + sizeof(struct fuse_open_out));
        struct fuse_entry_out entry;
        struct fuse_open_out open_out;
        memcpy(&entry, resp + sizeof(struct fuse_out_header), sizeof(entry));
        memcpy(&open_out, resp + sizeof(struct fuse_out_header) + sizeof(entry), sizeof(open_out));

        char payload[64];
        int plen = snprintf(payload, sizeof(payload), "worker=%d iter=%d", a->worker_id, i);
        struct fuse_write_in win = { .fh = open_out.fh, .offset = 0, .size = (uint32_t)plen };
        send_op_two(a->core, FUSE_WRITE, entry.nodeid,
                    &win, sizeof(win), payload, (size_t)plen,
                    resp, sizeof(resp), &err);
        assert(err == 0);

        struct fuse_read_in rin = { .fh = open_out.fh, .offset = 0, .size = (uint32_t)plen };
        n = send_op(a->core, FUSE_READ, entry.nodeid, &rin, sizeof(rin),
                    resp, sizeof(resp), &err);
        assert(err == 0);
        assert(n == sizeof(struct fuse_out_header) + (size_t)plen);
        assert(memcmp(resp + sizeof(struct fuse_out_header), payload, (size_t)plen) == 0);

        struct fuse_release_in rel = { .fh = open_out.fh };
        send_op(a->core, FUSE_RELEASE, entry.nodeid, &rel, sizeof(rel),
                resp, sizeof(resp), &err);
        assert(err == 0);

        send_op(a->core, FUSE_UNLINK, a->dir_nodeid, name, strlen(name) + 1,
                resp, sizeof(resp), &err);
        assert(err == 0);

        struct fuse_forget_in fin = { .nlookup = 1 };
        n = send_op(a->core, FUSE_FORGET, entry.nodeid, &fin, sizeof(fin), NULL, 0, NULL);
        assert(n == 0);
    }
    return NULL;
}

typedef struct {
    VirtIOFSLocalCore *core;
    _Atomic int *stop;
} DestroyHammerArgs;

static void *destroy_hammer_worker(void *opaque)
{
    DestroyHammerArgs *a = opaque;
    uint8_t resp[4096];
    int32_t err = 0;
    struct fuse_getattr_in gin = {0};

    while (!atomic_load(a->stop)) {
        send_op(a->core, FUSE_GETATTR, FUSE_ROOT_ID, &gin, sizeof(gin),
                resp, sizeof(resp), &err);
        send_op(a->core, FUSE_LOOKUP, FUSE_ROOT_ID, "final", 6,
                resp, sizeof(resp), &err);
    }
    return NULL;
}

int main(int argc, char **argv)
{
    assert(argc == 3);
    const char *share_dir = argv[1];
    const char *outside_file = argv[2];

    test_translations();

    int err_init = 0;
    VirtIOFSLocalConfig bad_cfg = { .root_path = "relative/path" };
    assert(virtio_fs_local_core_new(&bad_cfg, &err_init) == NULL);
    assert(err_init == EINVAL);

    VirtIOFSLocalConfig cfg = {
        .root_path = share_dir,
        .guest_owner_uid = 1000,
        .guest_owner_gid = 1000,
        .cache_timeout_ms = 1000,
        .writeback = true,
    };
    VirtIOFSLocalCore *core = virtio_fs_local_core_new(&cfg, &err_init);
    assert(core != NULL && err_init == 0);

    uint8_t resp[65536];
    int32_t err = 0;

    /* 1. FUSE_INIT negotiation */
    struct fuse_init_in iin = {
        .major = 7,
        .minor = 39,
        .max_readahead = 2 * 1024 * 1024,
        .flags = FUSE_ASYNC_READ | FUSE_ATOMIC_O_TRUNC | FUSE_BIG_WRITES |
                 FUSE_AUTO_INVAL_DATA | FUSE_DO_READDIRPLUS |
                 FUSE_READDIRPLUS_AUTO | FUSE_WRITEBACK_CACHE |
                 FUSE_PARALLEL_DIROPS | FUSE_MAX_PAGES | FUSE_CACHE_SYMLINKS |
                 FUSE_HANDLE_KILLPRIV_V2,
    };
    size_t n = send_op(core, FUSE_INIT, 0, &iin, sizeof(iin), resp, sizeof(resp), &err);
    assert(err == 0 && n == sizeof(struct fuse_out_header) + sizeof(struct fuse_init_out));
    struct fuse_init_out iout;
    memcpy(&iout, resp + sizeof(struct fuse_out_header), sizeof(iout));
    assert(iout.major == 7 && iout.minor == 39);
    assert((iout.flags & FUSE_WRITEBACK_CACHE) != 0);
    assert((iout.flags & FUSE_DO_READDIRPLUS) != 0);
    assert(iout.max_write == 1024 * 1024);
    assert(iout.max_pages == 256);

    /* 2. FUSE_FLUSH and FUSE_ACCESS return -ENOSYS (Linux 38). */
    send_op(core, FUSE_FLUSH, FUSE_ROOT_ID, NULL, 0, resp, sizeof(resp), &err);
    assert(err == -38);
    send_op(core, FUSE_ACCESS, FUSE_ROOT_ID, NULL, 0, resp, sizeof(resp), &err);
    assert(err == -38);

    /* 3. Root GETATTR remaps host uid/gid to 1000:1000. */
    struct fuse_getattr_in gin = {0};
    n = send_op(core, FUSE_GETATTR, FUSE_ROOT_ID, &gin, sizeof(gin), resp, sizeof(resp), &err);
    assert(err == 0);
    struct fuse_attr_out gaout;
    memcpy(&gaout, resp + sizeof(struct fuse_out_header), sizeof(gaout));
    assert(gaout.attr.uid == 1000 && gaout.attr.gid == 1000);
    assert(S_ISDIR(gaout.attr.mode));
    assert(gaout.attr_valid == 1 && gaout.attr_valid_nsec == 0);

    /* 4. Untrusted guest name validation: reject .., ., /, unterminated, empty. */
    const char *bad_names[] = { "..", ".", "a/b", "/etc/passwd", "" };
    for (size_t i = 0; i < sizeof(bad_names) / sizeof(bad_names[0]); i++) {
        send_op(core, FUSE_LOOKUP, FUSE_ROOT_ID,
                bad_names[i], strlen(bad_names[i]) + 1, resp, sizeof(resp), &err);
        assert(err == -22); /* -EINVAL */
    }
    /* Unterminated name without NUL byte */
    send_op(core, FUSE_LOOKUP, FUSE_ROOT_ID, "abc", 3, resp, sizeof(resp), &err);
    assert(err == -22);

    /* 5. Symlink escape resistance: host NEVER follows symlinks on OPEN or LOOKUP. */
    char sym_payload[512];
    size_t sym_len = (size_t)snprintf(sym_payload, sizeof(sym_payload), "escape%c%s", '\0', outside_file) + 1;
    n = send_op(core, FUSE_SYMLINK, FUSE_ROOT_ID, sym_payload, sym_len, resp, sizeof(resp), &err);
    assert(err == 0);
    struct fuse_entry_out sym_entry;
    memcpy(&sym_entry, resp + sizeof(struct fuse_out_header), sizeof(sym_entry));
    assert(S_ISLNK(sym_entry.attr.mode));

    n = send_op(core, FUSE_READLINK, sym_entry.nodeid, NULL, 0, resp, sizeof(resp), &err);
    assert(err == 0);
    assert(n == sizeof(struct fuse_out_header) + strlen(outside_file));
    assert(memcmp(resp + sizeof(struct fuse_out_header), outside_file, strlen(outside_file)) == 0);

    struct fuse_open_in oin = { .flags = 0 };
    send_op(core, FUSE_OPEN, sym_entry.nodeid, &oin, sizeof(oin), resp, sizeof(resp), &err);
    assert(err == -40); /* -ELOOP: O_NOFOLLOW refused to open symlink target */

    /* 6. CREATE + WRITE + READ + FOPEN_KEEP_CACHE + external host edit invalidation. */
    struct fuse_create_in cin = {
        .flags = 1U | (1U << 6) | (1U << 7),
        .mode = S_IFREG | 0640,
    };
    send_op_two(core, FUSE_CREATE, FUSE_ROOT_ID,
                &cin, sizeof(cin), "alpha.txt", 10, resp, sizeof(resp), &err);
    assert(err == 0);
    struct fuse_entry_out a_entry;
    struct fuse_open_out a_open;
    memcpy(&a_entry, resp + sizeof(struct fuse_out_header), sizeof(a_entry));
    memcpy(&a_open, resp + sizeof(struct fuse_out_header) + sizeof(a_entry), sizeof(a_open));
    assert((a_entry.attr.mode & 0777) == 0640);
    assert((a_open.open_flags & FOPEN_KEEP_CACHE) != 0);

    const char *msg1 = "hello from guest";
    struct fuse_write_in win = { .fh = a_open.fh, .offset = 0, .size = (uint32_t)strlen(msg1) };
    send_op_two(core, FUSE_WRITE, a_entry.nodeid, &win, sizeof(win),
                msg1, strlen(msg1), resp, sizeof(resp), &err);
    assert(err == 0);

    struct fuse_release_in rel = { .fh = a_open.fh };
    send_op(core, FUSE_RELEASE, a_entry.nodeid, &rel, sizeof(rel), resp, sizeof(resp), &err);
    assert(err == 0);

    /* First open after WRITE refreshes cached attrs; second open of the unchanged file reuses cache. */
    send_op(core, FUSE_OPEN, a_entry.nodeid, &oin, sizeof(oin), resp, sizeof(resp), &err);
    assert(err == 0);
    struct fuse_open_out reopen1;
    memcpy(&reopen1, resp + sizeof(struct fuse_out_header), sizeof(reopen1));
    assert((reopen1.open_flags & FOPEN_KEEP_CACHE) == 0);
    rel.fh = reopen1.fh;
    send_op(core, FUSE_RELEASE, a_entry.nodeid, &rel, sizeof(rel), resp, sizeof(resp), &err);
    assert(err == 0);

    send_op(core, FUSE_OPEN, a_entry.nodeid, &oin, sizeof(oin), resp, sizeof(resp), &err);
    assert(err == 0);
    memcpy(&reopen1, resp + sizeof(struct fuse_out_header), sizeof(reopen1));
    assert((reopen1.open_flags & FOPEN_KEEP_CACHE) != 0);
    rel.fh = reopen1.fh;
    send_op(core, FUSE_RELEASE, a_entry.nodeid, &rel, sizeof(rel), resp, sizeof(resp), &err);
    assert(err == 0);

    /* External Mac edit changes size/mtime: next OPEN must clear FOPEN_KEEP_CACHE. */
    char host_path[PATH_MAX];
    snprintf(host_path, sizeof(host_path), "%s/alpha.txt", share_dir);
    FILE *fp = fopen(host_path, "wb");
    assert(fp != NULL);
    fputs("modified externally by macOS host!", fp);
    fclose(fp);

    send_op(core, FUSE_OPEN, a_entry.nodeid, &oin, sizeof(oin), resp, sizeof(resp), &err);
    assert(err == 0);
    struct fuse_open_out reopen2;
    memcpy(&reopen2, resp + sizeof(struct fuse_out_header), sizeof(reopen2));
    assert((reopen2.open_flags & FOPEN_KEEP_CACHE) == 0);

    struct fuse_read_in rin = { .fh = reopen2.fh, .offset = 0, .size = 128 };
    n = send_op(core, FUSE_READ, a_entry.nodeid, &rin, sizeof(rin), resp, sizeof(resp), &err);
    assert(err == 0);
    assert(n == sizeof(struct fuse_out_header) + strlen("modified externally by macOS host!"));
    assert(memcmp(resp + sizeof(struct fuse_out_header), "modified externally by macOS host!",
                  strlen("modified externally by macOS host!")) == 0);

    /* 7. Unlinked-open-file persistence: unlink while open, still read/fstat/ftruncate! */
    send_op(core, FUSE_UNLINK, FUSE_ROOT_ID, "alpha.txt", 10, resp, sizeof(resp), &err);
    assert(err == 0);
    gin.getattr_flags = FUSE_GETATTR_FH;
    gin.fh = reopen2.fh;
    send_op(core, FUSE_GETATTR, a_entry.nodeid, &gin, sizeof(gin), resp, sizeof(resp), &err);
    assert(err == 0);
    /* GETATTR without FH on open unlinked inode falls back to open_files list. */
    gin.getattr_flags = 0;
    gin.fh = 0;
    send_op(core, FUSE_GETATTR, a_entry.nodeid, &gin, sizeof(gin), resp, sizeof(resp), &err);
    assert(err == 0);
    rel.fh = reopen2.fh;
    send_op(core, FUSE_RELEASE, a_entry.nodeid, &rel, sizeof(rel), resp, sizeof(resp), &err);
    assert(err == 0);

    /* 8. MKDIR + RENAME2 (NOREPLACE and EXCHANGE) + LINK + SETATTR + FALLOCATE + LSEEK. */
    struct fuse_mkdir_in min = { .mode = 0755 };
    send_op_two(core, FUSE_MKDIR, FUSE_ROOT_ID, &min, sizeof(min), "sub", 4,
                resp, sizeof(resp), &err);
    assert(err == 0);
    struct fuse_entry_out sub_entry;
    memcpy(&sub_entry, resp + sizeof(struct fuse_out_header), sizeof(sub_entry));

    send_op_two(core, FUSE_CREATE, sub_entry.nodeid, &cin, sizeof(cin), "f1", 3,
                resp, sizeof(resp), &err);
    assert(err == 0);
    struct fuse_entry_out f1_entry;
    struct fuse_open_out f1_open;
    memcpy(&f1_entry, resp + sizeof(struct fuse_out_header), sizeof(f1_entry));
    memcpy(&f1_open, resp + sizeof(struct fuse_out_header) + sizeof(f1_entry), sizeof(f1_open));

    struct fuse_fallocate_in falloc = { .fh = f1_open.fh, .offset = 0, .length = 4096, .mode = 0 };
    send_op(core, FUSE_FALLOCATE, f1_entry.nodeid, &falloc, sizeof(falloc), resp, sizeof(resp), &err);
    assert(err == -95); /* -EOPNOTSUPP: never claim reservation without allocating blocks */

    struct fuse_setattr_in sin_grow = { .valid = FATTR_FH | FATTR_SIZE, .fh = f1_open.fh, .size = 4096 };
    send_op(core, FUSE_SETATTR, f1_entry.nodeid, &sin_grow, sizeof(sin_grow), resp, sizeof(resp), &err);
    assert(err == 0);

    struct fuse_lseek_in lin = { .fh = f1_open.fh, .offset = 0, .whence = 2 /* SEEK_END */ };
    send_op(core, FUSE_LSEEK, f1_entry.nodeid, &lin, sizeof(lin), resp, sizeof(resp), &err);
    assert(err == 0);
    struct fuse_lseek_out lout;
    memcpy(&lout, resp + sizeof(struct fuse_out_header), sizeof(lout));
    assert(lout.offset == 4096);

    struct fuse_setattr_in sin = { .valid = FATTR_FH | FATTR_SIZE | FATTR_MODE, .fh = f1_open.fh, .size = 128, .mode = 0600 };
    send_op(core, FUSE_SETATTR, f1_entry.nodeid, &sin, sizeof(sin), resp, sizeof(resp), &err);
    assert(err == 0);
    memcpy(&gaout, resp + sizeof(struct fuse_out_header), sizeof(gaout));
    assert(gaout.attr.size == 128);

    rel.fh = f1_open.fh;
    send_op(core, FUSE_RELEASE, f1_entry.nodeid, &rel, sizeof(rel), resp, sizeof(resp), &err);
    assert(err == 0);

    /* Path-based truncate (no FATTR_FH) succeeds even while another handle is open O_RDONLY. */
    send_op(core, FUSE_OPEN, f1_entry.nodeid, &oin, sizeof(oin), resp, sizeof(resp), &err);
    assert(err == 0);
    struct fuse_open_out ro_open;
    memcpy(&ro_open, resp + sizeof(struct fuse_out_header), sizeof(ro_open));
    struct fuse_setattr_in path_trunc = { .valid = FATTR_SIZE, .size = 64 };
    send_op(core, FUSE_SETATTR, f1_entry.nodeid, &path_trunc, sizeof(path_trunc), resp, sizeof(resp), &err);
    assert(err == 0);
    memcpy(&gaout, resp + sizeof(struct fuse_out_header), sizeof(gaout));
    assert(gaout.attr.size == 64);
    rel.fh = ro_open.fh;
    send_op(core, FUSE_RELEASE, f1_entry.nodeid, &rel, sizeof(rel), resp, sizeof(resp), &err);
    assert(err == 0);

    /* Hard link f1 -> f2, verify same nodeid! */
    struct fuse_link_in link_in = { .oldnodeid = f1_entry.nodeid };
    send_op_two(core, FUSE_LINK, sub_entry.nodeid, &link_in, sizeof(link_in), "f2", 3,
                resp, sizeof(resp), &err);
    assert(err == 0);
    struct fuse_entry_out f2_entry;
    memcpy(&f2_entry, resp + sizeof(struct fuse_out_header), sizeof(f2_entry));
    assert(f2_entry.nodeid == f1_entry.nodeid && f2_entry.attr.nlink == 2);

    /* Create f3, test RENAME_NOREPLACE fails with -EEXIST, RENAME_EXCHANGE swaps. */
    send_op_two(core, FUSE_CREATE, sub_entry.nodeid, &cin, sizeof(cin), "f3", 3,
                resp, sizeof(resp), &err);
    assert(err == 0);
    struct fuse_open_out f3_open;
    memcpy(&f3_open, resp + sizeof(struct fuse_out_header) + sizeof(struct fuse_entry_out), sizeof(f3_open));
    rel.fh = f3_open.fh;
    send_op(core, FUSE_RELEASE, 0, &rel, sizeof(rel), resp, sizeof(resp), &err);
    assert(err == 0);

    struct fuse_rename2_in r2 = { .newdir = sub_entry.nodeid, .flags = 1U /* NOREPLACE */ };
    const char rnames[] = "f1\0f3";
    send_op_two(core, FUSE_RENAME2, sub_entry.nodeid, &r2, sizeof(r2), rnames, sizeof(rnames),
                resp, sizeof(resp), &err);
    assert(err == -17); /* -EEXIST */

    r2.flags = 2U; /* EXCHANGE */
    send_op_two(core, FUSE_RENAME2, sub_entry.nodeid, &r2, sizeof(r2), rnames, sizeof(rnames),
                resp, sizeof(resp), &err);
    assert(err == 0);

    /* 9. OPENDIR (no stale dir cache) + READDIR / READDIRPLUS pagination + consistent ino. */
    send_op(core, FUSE_OPENDIR, sub_entry.nodeid, &oin, sizeof(oin), resp, sizeof(resp), &err);
    assert(err == 0);
    struct fuse_open_out dh_out;
    memcpy(&dh_out, resp + sizeof(struct fuse_out_header), sizeof(dh_out));
    assert(dh_out.open_flags == 0);

    uint64_t dir_off = 0;
    int seen_entries = 0;
    uint64_t f2_plus_ino = 0;
    for (;;) {
        struct fuse_read_in din = { .fh = dh_out.fh, .offset = dir_off, .size = 220 };
        n = send_op(core, FUSE_READDIRPLUS, sub_entry.nodeid, &din, sizeof(din),
                    resp, sizeof(resp), &err);
        assert(err == 0);
        size_t body = n - sizeof(struct fuse_out_header);
        if (body == 0) {
            break;
        }
        size_t pos = 0;
        while (pos < body) {
            struct fuse_direntplus *dp = (struct fuse_direntplus *)(resp + sizeof(struct fuse_out_header) + pos);
            dir_off = dp->dirent.off;
            if (dp->dirent.namelen == 2 && memcmp(dp->dirent.name, "f2", 2) == 0) {
                assert(dp->dirent.ino == dp->entry_out.attr.ino);
                f2_plus_ino = dp->dirent.ino;
            }
            seen_entries++;
            pos += FUSE_DIRENTPLUS_SIZE(dp);
        }
    }
    assert(seen_entries >= 5 && f2_plus_ino != 0); /* ., .., f1, f2, f3 */
    /* Plain READDIR on the same handle (rewound to offset 0) reports the exact same ino. */
    uint64_t f2_plain_ino = 0;
    dir_off = 0;
    for (;;) {
        struct fuse_read_in din = { .fh = dh_out.fh, .offset = dir_off, .size = 48 };
        n = send_op(core, FUSE_READDIR, sub_entry.nodeid, &din, sizeof(din),
                    resp, sizeof(resp), &err);
        assert(err == 0);
        size_t body = n - sizeof(struct fuse_out_header);
        if (body == 0) {
            break;
        }
        size_t pos = 0;
        while (pos < body) {
            struct fuse_dirent *d = (struct fuse_dirent *)(resp + sizeof(struct fuse_out_header) + pos);
            dir_off = d->off;
            if (d->namelen == 2 && memcmp(d->name, "f2", 2) == 0) {
                f2_plain_ino = d->ino;
            }
            pos += FUSE_DIRENT_SIZE(d);
        }
    }
    assert(f2_plain_ino == f2_plus_ino);
    assert(f2_plain_ino == f2_entry.attr.ino);
    rel.fh = dh_out.fh;
    send_op(core, FUSE_RELEASEDIR, sub_entry.nodeid, &rel, sizeof(rel), resp, sizeof(resp), &err);
    assert(err == 0);

    /* Host adds a new file in sub; next OPENDIR + READDIR sees it immediately. */
    {
        char host_added[PATH_MAX];
        snprintf(host_added, sizeof(host_added), "%s/sub/from-mac", share_dir);
        int afd = open(host_added, O_WRONLY | O_CREAT | O_TRUNC, 0600);
        assert(afd >= 0 && close(afd) == 0);
        send_op(core, FUSE_OPENDIR, sub_entry.nodeid, &oin, sizeof(oin), resp, sizeof(resp), &err);
        assert(err == 0);
        memcpy(&dh_out, resp + sizeof(struct fuse_out_header), sizeof(dh_out));
        bool found_added = false;
        dir_off = 0;
        for (;;) {
            struct fuse_read_in din = { .fh = dh_out.fh, .offset = dir_off, .size = 4096 };
            n = send_op(core, FUSE_READDIR, sub_entry.nodeid, &din, sizeof(din),
                        resp, sizeof(resp), &err);
            assert(err == 0);
            size_t body = n - sizeof(struct fuse_out_header);
            if (body == 0) break;
            size_t pos = 0;
            while (pos < body) {
                struct fuse_dirent *d = (struct fuse_dirent *)(resp + sizeof(struct fuse_out_header) + pos);
                dir_off = d->off;
                if (d->namelen == 8 && memcmp(d->name, "from-mac", 8) == 0) {
                    found_added = true;
                }
                pos += FUSE_DIRENT_SIZE(d);
            }
        }
        assert(found_added);
        rel.fh = dh_out.fh;
        send_op(core, FUSE_RELEASEDIR, sub_entry.nodeid, &rel, sizeof(rel), resp, sizeof(resp), &err);
        assert(err == 0);
    }

    /* 10. STATFS */
    send_op(core, FUSE_STATFS, FUSE_ROOT_ID, NULL, 0, resp, sizeof(resp), &err);
    assert(err == 0);
    struct fuse_statfs_out sfs;
    memcpy(&sfs, resp + sizeof(struct fuse_out_header), sizeof(sfs));
    assert(sfs.st.bsize > 0 && sfs.st.namelen == 255);

    /* 11. Multi-threaded stress test across 4 concurrent worker threads. */
    pthread_t threads[4];
    StressArgs sargs[4];
    for (int i = 0; i < 4; i++) {
        sargs[i].core = core;
        sargs[i].dir_nodeid = sub_entry.nodeid;
        sargs[i].worker_id = i;
        assert(pthread_create(&threads[i], NULL, stress_worker, &sargs[i]) == 0);
    }
    for (int i = 0; i < 4; i++) {
        assert(pthread_join(threads[i], NULL) == 0);
    }

    /* 12. Reset + re-init cleanly drops handles/inodes without leaking FDs. */
    virtio_fs_local_core_reset(core);
    send_op(core, FUSE_GETATTR, FUSE_ROOT_ID, &gin, sizeof(gin), resp, sizeof(resp), &err);
    assert(err == 0);
    send_op(core, FUSE_GETATTR, sub_entry.nodeid, &gin, sizeof(gin), resp, sizeof(resp), &err);
    assert(err == -2); /* -ENOENT after reset */

    /* 13. Hard-link surviving aliases stay reachable if macOS unlinks or
     * atomically replaces another alias, and FUSE_INIT negotiates FUSE_AUTO_INVAL_DATA. */
    {
        struct fuse_init_in init_in_hl = {
            .major = FUSE_KERNEL_VERSION,
            .minor = FUSE_KERNEL_MINOR_VERSION,
            .max_readahead = 1048576,
            .flags = FUSE_ATOMIC_O_TRUNC | FUSE_BIG_WRITES | FUSE_AUTO_INVAL_DATA,
        };
        send_op(core, FUSE_INIT, 0, &init_in_hl, sizeof(init_in_hl), resp, sizeof(resp), &err);
        assert(err == 0);
        struct fuse_init_out init_out_hl;
        memcpy(&init_out_hl, resp + sizeof(struct fuse_out_header), sizeof(init_out_hl));
        assert((init_out_hl.flags & FUSE_AUTO_INVAL_DATA) != 0);

        struct fuse_create_in c_hl = { .flags = 1U | (1U << 6) | (1U << 7), .mode = 0100600 };
        send_op_two(core, FUSE_CREATE, FUSE_ROOT_ID, &c_hl, sizeof(c_hl), "hl-a", 5, resp, sizeof(resp), &err);
        assert(err == 0);
        struct fuse_entry_out hl_e;
        struct fuse_open_out hl_o;
        memcpy(&hl_e, resp + sizeof(struct fuse_out_header), sizeof(hl_e));
        memcpy(&hl_o, resp + sizeof(struct fuse_out_header) + sizeof(hl_e), sizeof(hl_o));
        struct fuse_write_in hl_w = { .fh = hl_o.fh, .offset = 0, .size = 7 };
        send_op_two(core, FUSE_WRITE, hl_e.nodeid, &hl_w, sizeof(hl_w), "survive", 7, resp, sizeof(resp), &err);
        assert(err == 0);
        rel.fh = hl_o.fh;
        send_op(core, FUSE_RELEASE, hl_e.nodeid, &rel, sizeof(rel), resp, sizeof(resp), &err);
        assert(err == 0);

        struct fuse_link_in lin_hl = { .oldnodeid = hl_e.nodeid };
        send_op_two(core, FUSE_LINK, FUSE_ROOT_ID, &lin_hl, sizeof(lin_hl), "hl-b", 5, resp, sizeof(resp), &err);
        assert(err == 0);
        send_op_two(core, FUSE_LINK, FUSE_ROOT_ID, &lin_hl, sizeof(lin_hl), "hl-c", 5, resp, sizeof(resp), &err);
        assert(err == 0);

        /* Lookup hl-a so it is promoted to head, then delete hl-a on host without telling guest. */
        send_op(core, FUSE_LOOKUP, FUSE_ROOT_ID, "hl-a", 5, resp, sizeof(resp), &err);
        assert(err == 0);
        char host_hla[PATH_MAX], host_hlc[PATH_MAX];
        snprintf(host_hla, sizeof(host_hla), "%s/hl-a", share_dir);
        snprintf(host_hlc, sizeof(host_hlc), "%s/hl-c", share_dir);
        assert(unlink(host_hla) == 0);

        /* Atomically replace hl-c on host with a symlink so only hl-b remains for hl_e.nodeid. */
        assert(unlink(host_hlc) == 0 && symlink(outside_file, host_hlc) == 0);
        /* Promote hl-c to head (Wait: hl-a is unlinked, hl-c is symlink, hl-b survives). */
        send_op(core, FUSE_GETATTR, hl_e.nodeid, &gin, sizeof(gin), resp, sizeof(resp), &err);
        assert(err == 0);
        struct fuse_open_in oi_hl = { .flags = 0 };
        send_op(core, FUSE_OPEN, hl_e.nodeid, &oi_hl, sizeof(oi_hl), resp, sizeof(resp), &err);
        assert(err == 0);
        struct fuse_open_out hl_ro;
        memcpy(&hl_ro, resp + sizeof(struct fuse_out_header), sizeof(hl_ro));
        struct fuse_read_in ri_hl = { .fh = hl_ro.fh, .offset = 0, .size = 16 };
        n = send_op(core, FUSE_READ, hl_e.nodeid, &ri_hl, sizeof(ri_hl), resp, sizeof(resp), &err);
        assert(err == 0 && n == sizeof(struct fuse_out_header) + 7);
        assert(memcmp(resp + sizeof(struct fuse_out_header), "survive", 7) == 0);
        rel.fh = hl_ro.fh;
        send_op(core, FUSE_RELEASE, hl_e.nodeid, &rel, sizeof(rel), resp, sizeof(resp), &err);
        assert(err == 0);

        /* Replacing a symlink atomically on host causes READLINK on old nodeid to return -ESTALE. */
        char sym2_payload[64];
        size_t sym2_len = (size_t)snprintf(sym2_payload, sizeof(sym2_payload), "sym-stale%cfirst-target", '\0') + 1;
        send_op(core, FUSE_SYMLINK, FUSE_ROOT_ID, sym2_payload, sym2_len, resp, sizeof(resp), &err);
        assert(err == 0);
        struct fuse_entry_out sym2_e;
        memcpy(&sym2_e, resp + sizeof(struct fuse_out_header), sizeof(sym2_e));
        char host_sym2[PATH_MAX], host_sym2_tmp[PATH_MAX];
        snprintf(host_sym2, sizeof(host_sym2), "%s/sym-stale", share_dir);
        snprintf(host_sym2_tmp, sizeof(host_sym2_tmp), "%s/sym-stale.new", share_dir);
        assert(symlink("second-target", host_sym2_tmp) == 0 && rename(host_sym2_tmp, host_sym2) == 0);
        send_op(core, FUSE_READLINK, sym2_e.nodeid, NULL, 0, resp, sizeof(resp), &err);
        assert(err == -116); /* -ESTALE */
    }

    /* 14. Write-through mode: guest writes clear cached attrs so concurrent
     * Mac edits cannot be concealed, unchanged opens set FOPEN_KEEP_CACHE,
     * same-size host edit after LOOKUP+GETATTR clears FOPEN_KEEP_CACHE,
     * atomic replacement returns -ESTALE for OPEN/SETATTR/LINK without mutating
     * the replacement, O_APPEND preserves Mac appends while FUSE_WRITE_CACHE
     * honors offset, and EMFILE never truncates. */
    {
        struct fuse_init_in init_in2 = {
            .major = FUSE_KERNEL_VERSION,
            .minor = FUSE_KERNEL_MINOR_VERSION,
            .max_readahead = 1048576,
            .flags = FUSE_ATOMIC_O_TRUNC | FUSE_BIG_WRITES | FUSE_AUTO_INVAL_DATA,
        };
        send_op(core, FUSE_INIT, 0, &init_in2, sizeof(init_in2), resp, sizeof(resp), &err);
        assert(err == 0);

        struct fuse_create_in c2 = { .flags = 1 /* WRONLY */ | (1U << 6) | (1U << 7), .mode = 0100600 };
        send_op_two(core, FUSE_CREATE, FUSE_ROOT_ID, &c2, sizeof(c2), "stage", 6, resp, sizeof(resp), &err);
        assert(err == 0);
        struct fuse_entry_out se;
        struct fuse_open_out so;
        memcpy(&se, resp + sizeof(struct fuse_out_header), sizeof(se));
        memcpy(&so, resp + sizeof(struct fuse_out_header) + sizeof(se), sizeof(so));

        const char payload[] = "renamed-keep-cache";
        struct fuse_write_in wi = { .fh = so.fh, .offset = 0, .size = sizeof(payload) - 1 };
        send_op_two(core, FUSE_WRITE, se.nodeid, &wi, sizeof(wi), payload, sizeof(payload) - 1, resp, sizeof(resp), &err);
        assert(err == 0);

        rel.fh = so.fh;
        send_op(core, FUSE_RELEASE, se.nodeid, &rel, sizeof(rel), resp, sizeof(resp), &err);
        assert(err == 0);

        /* SYNCFS immediately after writable RELEASE drains and syncs deferred closes. */
        send_op(core, FUSE_SYNCFS, FUSE_ROOT_ID, NULL, 0, resp, sizeof(resp), &err);
        assert(err == 0);

        struct fuse_rename2_in rn = { .newdir = FUSE_ROOT_ID, .flags = 0 };
        const char rn_names[] = "stage\0final";
        send_op_two(core, FUSE_RENAME2, FUSE_ROOT_ID, &rn, sizeof(rn), rn_names, sizeof(rn_names), resp, sizeof(resp), &err);
        assert(err == 0);

        /* First OPEN after WRITE refreshes cached attrs (no FOPEN_KEEP_CACHE). */
        struct fuse_open_in oi = { .flags = 0 /* RDONLY */ };
        send_op(core, FUSE_OPEN, se.nodeid, &oi, sizeof(oi), resp, sizeof(resp), &err);
        assert(err == 0);
        struct fuse_open_out oo;
        memcpy(&oo, resp + sizeof(struct fuse_out_header), sizeof(oo));
        assert((oo.open_flags & FOPEN_KEEP_CACHE) == 0);
        assert((oo.open_flags & FOPEN_NOFLUSH) != 0);
        rel.fh = oo.fh;
        send_op(core, FUSE_RELEASE, se.nodeid, &rel, sizeof(rel), resp, sizeof(resp), &err);
        assert(err == 0);

        /* Subsequent OPEN of the unchanged file reuses cache (FOPEN_KEEP_CACHE). */
        send_op(core, FUSE_OPEN, se.nodeid, &oi, sizeof(oi), resp, sizeof(resp), &err);
        assert(err == 0);
        memcpy(&oo, resp + sizeof(struct fuse_out_header), sizeof(oo));
        assert((oo.open_flags & FOPEN_KEEP_CACHE) != 0);
        assert((oo.open_flags & FOPEN_NOFLUSH) != 0);
        rel.fh = oo.fh;
        send_op(core, FUSE_RELEASE, se.nodeid, &rel, sizeof(rel), resp, sizeof(resp), &err);
        assert(err == 0);

        /* Same-size Mac edit + LOOKUP + GETATTR must STILL clear FOPEN_KEEP_CACHE on OPEN. */
        char host_final[PATH_MAX];
        snprintf(host_final, sizeof(host_final), "%s/final", share_dir);
        struct timespec bump[2] = { { 1700001234, 0 }, { 1700001234, 0 } };
        int sfd = open(host_final, O_WRONLY);
        assert(sfd >= 0 && write(sfd, "SAME-SIZE-MAC-EDIT", sizeof(payload) - 1) == (ssize_t)(sizeof(payload) - 1));
        assert(futimens(sfd, bump) == 0 && close(sfd) == 0);

        send_op(core, FUSE_LOOKUP, FUSE_ROOT_ID, "final", 6, resp, sizeof(resp), &err);
        assert(err == 0);
        send_op(core, FUSE_GETATTR, se.nodeid, &gin, sizeof(gin), resp, sizeof(resp), &err);
        assert(err == 0);
        send_op(core, FUSE_OPEN, se.nodeid, &oi, sizeof(oi), resp, sizeof(resp), &err);
        assert(err == 0);
        memcpy(&oo, resp + sizeof(struct fuse_out_header), sizeof(oo));
        assert((oo.open_flags & FOPEN_KEEP_CACHE) == 0);
        /* Keep oo open (simulating process A) while host atomically replaces "final". */
        char host_tmp[PATH_MAX];
        snprintf(host_tmp, sizeof(host_tmp), "%s/final.new", share_dir);
        int hfd = open(host_tmp, O_WRONLY | O_CREAT | O_TRUNC, 0600);
        assert(hfd >= 0 && write(hfd, "replaced-by-host", 16) == 16 && close(hfd) == 0);
        assert(rename(host_tmp, host_final) == 0);

        /* Stale nodeid LINK must return -ESTALE rather than linking the replacement. */
        struct fuse_link_in stale_link = { .oldnodeid = se.nodeid };
        send_op_two(core, FUSE_LINK, FUSE_ROOT_ID, &stale_link, sizeof(stale_link),
                    "stale-link", 11, resp, sizeof(resp), &err);
        assert(err == -116); /* -ESTALE */

        /* Process B opens stale nodeid with O_TRUNC: must return -ESTALE and NOT truncate new file! */
        struct fuse_open_in oi_trunc = { .flags = 1U /* WRONLY */ | (1U << 9) /* O_TRUNC */ };
        send_op(core, FUSE_OPEN, se.nodeid, &oi_trunc, sizeof(oi_trunc), resp, sizeof(resp), &err);
        assert(err == -116); /* -ESTALE */
        struct stat check_new;
        assert(stat(host_final, &check_new) == 0 && check_new.st_size == 16);

        rel.fh = oo.fh;
        send_op(core, FUSE_RELEASE, se.nodeid, &rel, sizeof(rel), resp, sizeof(resp), &err);
        assert(err == 0);

        /* Fresh lookup gets the new inode. */
        send_op(core, FUSE_LOOKUP, FUSE_ROOT_ID, "final", 6, resp, sizeof(resp), &err);
        assert(err == 0);
        struct fuse_entry_out fe;
        memcpy(&fe, resp + sizeof(struct fuse_out_header), sizeof(fe));
        assert(fe.nodeid != se.nodeid && fe.attr.size == 16);

        /* O_APPEND on Darwin appends past Mac additions, FUSE_WRITE_CACHE still
         * honors offset 0, and guest write after Mac edit clears keep-cache! */
        struct fuse_open_in oi_app = { .flags = 2U /* RDWR */ | (1U << 10) /* O_APPEND */ };
        send_op(core, FUSE_OPEN, fe.nodeid, &oi_app, sizeof(oi_app), resp, sizeof(resp), &err);
        assert(err == 0);
        struct fuse_open_out app_out;
        memcpy(&app_out, resp + sizeof(struct fuse_out_header), sizeof(app_out));

        int mac_app = open(host_final, O_WRONLY | O_APPEND);
        assert(mac_app >= 0 && write(mac_app, "+MAC", 4) == 4 && close(mac_app) == 0);

        struct fuse_write_in w_app = {
            .fh = app_out.fh,
            .offset = 16,
            .size = 6,
            .flags = 2U | (1U << 10), /* LINUX_O_APPEND */
        };
        send_op_two(core, FUSE_WRITE, fe.nodeid, &w_app, sizeof(w_app), "+GUEST", 6, resp, sizeof(resp), &err);
        assert(err == 0);

        /* MAP_SHARED writeback (FUSE_WRITE_CACHE) at offset 0 must overwrite offset 0, not append. */
        struct fuse_write_in w_mmap = {
            .fh = app_out.fh,
            .offset = 0,
            .size = 4,
            .write_flags = FUSE_WRITE_CACHE,
            .flags = 2U | (1U << 10),
        };
        send_op_two(core, FUSE_WRITE, fe.nodeid, &w_mmap, sizeof(w_mmap), "MMAP", 4, resp, sizeof(resp), &err);
        assert(err == 0);

        send_op(core, FUSE_SYNCFS, FUSE_ROOT_ID, NULL, 0, resp, sizeof(resp), &err);
        assert(err == 0);

        rel.fh = app_out.fh;
        send_op(core, FUSE_RELEASE, fe.nodeid, &rel, sizeof(rel), resp, sizeof(resp), &err);
        assert(err == 0);

        /* Next OPEN must NOT set FOPEN_KEEP_CACHE because Mac modified the file before guest wrote. */
        send_op(core, FUSE_OPEN, fe.nodeid, &oi, sizeof(oi), resp, sizeof(resp), &err);
        assert(err == 0);
        memcpy(&oo, resp + sizeof(struct fuse_out_header), sizeof(oo));
        assert((oo.open_flags & FOPEN_KEEP_CACHE) == 0);
        rel.fh = oo.fh;
        send_op(core, FUSE_RELEASE, fe.nodeid, &rel, sizeof(rel), resp, sizeof(resp), &err);
        assert(err == 0);

        char verify[64] = {0};
        int vfd = open(host_final, O_RDONLY);
        assert(vfd >= 0 && read(vfd, verify, sizeof(verify)) == 26 && close(vfd) == 0);
        assert(memcmp(verify, "MMAPaced-by-host+MAC+GUEST", 26) == 0);

        /* Reaching handle limit must fail with -EMFILE without truncating on OPEN(O_TRUNC). */
        struct rlimit rl;
        if (getrlimit(RLIMIT_NOFILE, &rl) == 0 && rl.rlim_cur < 6144) {
            rl.rlim_cur = rl.rlim_max < 6144 ? rl.rlim_max : 6144;
            setrlimit(RLIMIT_NOFILE, &rl);
        }
        if (getrlimit(RLIMIT_NOFILE, &rl) == 0 && rl.rlim_cur >= 4200) {
            uint64_t *fhs = calloc(4096, sizeof(uint64_t));
            assert(fhs != NULL);
            int opened = 0;
            for (int k = 0; k < 4096; k++) {
                send_op(core, FUSE_OPEN, fe.nodeid, &oi, sizeof(oi), resp, sizeof(resp), &err);
                assert(err == 0);
                memcpy(&oo, resp + sizeof(struct fuse_out_header), sizeof(oo));
                fhs[opened++] = oo.fh;
            }
            send_op(core, FUSE_OPEN, fe.nodeid, &oi_trunc, sizeof(oi_trunc), resp, sizeof(resp), &err);
            assert(err == -24); /* -EMFILE */
            struct stat intact;
            assert(stat(host_final, &intact) == 0 && intact.st_size == 26);

            struct fuse_create_in c_trunc = {
                .flags = 1U | (1U << 6) | (1U << 9), /* WRONLY|CREAT|TRUNC */
                .mode = 0100600,
            };
            send_op_two(core, FUSE_CREATE, FUSE_ROOT_ID, &c_trunc, sizeof(c_trunc),
                        "final", 6, resp, sizeof(resp), &err);
            assert(err == -24); /* -EMFILE */
            assert(stat(host_final, &intact) == 0 && intact.st_size == 26);

            for (int k = 0; k < opened; k++) {
                rel.fh = fhs[k];
                send_op(core, FUSE_RELEASE, fe.nodeid, &rel, sizeof(rel), resp, sizeof(resp), &err);
                assert(err == 0);
            }
            free(fhs);
        }

        /* 14b. O_RDONLY | O_TRUNC succeeds on writable file in both OPEN and CREATE. */
        {
            struct fuse_open_in oi_ro_trunc = { .flags = 0U /* RDONLY */ | (1U << 9) /* O_TRUNC */ };
            send_op(core, FUSE_OPEN, fe.nodeid, &oi_ro_trunc, sizeof(oi_ro_trunc), resp, sizeof(resp), &err);
            assert(err == 0);
            memcpy(&oo, resp + sizeof(struct fuse_out_header), sizeof(oo));
            struct stat st_z;
            assert(stat(host_final, &st_z) == 0 && st_z.st_size == 0);
            rel.fh = oo.fh;
            send_op(core, FUSE_RELEASE, fe.nodeid, &rel, sizeof(rel), resp, sizeof(resp), &err);
            assert(err == 0);

            int rfd2 = open(host_final, O_WRONLY);
            assert(rfd2 >= 0 && write(rfd2, "repopulated", 11) == 11 && close(rfd2) == 0);
            struct fuse_create_in c_ro_trunc = {
                .flags = 0U /* RDONLY */ | (1U << 6) /* CREAT */ | (1U << 9) /* TRUNC */,
                .mode = 0100600,
            };
            send_op_two(core, FUSE_CREATE, FUSE_ROOT_ID, &c_ro_trunc, sizeof(c_ro_trunc),
                        "final", 6, resp, sizeof(resp), &err);
            assert(err == 0);
            memcpy(&oo, resp + sizeof(struct fuse_out_header) + sizeof(struct fuse_entry_out), sizeof(oo));
            assert(stat(host_final, &st_z) == 0 && st_z.st_size == 0);
            rel.fh = oo.fh;
            send_op(core, FUSE_RELEASE, fe.nodeid, &rel, sizeof(rel), resp, sizeof(resp), &err);
            assert(err == 0);
        }

        /* 14c. user.* xattrs pass through, non-user.* returns -EOPNOTSUPP, com.apple.* filtered. */
        {
            uint32_t sx_hdr[2] = { 5, 1 /* LINUX_XATTR_CREATE */ };
            uint8_t sx_body[64];
            size_t sx_n = sizeof(sx_hdr);
            memcpy(sx_body, sx_hdr, sizeof(sx_hdr));
            memcpy(sx_body + sx_n, "user.tag", 9); sx_n += 9;
            memcpy(sx_body + sx_n, "hello", 5); sx_n += 5;
            send_op(core, FUSE_SETXATTR, fe.nodeid, sx_body, sx_n, resp, sizeof(resp), &err);
            assert(err == 0);
            /* Duplicate XATTR_CREATE returns -EEXIST (-17). */
            send_op(core, FUSE_SETXATTR, fe.nodeid, sx_body, sx_n, resp, sizeof(resp), &err);
            assert(err == -17);
            /* XATTR_REPLACE updates cleanly. */
            sx_hdr[1] = 2; /* LINUX_XATTR_REPLACE */
            memcpy(sx_body, sx_hdr, sizeof(sx_hdr));
            memcpy(sx_body + sizeof(sx_hdr) + 9, "world", 5);
            send_op(core, FUSE_SETXATTR, fe.nodeid, sx_body, sx_n, resp, sizeof(resp), &err);
            assert(err == 0);

            struct fuse_getxattr_in gxi = { .size = 0 };
            send_op_two(core, FUSE_GETXATTR, fe.nodeid, &gxi, sizeof(gxi), "user.tag", 9, resp, sizeof(resp), &err);
            assert(err == 0);
            struct fuse_getxattr_out gxo;
            memcpy(&gxo, resp + sizeof(struct fuse_out_header), sizeof(gxo));
            assert(gxo.size == 5);

            gxi.size = 16;
            n = send_op_two(core, FUSE_GETXATTR, fe.nodeid, &gxi, sizeof(gxi), "user.tag", 9, resp, sizeof(resp), &err);
            assert(err == 0 && n == sizeof(struct fuse_out_header) + 5);
            assert(memcmp(resp + sizeof(struct fuse_out_header), "world", 5) == 0);

            /* Missing user.* xattr returns -ENODATA (-61); security.* returns -EOPNOTSUPP (-95). */
            send_op_two(core, FUSE_GETXATTR, fe.nodeid, &gxi, sizeof(gxi), "user.missing", 13, resp, sizeof(resp), &err);
            assert(err == -61);
            send_op_two(core, FUSE_GETXATTR, fe.nodeid, &gxi, sizeof(gxi), "security.capability", 20, resp, sizeof(resp), &err);
            assert(err == -95);

            /* LISTXATTR returns only user.* entries (excludes com.apple.*). */
            gxi.size = 0;
            send_op(core, FUSE_LISTXATTR, fe.nodeid, &gxi, sizeof(gxi), resp, sizeof(resp), &err);
            assert(err == 0);
            memcpy(&gxo, resp + sizeof(struct fuse_out_header), sizeof(gxo));
            assert(gxo.size == 9); /* "user.tag\\0" */
            gxi.size = 64;
            n = send_op(core, FUSE_LISTXATTR, fe.nodeid, &gxi, sizeof(gxi), resp, sizeof(resp), &err);
            assert(err == 0 && n == sizeof(struct fuse_out_header) + 9);
            assert(memcmp(resp + sizeof(struct fuse_out_header), "user.tag", 9) == 0);

            send_op(core, FUSE_REMOVEXATTR, fe.nodeid, "user.tag", 9, resp, sizeof(resp), &err);
            assert(err == 0);
            send_op_two(core, FUSE_GETXATTR, fe.nodeid, &gxi, sizeof(gxi), "user.tag", 9, resp, sizeof(resp), &err);
            assert(err == -61);
        }

        /* 14d. chmod 000 dir -> chmod 755 dir succeeds, and open rmdir'd dir keeps GETATTR. */
        {
            struct fuse_mkdir_in md = { .mode = 0700 };
            send_op_two(core, FUSE_MKDIR, FUSE_ROOT_ID, &md, sizeof(md), "dir000", 7, resp, sizeof(resp), &err);
            assert(err == 0);
            struct fuse_entry_out d0;
            memcpy(&d0, resp + sizeof(struct fuse_out_header), sizeof(d0));

            struct fuse_setattr_in s0 = { .valid = FATTR_MODE, .mode = 0000 };
            send_op(core, FUSE_SETATTR, d0.nodeid, &s0, sizeof(s0), resp, sizeof(resp), &err);
            assert(err == 0);
            s0.mode = 0755;
            send_op(core, FUSE_SETATTR, d0.nodeid, &s0, sizeof(s0), resp, sizeof(resp), &err);
            assert(err == 0);

            /* Open dir000, rmdir it while open, then GETATTR still succeeds via open_dirs. */
            send_op(core, FUSE_OPENDIR, d0.nodeid, &oi, sizeof(oi), resp, sizeof(resp), &err);
            assert(err == 0);
            struct fuse_open_out d0_dh;
            memcpy(&d0_dh, resp + sizeof(struct fuse_out_header), sizeof(d0_dh));
            send_op(core, FUSE_RMDIR, FUSE_ROOT_ID, "dir000", 7, resp, sizeof(resp), &err);
            assert(err == 0);
            gin.getattr_flags = 0;
            send_op(core, FUSE_GETATTR, d0.nodeid, &gin, sizeof(gin), resp, sizeof(resp), &err);
            assert(err == 0);
            rel.fh = d0_dh.fh;
            send_op(core, FUSE_RELEASEDIR, d0.nodeid, &rel, sizeof(rel), resp, sizeof(resp), &err);
            assert(err == 0);
        }

        /* 14e. Subdirectory moved outside the shared folder becomes unreachable (-ESTALE),
         * including for already-open directory handles. */
        {
            struct fuse_mkdir_in md = { .mode = 0755 };
            send_op_two(core, FUSE_MKDIR, FUSE_ROOT_ID, &md, sizeof(md), "movable", 8, resp, sizeof(resp), &err);
            assert(err == 0);
            struct fuse_entry_out mv;
            memcpy(&mv, resp + sizeof(struct fuse_out_header), sizeof(mv));

            struct fuse_create_in cm = { .flags = 1U | (1U << 6) | (1U << 7), .mode = 0100600 };
            send_op_two(core, FUSE_CREATE, mv.nodeid, &cm, sizeof(cm), "inside", 7, resp, sizeof(resp), &err);
            assert(err == 0);
            struct fuse_open_out mo;
            memcpy(&mo, resp + sizeof(struct fuse_out_header) + sizeof(struct fuse_entry_out), sizeof(mo));
            rel.fh = mo.fh;
            send_op(core, FUSE_RELEASE, mv.nodeid, &rel, sizeof(rel), resp, sizeof(resp), &err);
            assert(err == 0);

            send_op(core, FUSE_OPENDIR, mv.nodeid, &oi, sizeof(oi), resp, sizeof(resp), &err);
            assert(err == 0);
            struct fuse_open_out mv_dh;
            memcpy(&mv_dh, resp + sizeof(struct fuse_out_header), sizeof(mv_dh));

            char src_mv[PATH_MAX], dst_mv[PATH_MAX];
            snprintf(src_mv, sizeof(src_mv), "%s/movable", share_dir);
            snprintf(dst_mv, sizeof(dst_mv), "%s.moved_outside", outside_file);
            assert(rename(src_mv, dst_mv) == 0);

            /* Cached dirfd and open directory handle must both reject with -ESTALE. */
            send_op(core, FUSE_LOOKUP, mv.nodeid, "inside", 7, resp, sizeof(resp), &err);
            assert(err == -116); /* -ESTALE */

            struct fuse_read_in rdi = { .fh = mv_dh.fh, .offset = 0, .size = 4096 };
            send_op(core, FUSE_READDIR, mv.nodeid, &rdi, sizeof(rdi), resp, sizeof(resp), &err);
            assert(err == -116);
            send_op(core, FUSE_READDIRPLUS, mv.nodeid, &rdi, sizeof(rdi), resp, sizeof(resp), &err);
            assert(err == -116);

            struct fuse_fsync_in fsi = { .fh = mv_dh.fh, .fsync_flags = 0 };
            send_op(core, FUSE_FSYNCDIR, mv.nodeid, &fsi, sizeof(fsi), resp, sizeof(resp), &err);
            assert(err == -116);

            gin.getattr_flags = 0;
            send_op(core, FUSE_GETATTR, mv.nodeid, &gin, sizeof(gin), resp, sizeof(resp), &err);
            assert(err == -116);

            struct fuse_getxattr_in gxi = { .size = 0 };
            send_op(core, FUSE_LISTXATTR, mv.nodeid, &gxi, sizeof(gxi), resp, sizeof(resp), &err);
            assert(err == -116);

            rel.fh = mv_dh.fh;
            send_op(core, FUSE_RELEASEDIR, mv.nodeid, &rel, sizeof(rel), resp, sizeof(resp), &err);
            assert(err == 0);

            char dst_in[PATH_MAX];
            snprintf(dst_in, sizeof(dst_in), "%s/inside", dst_mv);
            unlink(dst_in);
            rmdir(dst_mv);
        }

        /* 14g. Same-size host overwrite with restored mtime clears FOPEN_KEEP_CACHE. */
        {
            char hp[PATH_MAX];
            snprintf(hp, sizeof(hp), "%s/same_size_mtime", share_dir);
            int fd = open(hp, O_CREAT | O_TRUNC | O_WRONLY, 0644);
            assert(fd >= 0);
            assert(write(fd, "AAAA", 4) == 4);
            close(fd);

            struct stat st1;
            assert(stat(hp, &st1) == 0);

            send_op(core, FUSE_LOOKUP, FUSE_ROOT_ID, "same_size_mtime", 16, resp, sizeof(resp), &err);
            assert(err == 0);
            struct fuse_entry_out se;
            memcpy(&se, resp + sizeof(struct fuse_out_header), sizeof(se));

            struct fuse_open_in ro = { .flags = 0 };
            send_op(core, FUSE_OPEN, se.nodeid, &ro, sizeof(ro), resp, sizeof(resp), &err);
            assert(err == 0);
            struct fuse_open_out o1;
            memcpy(&o1, resp + sizeof(struct fuse_out_header), sizeof(o1));
            rel.fh = o1.fh;
            send_op(core, FUSE_RELEASE, se.nodeid, &rel, sizeof(rel), resp, sizeof(resp), &err);
            assert(err == 0);

            /* Unmodified reopen keeps FOPEN_KEEP_CACHE. */
            send_op(core, FUSE_OPEN, se.nodeid, &ro, sizeof(ro), resp, sizeof(resp), &err);
            assert(err == 0);
            struct fuse_open_out o2;
            memcpy(&o2, resp + sizeof(struct fuse_out_header), sizeof(o2));
            assert((o2.open_flags & FOPEN_KEEP_CACHE) != 0);
            rel.fh = o2.fh;
            send_op(core, FUSE_RELEASE, se.nodeid, &rel, sizeof(rel), resp, sizeof(resp), &err);
            assert(err == 0);

            /* Host overwrites same size and restores exact original mtime. */
            fd = open(hp, O_WRONLY);
            assert(fd >= 0);
            assert(pwrite(fd, "BBBB", 4, 0) == 4);
            close(fd);
            struct timespec ts[2];
#ifdef __APPLE__
            ts[0] = st1.st_atimespec;
            ts[1] = st1.st_mtimespec;
#else
            ts[0] = st1.st_atim;
            ts[1] = st1.st_mtim;
#endif
            assert(utimensat(AT_FDCWD, hp, ts, 0) == 0);

            /* Next OPEN must omit FOPEN_KEEP_CACHE because ctime advanced. */
            send_op(core, FUSE_OPEN, se.nodeid, &ro, sizeof(ro), resp, sizeof(resp), &err);
            assert(err == 0);
            struct fuse_open_out o3;
            memcpy(&o3, resp + sizeof(struct fuse_out_header), sizeof(o3));
            assert((o3.open_flags & FOPEN_KEEP_CACHE) == 0);
            rel.fh = o3.fh;
            send_op(core, FUSE_RELEASE, se.nodeid, &rel, sizeof(rel), resp, sizeof(resp), &err);
            assert(err == 0);
        }

        /* 14f. Repeated case-variant lookups stay bounded and succeed cleanly. */
        {
            struct fuse_create_in cc = { .flags = 1U | (1U << 6) | (1U << 7), .mode = 0100600 };
            send_op_two(core, FUSE_CREATE, FUSE_ROOT_ID, &cc, sizeof(cc), "casefile", 9, resp, sizeof(resp), &err);
            assert(err == 0);
            struct fuse_entry_out ce;
            struct fuse_open_out co;
            memcpy(&ce, resp + sizeof(struct fuse_out_header), sizeof(ce));
            memcpy(&co, resp + sizeof(struct fuse_out_header) + sizeof(ce), sizeof(co));
            struct fuse_write_in cw = { .fh = co.fh, .offset = 0, .size = 4 };
            send_op_two(core, FUSE_WRITE, ce.nodeid, &cw, sizeof(cw), "data", 4, resp, sizeof(resp), &err);
            assert(err == 0);
            rel.fh = co.fh;
            send_op(core, FUSE_RELEASE, ce.nodeid, &rel, sizeof(rel), resp, sizeof(resp), &err);
            assert(err == 0);

            /* SYNCFS flushes previously-closed dirty file too. */
            send_op(core, FUSE_SYNCFS, FUSE_ROOT_ID, NULL, 0, resp, sizeof(resp), &err);
            assert(err == 0);

            for (int mask = 0; mask < 100; mask++) {
                char variant[9] = "casefile";
                for (int bit = 0; bit < 8; bit++) {
                    if (mask & (1 << bit)) {
                        variant[bit] = (char)(variant[bit] - 'a' + 'A');
                    }
                }
                send_op(core, FUSE_LOOKUP, FUSE_ROOT_ID, variant, 9, resp, sizeof(resp), &err);
                if (mask == 0) {
                    assert(err == 0);
                }
            }
        }
    }

    /* 15. FUSE_DESTROY drains cleanly under genuine concurrent lookup traffic. */
    {
        _Atomic int stop = 0;
        pthread_t hammers[4];
        DestroyHammerArgs hargs = { .core = core, .stop = &stop };
        for (int i = 0; i < 4; i++) {
            assert(pthread_create(&hammers[i], NULL, destroy_hammer_worker, &hargs) == 0);
        }
        for (int i = 0; i < 20; i++) {
            send_op(core, FUSE_DESTROY, 0, NULL, 0, resp, sizeof(resp), &err);
            assert(err == 0);
        }
        atomic_store(&stop, 1);
        for (int i = 0; i < 4; i++) {
            assert(pthread_join(hammers[i], NULL) == 0);
        }
        send_op(core, FUSE_GETATTR, FUSE_ROOT_ID, &gin, sizeof(gin), resp, sizeof(resp), &err);
        assert(err == 0);
    }

    virtio_fs_local_core_free(core);
    return 0;
}
'''


C_SYNCFS_HOOK_HARNESS = r'''
#include <assert.h>
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <pthread.h>
#include <stdarg.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mount.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <sys/types.h>
#include <sys/xattr.h>
#include <unistd.h>

static _Atomic uint64_t g_watch_ino = 0;
static _Atomic int g_fsync_hits = 0;
static _Atomic int g_inject_open_eio = 0;
static char g_inject_name[64] = {0};

static int test_hook_fsync(int fd)
{
    struct stat st;
    uint64_t watch = atomic_load(&g_watch_ino);
    if (watch != 0 && fstat(fd, &st) == 0 && (uint64_t)st.st_ino == watch) {
        atomic_fetch_add(&g_fsync_hits, 1);
    }
    return fsync(fd);
}

static int test_hook_openat(int dirfd, const char *path, int flags, ...)
{
    mode_t mode = 0;
    if (flags & O_CREAT) {
        va_list ap;
        va_start(ap, flags);
        mode = (mode_t)va_arg(ap, int);
        va_end(ap);
    }
    if (atomic_load(&g_inject_open_eio) && path && g_inject_name[0] &&
        strcmp(path, g_inject_name) == 0) {
        errno = EIO;
        return -1;
    }
    if (flags & O_CREAT) {
        return openat(dirfd, path, flags, mode);
    }
    return openat(dirfd, path, flags);
}

#define fsync test_hook_fsync
#define openat test_hook_openat
#include "hw/virtio/virtio-fs-local-core.c"
#undef fsync
#undef openat

static _Atomic uint64_t g_unique = 1;

static size_t send_op(VirtIOFSLocalCore *core, uint32_t opcode, uint64_t nodeid,
                      const void *req_body, size_t req_len,
                      void *resp_buf, size_t resp_cap, int32_t *err_out)
{
    struct fuse_in_header hdr = {
        .len = (uint32_t)(sizeof(hdr) + req_len),
        .opcode = opcode,
        .unique = atomic_fetch_add(&g_unique, 1),
        .nodeid = nodeid,
        .uid = 1000,
        .gid = 1000,
        .pid = 42,
    };
    struct iovec in_iov[2] = {
        { .iov_base = &hdr, .iov_len = sizeof(hdr) },
        { .iov_base = (void *)req_body, .iov_len = req_len },
    };
    struct iovec out_iov[1] = {
        { .iov_base = resp_buf, .iov_len = resp_cap },
    };
    size_t n = virtio_fs_local_core_handle(core, in_iov, req_len ? 2 : 1,
                                           out_iov, resp_cap ? 1 : 0);
    if (err_out) {
        if (n >= sizeof(struct fuse_out_header)) {
            struct fuse_out_header oh;
            memcpy(&oh, resp_buf, sizeof(oh));
            assert(oh.unique == hdr.unique);
            *err_out = oh.error;
        } else {
            *err_out = 0;
        }
    }
    return n;
}

static size_t send_op_two(VirtIOFSLocalCore *core, uint32_t opcode,
                          uint64_t nodeid,
                          const void *a, size_t alen,
                          const void *b, size_t blen,
                          void *resp_buf, size_t resp_cap, int32_t *err_out)
{
    struct fuse_in_header hdr = {
        .len = (uint32_t)(sizeof(hdr) + alen + blen),
        .opcode = opcode,
        .unique = atomic_fetch_add(&g_unique, 1),
        .nodeid = nodeid,
    };
    struct iovec in_iov[3] = {
        { .iov_base = &hdr, .iov_len = sizeof(hdr) },
        { .iov_base = (void *)a, .iov_len = alen },
        { .iov_base = (void *)b, .iov_len = blen },
    };
    struct iovec out_iov[1] = {
        { .iov_base = resp_buf, .iov_len = resp_cap },
    };
    size_t n = virtio_fs_local_core_handle(core, in_iov, 3, out_iov, 1);
    assert(n >= sizeof(struct fuse_out_header));
    struct fuse_out_header oh;
    memcpy(&oh, resp_buf, sizeof(oh));
    assert(oh.unique == hdr.unique);
    *err_out = oh.error;
    return n;
}

int main(int argc, char **argv)
{
    assert(argc == 2);
    const char *share_dir = argv[1];
    VirtIOFSLocalConfig cfg = {
        .root_path = share_dir,
        .cache_timeout_ms = 1000,
        .writeback = false,
        .guest_owner_uid = 1000,
        .guest_owner_gid = 1000,
    };
    int init_err = 0;
    VirtIOFSLocalCore *core = virtio_fs_local_core_new(&cfg, &init_err);
    assert(core && init_err == 0);

    uint8_t resp[4096];
    int32_t err = 0;
    struct fuse_init_in init_in = { .major = 7, .minor = 39, .max_readahead = 131072, .flags = FUSE_ATOMIC_O_TRUNC };
    send_op(core, FUSE_INIT, 0, &init_in, sizeof(init_in), resp, sizeof(resp), &err);
    assert(err == 0);

    /* 1. Write + RELEASE + FORGET -> SYNCFS still fsyncs the file once. */
    {
        struct fuse_create_in ci = { .flags = 2U | (1U << 6) | (1U << 7), .mode = 0100644 };
        send_op_two(core, FUSE_CREATE, FUSE_ROOT_ID, &ci, sizeof(ci), "forgotten.txt", 14, resp, sizeof(resp), &err);
        assert(err == 0);
        struct fuse_entry_out fe;
        struct fuse_open_out fo;
        memcpy(&fe, resp + sizeof(struct fuse_out_header), sizeof(fe));
        memcpy(&fo, resp + sizeof(struct fuse_out_header) + sizeof(fe), sizeof(fo));

        struct fuse_write_in wi = { .fh = fo.fh, .offset = 0, .size = 5 };
        send_op_two(core, FUSE_WRITE, fe.nodeid, &wi, sizeof(wi), "hello", 5, resp, sizeof(resp), &err);
        assert(err == 0);

        struct fuse_release_in ri = { .fh = fo.fh };
        send_op(core, FUSE_RELEASE, fe.nodeid, &ri, sizeof(ri), resp, sizeof(resp), &err);
        assert(err == 0);
        drain_deferred_closes(core);

        struct fuse_forget_in fi = { .nlookup = 1 };
        send_op(core, FUSE_FORGET, fe.nodeid, &fi, sizeof(fi), NULL, 0, NULL);

        atomic_store(&g_watch_ino, fe.attr.ino);
        atomic_store(&g_fsync_hits, 0);
        send_op(core, FUSE_SYNCFS, FUSE_ROOT_ID, NULL, 0, resp, sizeof(resp), &err);
        assert(err == 0);
        assert(atomic_load(&g_fsync_hits) == 1);
    }

    /* 2. EIO on reopen returns -EIO and keeps the dirty entry for retry. */
    {
        struct fuse_create_in ci = { .flags = 2U | (1U << 6) | (1U << 7), .mode = 0100644 };
        send_op_two(core, FUSE_CREATE, FUSE_ROOT_ID, &ci, sizeof(ci), "retry_eio.txt", 14, resp, sizeof(resp), &err);
        assert(err == 0);
        struct fuse_entry_out fe;
        struct fuse_open_out fo;
        memcpy(&fe, resp + sizeof(struct fuse_out_header), sizeof(fe));
        memcpy(&fo, resp + sizeof(struct fuse_out_header) + sizeof(fe), sizeof(fo));

        struct fuse_write_in wi = { .fh = fo.fh, .offset = 0, .size = 4 };
        send_op_two(core, FUSE_WRITE, fe.nodeid, &wi, sizeof(wi), "sync", 4, resp, sizeof(resp), &err);
        assert(err == 0);

        struct fuse_release_in ri = { .fh = fo.fh };
        send_op(core, FUSE_RELEASE, fe.nodeid, &ri, sizeof(ri), resp, sizeof(resp), &err);
        assert(err == 0);
        drain_deferred_closes(core);

        struct fuse_forget_in fi = { .nlookup = 1 };
        send_op(core, FUSE_FORGET, fe.nodeid, &fi, sizeof(fi), NULL, 0, NULL);

        snprintf(g_inject_name, sizeof(g_inject_name), "retry_eio.txt");
        atomic_store(&g_watch_ino, fe.attr.ino);
        atomic_store(&g_fsync_hits, 0);
        atomic_store(&g_inject_open_eio, 1);

        send_op(core, FUSE_SYNCFS, FUSE_ROOT_ID, NULL, 0, resp, sizeof(resp), &err);
        assert(err == -5); /* -EIO */
        assert(atomic_load(&g_fsync_hits) == 0);

        atomic_store(&g_inject_open_eio, 0);
        send_op(core, FUSE_SYNCFS, FUSE_ROOT_ID, NULL, 0, resp, sizeof(resp), &err);
        assert(err == 0);
        assert(atomic_load(&g_fsync_hits) == 1);
    }

    /* 3. Truncate-only, attribute-only, and O_RDONLY|O_TRUNC changes mark dirty for SYNCFS. */
    {
        char p[PATH_MAX];
        snprintf(p, sizeof(p), "%s/meta_dirty.txt", share_dir);
        int fd = open(p, O_CREAT | O_TRUNC | O_WRONLY, 0644);
        assert(fd >= 0);
        assert(write(fd, "0123456789", 10) == 10);
        close(fd);

        send_op(core, FUSE_LOOKUP, FUSE_ROOT_ID, "meta_dirty.txt", 15, resp, sizeof(resp), &err);
        assert(err == 0);
        struct fuse_entry_out fe;
        memcpy(&fe, resp + sizeof(struct fuse_out_header), sizeof(fe));
        atomic_store(&g_watch_ino, fe.attr.ino);

        /* 3a. SETATTR truncate-only (FATTR_SIZE) -> SYNCFS fsyncs once. */
        struct fuse_setattr_in si = { .valid = FATTR_SIZE, .size = 4 };
        send_op(core, FUSE_SETATTR, fe.nodeid, &si, sizeof(si), resp, sizeof(resp), &err);
        assert(err == 0);
        atomic_store(&g_fsync_hits, 0);
        send_op(core, FUSE_SYNCFS, FUSE_ROOT_ID, NULL, 0, resp, sizeof(resp), &err);
        assert(err == 0);
        assert(atomic_load(&g_fsync_hits) == 1);

        /* 3b. SETATTR attribute-only (FATTR_MODE) -> SYNCFS fsyncs once. */
        struct fuse_setattr_in sm = { .valid = FATTR_MODE, .mode = 0640 };
        send_op(core, FUSE_SETATTR, fe.nodeid, &sm, sizeof(sm), resp, sizeof(resp), &err);
        assert(err == 0);
        atomic_store(&g_fsync_hits, 0);
        send_op(core, FUSE_SYNCFS, FUSE_ROOT_ID, NULL, 0, resp, sizeof(resp), &err);
        assert(err == 0);
        assert(atomic_load(&g_fsync_hits) == 1);

        si.size = 2;
        send_op(core, FUSE_SETATTR, fe.nodeid, &si, sizeof(si), resp, sizeof(resp), &err);
        assert(err == 0);
        for (int i = 1; i < VIRTIO_FS_MAX_ALIASES_PER_INODE; i++) {
            char alias[32];
            snprintf(alias, sizeof(alias), "alias-%d", i);
            assert(linkat(core->root_fd, "meta_dirty.txt", core->root_fd, alias, 0) == 0);
            send_op(core, FUSE_LOOKUP, FUSE_ROOT_ID, alias, strlen(alias) + 1, resp, sizeof(resp), &err);
            assert(err == 0);
            assert(unlinkat(core->root_fd, alias, 0) == 0);
        }
        atomic_store(&g_fsync_hits, 0);
        send_op(core, FUSE_SYNCFS, FUSE_ROOT_ID, NULL, 0, resp, sizeof(resp), &err);
        assert(err == 0);
        assert(atomic_load(&g_fsync_hits) == 1);
        struct fuse_forget_in aliases = { .nlookup = VIRTIO_FS_MAX_ALIASES_PER_INODE - 1 };
        send_op(core, FUSE_FORGET, fe.nodeid, &aliases, sizeof(aliases), NULL, 0, NULL);

        /* 3c. OPEN(O_RDONLY | O_TRUNC) + RELEASE + FORGET -> SYNCFS fsyncs once. */
        struct fuse_open_in oi = { .flags = 0U | (1U << 9) };
        send_op(core, FUSE_OPEN, fe.nodeid, &oi, sizeof(oi), resp, sizeof(resp), &err);
        assert(err == 0);
        struct fuse_open_out oo;
        memcpy(&oo, resp + sizeof(struct fuse_out_header), sizeof(oo));
        struct fuse_release_in ri = { .fh = oo.fh };
        send_op(core, FUSE_RELEASE, fe.nodeid, &ri, sizeof(ri), resp, sizeof(resp), &err);
        assert(err == 0);
        drain_deferred_closes(core);
        struct fuse_forget_in fi = { .nlookup = 1 };
        send_op(core, FUSE_FORGET, fe.nodeid, &fi, sizeof(fi), NULL, 0, NULL);

        atomic_store(&g_fsync_hits, 0);
        send_op(core, FUSE_SYNCFS, FUSE_ROOT_ID, NULL, 0, resp, sizeof(resp), &err);
        assert(err == 0);
        assert(atomic_load(&g_fsync_hits) == 1);
    }

    virtio_fs_local_core_free(core);
    return 0;
}
'''


class VirtIOFSLocalTests(unittest.TestCase):
    def test_pinned_patch(self):
        builder = BUILDER.read_text()
        digest = re.search(r"^virtio_fs_patch_sha256=([a-f0-9]{64})$", builder, re.M)
        self.assertIsNotNone(digest, "virtio_fs_patch_sha256 missing in build-qemu-gpu-runtime.sh")
        self.assertEqual(hashlib.sha256(PATCH.read_bytes()).hexdigest(), digest[1])
        self.assertIn('"$virtio_fs_patch" "$virtio_fs_patch_sha256"', builder)
        self.assertIn('patch -d "$source_dir" -p1 -f -i "$virtio_fs_patch"', builder)

    def test_core_protocol_security_and_concurrency(self):
        with tempfile.TemporaryDirectory() as directory:
            work = Path(directory)
            (work / "include/hw/virtio").mkdir(parents=True)
            (work / "hw/virtio").mkdir(parents=True)
            (work / "include/hw/virtio/virtio-fs-local-core.h").write_text(
                added_file("include/hw/virtio/virtio-fs-local-core.h")
            )
            (work / "hw/virtio/virtio-fs-local-core.c").write_text(
                added_file("hw/virtio/virtio-fs-local-core.c")
            )
            (work / "test.c").write_text(C_TEST_HARNESS)

            share = work / "share"
            share.mkdir()
            outside = work / "secret.txt"
            outside.write_text("host-secret-outside-share")

            binary = work / "test-virtio-fs-local"
            subprocess.run(
                [
                    "cc",
                    "-std=gnu11",
                    "-O2",
                    "-mmacosx-version-min=15.0",
                    "-Werror=unguarded-availability-new",
                    "-Wall",
                    "-Wextra",
                    "-Werror",
                    "-pthread",
                    "-DVIRTIO_FS_LOCAL_STANDALONE",
                    "-I",
                    str(work / "include"),
                    str(work / "hw/virtio/virtio-fs-local-core.c"),
                    str(work / "test.c"),
                    "-o",
                    str(binary),
                ],
                check=True,
            )
            subprocess.run([str(binary), str(share), str(outside)], check=True, timeout=30)

    def test_syncfs_durability_and_error_retry(self):
        with tempfile.TemporaryDirectory() as directory:
            work = Path(directory)
            (work / "include/hw/virtio").mkdir(parents=True)
            (work / "hw/virtio").mkdir(parents=True)
            (work / "include/hw/virtio/virtio-fs-local-core.h").write_text(
                added_file("include/hw/virtio/virtio-fs-local-core.h")
            )
            (work / "hw/virtio/virtio-fs-local-core.c").write_text(
                added_file("hw/virtio/virtio-fs-local-core.c")
            )
            (work / "test-syncfs.c").write_text(C_SYNCFS_HOOK_HARNESS)

            share = work / "share"
            share.mkdir()

            binary = work / "test-virtio-fs-syncfs"
            subprocess.run(
                [
                    "cc",
                    "-std=gnu11",
                    "-O2",
                    "-mmacosx-version-min=15.0",
                    "-Werror=unguarded-availability-new",
                    "-Wall",
                    "-Wextra",
                    "-Werror",
                    "-pthread",
                    "-DVIRTIO_FS_LOCAL_STANDALONE",
                    "-I",
                    str(work),
                    "-I",
                    str(work / "include"),
                    str(work / "test-syncfs.c"),
                    "-o",
                    str(binary),
                ],
                check=True,
            )
            subprocess.run([str(binary), str(share)], check=True, timeout=30)


if __name__ == "__main__":
    unittest.main()
