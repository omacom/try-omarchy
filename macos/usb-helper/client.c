#define USB_SAFETY_NO_FRAMEWORKS 1
#include <dispatch/dispatch.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <poll.h>
#include <signal.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <time.h>
#include <unistd.h>
#include <xpc/xpc.h>

#ifndef USB_SERVICE_NAME
#define USB_SERVICE_NAME "dev.tryomarchy.usb"
#endif
#include "usb-safety.h"

static int64_t monotonic_ms(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (int64_t)ts.tv_sec * 1000 + ts.tv_nsec / 1000000;
}

static volatile sig_atomic_t g_stop = 0;
static int g_wake_pipe[2] = {-1, -1};

static void signal_wake(void) {
    if (g_wake_pipe[1] >= 0) {
        uint8_t byte = 1;
        (void)write(g_wake_pipe[1], &byte, 1);
    }
}

static void handle_stop(int sig) {
    (void)sig;
    g_stop = 1;
    signal_wake();
}

static int connect_qemu_socket(const char *path, pid_t expected_qemu_pid) {
    if (!path || strlen(path) >= sizeof(((struct sockaddr_un *)0)->sun_path)) return -1;
    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) return -1;
    fcntl(fd, F_SETFD, FD_CLOEXEC);
    struct sockaddr_un addr;
    memset(&addr, 0, sizeof(addr));
    addr.sun_family = AF_UNIX;
    strncpy(addr.sun_path, path, sizeof(addr.sun_path) - 1);
    if (connect(fd, (struct sockaddr *)&addr, sizeof(addr)) != 0) {
        close(fd);
        return -1;
    }
    pid_t peer_pid = 0;
    socklen_t len = sizeof(peer_pid);
    if (getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &peer_pid, &len) != 0 || peer_pid != expected_qemu_pid) {
        close(fd);
        return -1;
    }
    return fd;
}

static int run_check(const char *resources_arg) {
    xpc_connection_t connection = xpc_connection_create_mach_service(
        USB_SERVICE_NAME, NULL, XPC_CONNECTION_MACH_SERVICE_PRIVILEGED);
    xpc_connection_set_event_handler(connection, ^(xpc_object_t event) { (void)event; });
    xpc_connection_resume(connection);
    xpc_object_t request = xpc_dictionary_create(NULL, NULL, 0);
    xpc_dictionary_set_string(request, "operation", "ping");
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    __block int result = 1;
    xpc_connection_send_message_with_reply(connection, request, dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^(xpc_object_t reply) {
        if (xpc_get_type(reply) == XPC_TYPE_DICTIONARY && xpc_connection_get_euid(connection) == 0) {
            const char *error = xpc_dictionary_get_string(reply, "error");
            if (error) {
                fprintf(stderr, "%s\n", error);
            } else {
                const char *location = xpc_dictionary_get_string(reply, "resources");
                char actual[PATH_MAX], expected[PATH_MAX];
                if (location && realpath(location, actual) && realpath(resources_arg, expected) &&
                    !strcmp(actual, expected) &&
                    usb_matches_payload(expected, "omarchy-usb-server", xpc_dictionary_get_string(reply, "server_sha256"))) {
                    result = 0;
                } else {
                    fprintf(stderr, "The approved USB helper belongs to another app copy or an older build. Use Set Up / Repair USB Helper from this app.\n");
                }
            }
        } else {
            fprintf(stderr, "USB helper is unavailable or this app build is not authorized. Use Set Up USB Helper in the launcher.\n");
        }
        dispatch_semaphore_signal(done);
    });
    xpc_release(request);
    if (dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC)) != 0) {
        fprintf(stderr, "USB helper did not respond.\n");
        xpc_connection_cancel(connection);
        xpc_release(connection);
        return 1;
    }
    xpc_connection_cancel(connection);
    xpc_release(connection);
    return result;
}

int main(int argc, char **argv) {
    if (argc == 3 && strcmp(argv[1], "check") == 0) {
        return run_check(argv[2]);
    }
    if (argc == 2 && (strcmp(argv[1], "ping") == 0 || strcmp(argv[1], "reserve-removal") == 0)) {
        bool reserve_removal = strcmp(argv[1], "reserve-removal") == 0;
        xpc_connection_t connection = xpc_connection_create_mach_service(
            USB_SERVICE_NAME, NULL, XPC_CONNECTION_MACH_SERVICE_PRIVILEGED);
        xpc_connection_set_event_handler(connection, ^(xpc_object_t event) { (void)event; });
        xpc_connection_resume(connection);
        xpc_object_t request = xpc_dictionary_create(NULL, NULL, 0);
        xpc_dictionary_set_string(request, "operation", reserve_removal ? "reserve-removal" : "ping");
        if (reserve_removal) {
            xpc_dictionary_set_int64(request, "owner", getppid());
            xpc_dictionary_set_fd(request, "removal_pipe", STDIN_FILENO);
        }
        dispatch_semaphore_t done = dispatch_semaphore_create(0);
        __block int result = 1;
        xpc_connection_send_message_with_reply(connection, request, dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^(xpc_object_t reply) {
            if (xpc_get_type(reply) == XPC_TYPE_DICTIONARY && xpc_connection_get_euid(connection) == 0 &&
                !xpc_dictionary_get_string(reply, "error")) {
                if (reserve_removal) {
                    xpc_object_t active_val = xpc_dictionary_get_value(reply, "active");
                    if (!active_val || xpc_get_type(active_val) != XPC_TYPE_BOOL) {
                        result = 1;
                    } else if (xpc_bool_get_value(active_val)) {
                        fprintf(stderr, "A USB device is still attached to Omarchy. Turn off USB device sharing or quit Omarchy before removing or repairing the USB helper.\n");
                        result = 77;
                    } else if (xpc_dictionary_get_bool(reply, "reserved")) {
                        result = 0;
                    }
                } else {
                    result = 0;
                }
            }
            dispatch_semaphore_signal(done);
        });
        xpc_release(request);
        if (dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC)) != 0) result = 1;
        xpc_connection_cancel(connection);
        xpc_release(connection);
        return result;
    }
    if ((argc < 8 || argc > 11) || strcmp(argv[1], "run") != 0) return 64;

    const char *socket_path = argv[2];
    const char *vid_text = argv[3];
    const char *pid_text = argv[4];
    const char *loc_text = argv[5];
    char *end = NULL;
    long qemu_pid = strtol(argv[6], &end, 10);
    if (!*argv[6] || *end || qemu_pid <= 1 || qemu_pid > INT_MAX) return 64;
    const char *app_pid_text = argv[7];
    const char *serial_spec = argc >= 9 ? argv[8] : "";
    const char *vm_root = argc >= 10 ? argv[9] : "";
    const char *allow_storage = argc == 11 ? argv[10] : "1";
    if (strcmp(allow_storage, "0") != 0 && strcmp(allow_storage, "1") != 0) return 64;

    int qemu_fd = connect_qemu_socket(socket_path, (pid_t)qemu_pid);
    if (qemu_fd < 0) {
        fprintf(stderr, "Could not connect to the VM's USB redirection socket.\n");
        return 1;
    }
    int status_pipe[2] = {-1, -1};
    if (pipe(status_pipe) != 0) {
        close(qemu_fd);
        return 1;
    }
    fcntl(status_pipe[0], F_SETFD, FD_CLOEXEC);
    fcntl(status_pipe[1], F_SETFD, FD_CLOEXEC);

    if (pipe(g_wake_pipe) != 0) {
        close(qemu_fd);
        close(status_pipe[0]);
        close(status_pipe[1]);
        return 1;
    }
    for (int i = 0; i < 2; ++i) {
        fcntl(g_wake_pipe[i], F_SETFD, FD_CLOEXEC);
        int wf = fcntl(g_wake_pipe[i], F_GETFL, 0);
        if (wf >= 0) fcntl(g_wake_pipe[i], F_SETFL, wf | O_NONBLOCK);
    }

    signal(SIGPIPE, SIG_IGN);
    struct sigaction sa;
    memset(&sa, 0, sizeof(sa));
    sa.sa_handler = handle_stop;
    sigaction(SIGTERM, &sa, NULL);
    sigaction(SIGINT, &sa, NULL);

    xpc_connection_t connection = xpc_connection_create_mach_service(
        USB_SERVICE_NAME, NULL, XPC_CONNECTION_MACH_SERVICE_PRIVILEGED);
    xpc_connection_set_event_handler(connection, ^(xpc_object_t event) {
        if (xpc_get_type(event) == XPC_TYPE_ERROR) {
            g_stop = 1;
            signal_wake();
        }
    });
    xpc_connection_resume(connection);

    xpc_object_t request = xpc_dictionary_create(NULL, NULL, 0);
    xpc_dictionary_set_string(request, "operation", "start");
    xpc_dictionary_set_string(request, "version", "1");
    xpc_dictionary_set_string(request, "vid", vid_text);
    xpc_dictionary_set_string(request, "pid", pid_text);
    xpc_dictionary_set_string(request, "location", loc_text);
    xpc_dictionary_set_int64(request, "owner", getppid());
    xpc_dictionary_set_int64(request, "qemu", qemu_pid);
    xpc_dictionary_set_string(request, "app", app_pid_text);
    if (*serial_spec) xpc_dictionary_set_string(request, "serial", serial_spec);
    if (*vm_root) xpc_dictionary_set_string(request, "vm_root", vm_root);
    xpc_dictionary_set_string(request, "allow_storage", allow_storage);
    xpc_dictionary_set_fd(request, "socket", qemu_fd);
    xpc_dictionary_set_fd(request, "status", status_pipe[1]);
    close(qemu_fd);
    close(status_pipe[1]);

    dispatch_semaphore_t started = dispatch_semaphore_create(0);
    __block int start_ok = 0;
    xpc_connection_send_message_with_reply(connection, request, dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^(xpc_object_t reply) {
        if (xpc_get_type(reply) == XPC_TYPE_DICTIONARY && xpc_connection_get_euid(connection) == 0) {
            const char *error = xpc_dictionary_get_string(reply, "error");
            if (error) fprintf(stderr, "%s\n", error);
            else start_ok = 1;
        } else {
            fprintf(stderr, "USB helper is unavailable or not authorized. Approve it in System Settings → Login Items & Extensions.\n");
        }
        dispatch_semaphore_signal(started);
    });
    xpc_release(request);

    if (dispatch_semaphore_wait(started, dispatch_time(DISPATCH_TIME_NOW, 15 * NSEC_PER_SEC)) != 0 || !start_ok) {
        if (!start_ok) fprintf(stderr, "USB helper did not start the device session.\n");
        close(status_pipe[0]);
        xpc_connection_cancel(connection);
        xpc_release(connection);
        return 1;
    }

    char buf[512];
    bool stop_sent = false;
    int64_t stop_deadline_ms = 0;
    dispatch_semaphore_t stopped = dispatch_semaphore_create(0);
    while (true) {
        int timeout_ms = 250;
        if (stop_sent) {
            int64_t remaining = stop_deadline_ms - monotonic_ms();
            if (remaining <= 0) break;
            if (remaining < timeout_ms) timeout_ms = (int)remaining;
        }
        struct pollfd fds[2];
        fds[0].fd = status_pipe[0];
        fds[0].events = POLLIN;
        fds[0].revents = 0;
        fds[1].fd = stop_sent ? -1 : g_wake_pipe[0];
        fds[1].events = POLLIN;
        fds[1].revents = 0;
        int ready = poll(fds, stop_sent ? 1 : 2, timeout_ms);
        if (ready < 0) {
            if (errno == EINTR) continue;
            break;
        }
        if (!stop_sent && (g_stop || (fds[1].revents & POLLIN))) {
            // Request daemon shutdown FIRST while keeping status_pipe open so
            // rollback progress and any remount error lines flush within one
            // shared 19 s deadline.
            xpc_object_t stop_req = xpc_dictionary_create(NULL, NULL, 0);
            xpc_dictionary_set_string(stop_req, "operation", "stop");
            xpc_connection_send_message_with_reply(connection, stop_req, dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^(xpc_object_t reply) {
                (void)reply;
                dispatch_semaphore_signal(stopped);
            });
            xpc_release(stop_req);
            stop_sent = true;
            stop_deadline_ms = monotonic_ms() + 19000;
        }
        if (fds[0].revents & POLLIN) {
            ssize_t n = read(status_pipe[0], buf, sizeof(buf));
            if (n > 0) {
                (void)fwrite(buf, 1, (size_t)n, stdout);
                fflush(stdout);
            } else if (n == 0 || errno != EINTR) {
                break;
            }
        } else if (fds[0].revents & (POLLHUP | POLLERR | POLLNVAL)) {
            break;
        }
    }
    close(status_pipe[0]);
    close(g_wake_pipe[0]);
    close(g_wake_pipe[1]);
    g_wake_pipe[0] = g_wake_pipe[1] = -1;

    if (!stop_sent) {
        xpc_object_t stop_req = xpc_dictionary_create(NULL, NULL, 0);
        xpc_dictionary_set_string(stop_req, "operation", "stop");
        xpc_connection_send_message_with_reply(connection, stop_req, dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^(xpc_object_t reply) {
            (void)reply;
            dispatch_semaphore_signal(stopped);
        });
        xpc_release(stop_req);
        stop_deadline_ms = monotonic_ms() + 19000;
    }
    int64_t wait_ms = stop_deadline_ms - monotonic_ms();
    if (wait_ms > 0) {
        (void)dispatch_semaphore_wait(stopped, dispatch_time(DISPATCH_TIME_NOW, wait_ms * NSEC_PER_MSEC));
    }
    xpc_connection_cancel(connection);
    xpc_release(connection);
    return 0;
}
