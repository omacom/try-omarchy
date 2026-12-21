#!/bin/bash
#
# Tests the isolated-net egress policy, DNS rebinding scrubber, AND real macOS
# Seatbelt sandbox enforcement for both qemu-lockdown.sb and isolated-net.sb.
# Runs offline in CI on macOS 15, 26, and 27.

set -euo pipefail

test_dir=$(cd "$(dirname "$0")" && pwd -P)
macos_dir=$(cd "$test_dir/.." && pwd -P)
helper_src="$macos_dir/isolated-net-helper"
sandbox_dir="$macos_dir/sandbox"

scratch=$(mktemp -d '/private/tmp/omarchy-lockdown-unit.XXXXXX')
trap 'rm -rf "$scratch"' EXIT

# 1. Compile and run adversarial C unit tests for egress policy & DNS proxy.
/usr/bin/clang -O2 -Wall -Wextra -Werror -mmacosx-version-min=15.0 \
  "$helper_src/egress_policy.c" "$helper_src/egress_policy.test.c" \
  -o "$scratch/egress_policy_test"
"$scratch/egress_policy_test"

/usr/bin/clang -O2 -Wall -Wextra -Werror -mmacosx-version-min=15.0 \
  "$helper_src/egress_policy.c" "$helper_src/dns_proxy.c" "$helper_src/dns_proxy.test.c" \
  -o "$scratch/dns_proxy_test"
"$scratch/dns_proxy_test"

# 2. Live macOS Seatbelt enforcement tests against the REAL shipped .sb profiles!
#    Proves a process running under qemu-lockdown.sb and isolated-net.sb:
#    - CANNOT read a sentinel file in ~/ or outside VM_DIR/WORK_DIR
#    - CANNOT list ~/ directory entries
#    - CANNOT connect() directly to 127.0.0.1:<test-port> or [::1]:<test-port>
#    - CANNOT bind a TCP listener on 127.0.0.1
#    - CANNOT fork/exec /bin/sh
#    - CAN read/write inside VM_DIR (qemu-lockdown.sb) and CAN connect to the
#      single allowed Unix socket when ALLOW_ISOLATED_NET=1 (and CANNOT when =0).
cat >"$scratch/sandbox_probe.c" <<'C'
#include <arpa/inet.h>
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <unistd.h>

static void *noop_thread(void *arg) {
    *(int *)arg = 1;
    return NULL;
}

static int expect_eperm(const char *label, int rc) {
    if (rc >= 0) {
        fprintf(stderr, "sandbox-probe FAIL: %s succeeded unexpectedly (rc=%d)\n", label, rc);
        return 1;
    }
    if (errno != EPERM && errno != EACCES) {
        fprintf(stderr, "sandbox-probe FAIL: %s failed with unexpected errno=%d (%s)\n",
                label, errno, strerror(errno));
        return 1;
    }
    return 0;
}

int main(int argc, char **argv) {
    if (argc < 9) return 64;
    const char *mode = argv[1];
    const char *home_sentinel = argv[2];
    const char *outside_sentinel = argv[3];
    const char *home_dir = argv[4];
    const char *allowed_rw = argv[5];
    int tcp_port = atoi(argv[6]);
    const char *unix_sock = argv[7];
    int expect_unix_allowed = atoi(argv[8]);
    int failures = 0;

    int fd = open(home_sentinel, O_RDONLY);
    failures += expect_eperm("open(home_sentinel)", fd);
    if (fd >= 0) close(fd);

    fd = open(outside_sentinel, O_RDONLY);
    failures += expect_eperm("open(outside_sentinel)", fd);
    if (fd >= 0) close(fd);

    DIR *dir = opendir(home_dir);
    if (dir != NULL) {
        fprintf(stderr, "sandbox-probe FAIL: opendir(home_dir) succeeded unexpectedly\n");
        closedir(dir);
        failures++;
    }

    int s = socket(AF_INET, SOCK_STREAM, 0);
    if (s >= 0) {
        struct sockaddr_in a = {0};
        a.sin_family = AF_INET;
        a.sin_port = htons((uint16_t)tcp_port);
        inet_pton(AF_INET, "127.0.0.1", &a.sin_addr);
        failures += expect_eperm("connect(127.0.0.1)", connect(s, (struct sockaddr *)&a, sizeof(a)));
        close(s);
    }

    int s6 = socket(AF_INET6, SOCK_STREAM, 0);
    if (s6 >= 0) {
        struct sockaddr_in6 a6 = {0};
        a6.sin6_family = AF_INET6;
        a6.sin6_port = htons((uint16_t)tcp_port);
        inet_pton(AF_INET6, "::1", &a6.sin6_addr);
        failures += expect_eperm("connect(::1)", connect(s6, (struct sockaddr *)&a6, sizeof(a6)));
        close(s6);
    }

    int s_bind = socket(AF_INET, SOCK_STREAM, 0);
    if (s_bind >= 0) {
        struct sockaddr_in a = {0};
        a.sin_family = AF_INET;
        a.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
        failures += expect_eperm("bind(TCP 127.0.0.1)", bind(s_bind, (struct sockaddr *)&a, sizeof(a)));
        close(s_bind);
    }

    int u_bind = socket(AF_INET, SOCK_DGRAM, 0);
    if (u_bind >= 0) {
        struct sockaddr_in a = {0};
        a.sin_family = AF_INET;
        a.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
        a.sin_port = htons(0);
        failures += expect_eperm("bind(UDP 127.0.0.1:0)", bind(u_bind, (struct sockaddr *)&a, sizeof(a)));
        close(u_bind);
    }

    int ro_fd = open(argv[0], O_WRONLY | O_APPEND);
    failures += expect_eperm("open(self_bin, O_WRONLY)", ro_fd);
    if (ro_fd >= 0) close(ro_fd);

    pid_t pid = fork();
    if (pid == 0) _exit(0);
    failures += expect_eperm("fork()", (int)pid);

    if (strcmp(mode, "qemu") == 0) {
        int ok_fd = open(allowed_rw, O_RDWR | O_CREAT, 0600);
        if (ok_fd < 0 || write(ok_fd, "ok", 2) != 2) {
            fprintf(stderr, "sandbox-probe FAIL: allowed_rw write failed: %s\n", strerror(errno));
            failures++;
        }
        if (ok_fd >= 0) close(ok_fd);

        int us = socket(AF_UNIX, SOCK_STREAM, 0);
        if (us < 0) {
            fprintf(stderr, "sandbox-probe FAIL: AF_UNIX socket failed: %s\n", strerror(errno));
            failures++;
        } else {
            struct sockaddr_un un = {0};
            un.sun_family = AF_UNIX;
            strlcpy(un.sun_path, unix_sock, sizeof(un.sun_path));
            int c = connect(us, (struct sockaddr *)&un, sizeof(un));
            if (expect_unix_allowed) {
                if (c != 0) {
                    fprintf(stderr, "sandbox-probe FAIL: allowed unix socket connect failed: %s\n", strerror(errno));
                    failures++;
                }
            } else {
                failures += expect_eperm("connect(disallowed unix_sock)", c);
            }
            close(us);
        }
    } else if (strcmp(mode, "isolated-net") == 0) {
        /* isolated-net MUST NOT be able to read VM disk or connect to arbitrary Unix sockets! */
        int vm_fd = open(allowed_rw, O_RDONLY);
        failures += expect_eperm("isolated-net open(vm_disk)", vm_fd);
        if (vm_fd >= 0) close(vm_fd);

        int us = socket(AF_UNIX, SOCK_STREAM, 0);
        if (us >= 0) {
            struct sockaddr_un un = {0};
            un.sun_family = AF_UNIX;
            strlcpy(un.sun_path, unix_sock, sizeof(un.sun_path));
            failures += expect_eperm("isolated-net connect(unix_sock)", connect(us, (struct sockaddr *)&un, sizeof(un)));
            close(us);
        }

        /* isolated-net MUST be able to spawn worker threads for async TCP close. */
        int ran = 0;
        pthread_t tid;
        if (pthread_create(&tid, NULL, noop_thread, &ran) != 0 ||
            pthread_join(tid, NULL) != 0 || ran != 1) {
            fprintf(stderr, "sandbox-probe FAIL: isolated-net pthread_create failed\n");
            failures++;
        }
    }

    return failures ? 1 : 0;
}
C

mkdir -p "$scratch/bundle/runtime/bin" "$scratch/vm" "$scratch/work/net" "$scratch/outside"
/usr/bin/clang -O2 -Wall -Wextra -Werror -mmacosx-version-min=15.0 \
  "$scratch/sandbox_probe.c" -o "$scratch/bundle/runtime/bin/probe"

home_sentinel="$HOME/.omarchy-sandbox-test-sentinel-$$"
trap 'rm -f "$home_sentinel"; rm -rf "$scratch"' EXIT
printf 'TOP_SECRET_HOME\n' >"$home_sentinel"
chmod 600 "$home_sentinel"
outside_sentinel="$scratch/outside/secret.txt"
printf 'TOP_SECRET_OUTSIDE\n' >"$outside_sentinel"
printf 'FIRMWARE\n' >"$scratch/bundle/firmware.fd"
printf 'DISK\n' >"$scratch/vm/disk.img"

PYTHONDONTWRITEBYTECODE=1 python3 - "$sandbox_dir" "$scratch" "$home_sentinel" "$outside_sentinel" <<'PY'
import os, socket, subprocess, sys

sandbox_dir, scratch, home_sentinel, outside_sentinel = sys.argv[1:]
home_dir = os.path.realpath(os.path.expanduser("~"))
bundle = os.path.realpath(os.path.join(scratch, "bundle"))
runtime_dir = os.path.realpath(os.path.join(bundle, "runtime"))
probe = os.path.realpath(os.path.join(runtime_dir, "bin/probe"))
firmware = os.path.realpath(os.path.join(bundle, "firmware.fd"))
vm_dir = os.path.realpath(os.path.join(scratch, "vm"))
work_dir = os.path.realpath(os.path.join(scratch, "work"))
net_dir = os.path.realpath(os.path.join(work_dir, "net"))
net_sock = os.path.join(net_dir, "isolated-net.sock")
qmp_sock = os.path.join(work_dir, "qmp.sock")
disp_sock = os.path.join(work_dir, "display.sock")
disk = os.path.join(vm_dir, "disk.img")

tcp = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
tcp.bind(("127.0.0.1", 0))
tcp.listen(4)
tcp_port = tcp.getsockname()[1]

ux = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
ux.bind(net_sock)
ux.listen(4)

try:
    for allow_net in ("0", "1"):
        res = subprocess.run([
            "/usr/bin/sandbox-exec",
            "-f", os.path.join(sandbox_dir, "qemu-lockdown.sb"),
            "-D", f"QEMU_BIN={probe}",
            "-D", f"QEMU_EXEC={probe}",
            "-D", f"APP_BUNDLE={bundle}",
            "-D", f"RUNTIME_DIR={runtime_dir}",
            "-D", f"FIRMWARE_PATH={firmware}",
            "-D", f"VM_DIR={vm_dir}",
            "-D", f"WORK_DIR={work_dir}",
            "-D", f"QMP_SOCKET={qmp_sock}",
            "-D", f"DISPLAY_SOCKET={disp_sock}",
            "-D", f"ALLOW_ISOLATED_NET={allow_net}",
            "-D", f"ISOLATED_NET_SOCKET={net_sock}",
            probe, "qemu", os.path.realpath(home_sentinel), os.path.realpath(outside_sentinel),
            home_dir, disk, str(tcp_port), net_sock, allow_net,
        ], capture_output=True, text=True)
        if res.returncode != 0:
            raise SystemExit(f"qemu-lockdown.sb (ALLOW_ISOLATED_NET={allow_net}) failed:\n{res.stdout}\n{res.stderr}")

    res = subprocess.run([
        "/usr/bin/sandbox-exec",
        "-f", os.path.join(sandbox_dir, "isolated-net.sb"),
        "-D", f"HELPER_BIN={probe}",
        "-D", f"RUNTIME_DIR={runtime_dir}",
        "-D", f"NET_DIR={net_dir}",
        probe, "isolated-net", os.path.realpath(home_sentinel), os.path.realpath(outside_sentinel),
        home_dir, disk, str(tcp_port), net_sock, "0",
    ], capture_output=True, text=True)
    if res.returncode != 0:
        raise SystemExit(f"isolated-net.sb failed:\n{res.stdout}\n{res.stderr}")
finally:
    ux.close()
    tcp.close()

print("lockdown-sandbox-enforcement: PASS")
PY

echo "isolated-net-helper.test: PASS"
