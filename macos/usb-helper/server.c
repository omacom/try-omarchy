#include <errno.h>
#include <fcntl.h>
#include <libproc.h>
#include <libusb.h>
#include <poll.h>
#include <pthread.h>
#include <signal.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <unistd.h>
#include <usbredirhost.h>
#include "usb-safety.h"

enum {
    EXIT_ABSENT = 70,
    EXIT_BLOCKED = 71,
    EXIT_NEEDS_HELPER = 75,
    EXIT_VOLUME_BUSY = 76,
    EXIT_BUSY = 77,
    EXIT_REQUIRES_STORAGE_EJECT = 78,
};

struct pid_identity {
    pid_t pid;
    uint64_t start_sec;
    uint64_t start_usec;
    bool valid;
};

struct server_state {
    int qemu_fd;
    int status_fd;
    int wake_pipe[2];
    volatile sig_atomic_t stop_requested;
    volatile int libusb_completed;
    libusb_context *usb_ctx;
    struct usbredirhost *host;
};

static struct server_state *g_state = NULL;
static volatile sig_atomic_t g_stop_requested = 0;

static void wake_loop(struct server_state *state) {
    if (!state || state->wake_pipe[1] < 0) return;
    uint8_t byte = 1;
    (void)write(state->wake_pipe[1], &byte, 1);
}

static void handle_signal(int sig) {
    (void)sig;
    g_stop_requested = 1;
    if (g_state) {
        g_state->stop_requested = 1;
        wake_loop(g_state);
    }
}

static void emit_status(int fd, const char *line) {
    if (fd < 0 || !line) return;
    size_t len = strlen(line);
    size_t off = 0;
    while (off < len) {
        ssize_t n = write(fd, line + off, len - off);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) break;
        off += (size_t)n;
    }
}

static void unmount_progress_cb(void *ctx) {
    emit_status(*(int *)ctx, "STATUS:UNMOUNTING\n");
}

static void rollback_progress_cb(void *ctx) {
    emit_status(*(int *)ctx, "STATUS:ROLLING_BACK\n");
}

static struct usb_mount_guard g_mount_guard;

static void rollback_mounted_volumes(
    const struct usb_mounted_volumes *snapshot,
    int status_fd,
    char *note,
    size_t note_len
) {
    // Release the DiskArbitration mount guard BEFORE remounting rollback volumes.
    usb_mount_guard_stop(&g_mount_guard);
    if (note && note_len > 0) note[0] = '\0';
    if (!usb_mounted_volumes_any_unmounted(snapshot)) return;
    char remount_err[256] = {0};
    if (!usb_remount_device_volumes(snapshot, rollback_progress_cb, &status_fd, remount_err, sizeof(remount_err))) {
        if (note && note_len > 0) {
            snprintf(note, note_len, "%s",
                     remount_err[0]
                         ? remount_err
                         : "Could not remount one or more Mac volumes; reconnect the drive or mount it in Disk Utility.");
        }
    }
}

static void emit_status_with_rollback(
    int status_fd,
    const char *prefix,
    const char *detail,
    const char *rollback_note
) {
    char line[640];
    if (rollback_note && rollback_note[0]) {
        if (detail && detail[0]) {
            snprintf(line, sizeof(line), "%s%s (%s)\n", prefix, detail, rollback_note);
        } else {
            snprintf(line, sizeof(line), "STATUS:ERROR:%s\n", rollback_note);
        }
    } else if (detail && detail[0]) {
        snprintf(line, sizeof(line), "%s%s\n", prefix, detail);
    } else {
        snprintf(line, sizeof(line), "%s\n", prefix);
    }
    emit_status(status_fd, line);
}

static struct pid_identity capture_pid(pid_t pid) {
    struct pid_identity id = {0};
    if (pid <= 1) return id;
    struct proc_bsdinfo info;
    if (proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, sizeof(info)) != sizeof(info)) return id;
    id.pid = pid;
    id.start_sec = info.pbi_start_tvsec;
    id.start_usec = info.pbi_start_tvusec;
    id.valid = true;
    return id;
}

static bool pid_alive(const struct pid_identity *id) {
    if (!id->valid) return true;
    struct proc_bsdinfo info;
    if (proc_pidinfo(id->pid, PROC_PIDTBSDINFO, 0, &info, sizeof(info)) != sizeof(info)) return false;
    return info.pbi_start_tvsec == id->start_sec && info.pbi_start_tvusec == id->start_usec;
}

static void log_cb(void *priv, int level, const char *msg) {
    (void)priv;
    if (level <= usbredirparser_warning) {
        fprintf(stderr, "[usb-server] %s\n", msg);
    }
}

static int read_cb(void *priv, uint8_t *data, int count) {
    struct server_state *state = (struct server_state *)priv;
    ssize_t n = recv(state->qemu_fd, data, (size_t)count, 0);
    if (n < 0) {
        if (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR) return 0;
        return -1;
    }
    if (n == 0) return -1;
    return (int)n;
}

static int write_cb(void *priv, uint8_t *data, int count) {
    struct server_state *state = (struct server_state *)priv;
    ssize_t n = send(state->qemu_fd, data, (size_t)count, 0);
    if (n < 0) {
        if (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR) return 0;
        return -1;
    }
    return (int)n;
}

static void flush_writes_cb(void *priv) {
    wake_loop((struct server_state *)priv);
}

static void *alloc_lock_cb(void) {
    pthread_mutex_t *mutex = (pthread_mutex_t *)calloc(1, sizeof(*mutex));
    if (!mutex || pthread_mutex_init(mutex, NULL) != 0) abort();
    return mutex;
}

static void lock_cb(void *lock) {
    pthread_mutex_lock((pthread_mutex_t *)lock);
}

static void unlock_cb(void *lock) {
    pthread_mutex_unlock((pthread_mutex_t *)lock);
}

static void free_lock_cb(void *lock) {
    pthread_mutex_t *mutex = (pthread_mutex_t *)lock;
    pthread_mutex_destroy(mutex);
    free(mutex);
}

static void *libusb_event_thread(void *arg) {
    struct server_state *state = (struct server_state *)arg;
    while (!state->libusb_completed) {
        struct timeval tv = {.tv_sec = 0, .tv_usec = 200000};
        int rc = libusb_handle_events_timeout_completed(state->usb_ctx, &tv, (int *)&state->libusb_completed);
        if (rc < 0 && rc != LIBUSB_ERROR_INTERRUPTED) {
            state->stop_requested = 1;
            wake_loop(state);
            break;
        }
    }
    return NULL;
}

static libusb_device *find_exact_device(
    libusb_context *ctx,
    uint16_t vid,
    uint16_t pid,
    uint8_t target_bus,
    const uint8_t target_ports[6],
    size_t target_port_count
) {
    libusb_device **list = NULL;
    ssize_t count = libusb_get_device_list(ctx, &list);
    if (count < 0) return NULL;
    libusb_device *matched = NULL;
    for (ssize_t i = 0; i < count; ++i) {
        libusb_device *dev = list[i];
        struct libusb_device_descriptor desc;
        if (libusb_get_device_descriptor(dev, &desc) != 0) continue;
        if (desc.idVendor != vid || desc.idProduct != pid) continue;
        if (libusb_get_bus_number(dev) != target_bus) continue;
        uint8_t ports[8] = {0};
        int n = libusb_get_port_numbers(dev, ports, sizeof(ports));
        if (n == (int)target_port_count && memcmp(ports, target_ports, target_port_count) == 0) {
            matched = libusb_ref_device(dev);
            break;
        }
    }
    libusb_free_device_list(list, 1);
    return matched;
}

static bool any_kernel_driver_active(libusb_device *dev, libusb_device_handle *handle) {
    struct libusb_config_descriptor *config = NULL;
    if (libusb_get_active_config_descriptor(dev, &config) != 0 || !config) return false;
    bool active = false;
    for (uint8_t i = 0; i < config->bNumInterfaces; ++i) {
        int iface = config->interface[i].altsetting[0].bInterfaceNumber;
        if (libusb_kernel_driver_active(handle, iface) == 1) {
            active = true;
            break;
        }
    }
    libusb_free_config_descriptor(config);
    return active;
}

// Inspect the opened device's actual USB descriptors for any Mass Storage
// interface (class 0x08). Fails closed (returns true) if descriptors cannot be read.
static bool device_may_have_mass_storage(libusb_device *dev) {
    struct libusb_device_descriptor desc;
    if (libusb_get_device_descriptor(dev, &desc) != 0) return true;
    if (desc.bDeviceClass == LIBUSB_CLASS_MASS_STORAGE) return true;
    for (uint8_t c = 0; c < desc.bNumConfigurations; ++c) {
        struct libusb_config_descriptor *config = NULL;
        if (libusb_get_config_descriptor(dev, c, &config) != 0 || !config) return true;
        bool found = false;
        for (uint8_t i = 0; i < config->bNumInterfaces && !found; ++i) {
            const struct libusb_interface *iface = &config->interface[i];
            for (int a = 0; a < iface->num_altsetting; ++a) {
                if (iface->altsetting[a].bInterfaceClass == LIBUSB_CLASS_MASS_STORAGE) {
                    found = true;
                    break;
                }
            }
        }
        libusb_free_config_descriptor(config);
        if (found) return true;
    }
    return false;
}

static int read_usb_serial_utf8(libusb_device_handle *handle, uint8_t index, char *out, size_t out_len) {
    if (!out || out_len == 0) return LIBUSB_ERROR_INVALID_PARAM;
    out[0] = '\0';
    if (index == 0) return 0;

    uint16_t langid = 0x0409;
    unsigned char lang_buf[8] = {0};
    int lrc = libusb_get_string_descriptor(handle, 0, 0, lang_buf, sizeof(lang_buf));
    if (lrc >= 4 && lang_buf[1] == LIBUSB_DT_STRING) {
        langid = (uint16_t)(lang_buf[2] | ((uint16_t)lang_buf[3] << 8));
    }

    unsigned char raw[256] = {0};
    int rc = libusb_get_string_descriptor(handle, index, langid, raw, sizeof(raw));
    if (rc < 2 || raw[1] != LIBUSB_DT_STRING) {
        return rc < 0 ? rc : LIBUSB_ERROR_IO;
    }
    size_t desc_len = (size_t)raw[0];
    if (desc_len > (size_t)rc) desc_len = (size_t)rc;
    if (desc_len <= 2) return 0;
    size_t utf16_bytes = (desc_len - 2) & ~(size_t)1;
    if (utf16_bytes == 0) return 0;

    CFStringRef str = CFStringCreateWithBytes(
        kCFAllocatorDefault,
        raw + 2,
        (CFIndex)utf16_bytes,
        kCFStringEncodingUTF16LE,
        false
    );
    if (!str) return LIBUSB_ERROR_IO;
    bool ok = CFStringGetCString(str, out, (CFIndex)out_len, kCFStringEncodingUTF8);
    CFRelease(str);
    return ok ? (int)strlen(out) : LIBUSB_ERROR_OVERFLOW;
}

static bool parse_u32(const char *raw, uint32_t *out) {
    if (!raw || !*raw) return false;
    char *end = NULL;
    unsigned long value = strtoul(raw, &end, 0);
    if (*end != '\0' || value > UINT32_MAX) return false;
    *out = (uint32_t)value;
    return true;
}

static bool parse_int(const char *raw, int *out) {
    if (!raw || !*raw) return false;
    char *end = NULL;
    long value = strtol(raw, &end, 10);
    if (*end != '\0' || value < INT_MIN || value > INT_MAX) return false;
    *out = (int)value;
    return true;
}

int main(int argc, char **argv) {
    if (argc == 2 && strcmp(argv[1], "--check-protocol") == 0) {
        puts("usbredir 0.15.0");
        return 0;
    }

    int qemu_fd = -1;
    int status_fd = -1;
    uint32_t vid = 0, pid = 0, location = 0;
    bool have_vid = false, have_pid = false, have_loc = false;
    int owner_pid = 0, qemu_pid = 0;
    int allow_detach = 0;
    int allow_storage = 1;
    const char *vm_root = NULL;
    const char *serial_spec = NULL;

    for (int i = 1; i < argc; ++i) {
        if (strcmp(argv[i], "--fd") == 0 && i + 1 < argc) {
            if (!parse_int(argv[++i], &qemu_fd)) return 64;
        } else if (strcmp(argv[i], "--status-fd") == 0 && i + 1 < argc) {
            if (!parse_int(argv[++i], &status_fd)) return 64;
        } else if (strcmp(argv[i], "--vid") == 0 && i + 1 < argc) {
            have_vid = parse_u32(argv[++i], &vid);
        } else if (strcmp(argv[i], "--pid") == 0 && i + 1 < argc) {
            have_pid = parse_u32(argv[++i], &pid);
        } else if (strcmp(argv[i], "--location") == 0 && i + 1 < argc) {
            have_loc = parse_u32(argv[++i], &location);
        } else if (strcmp(argv[i], "--owner-pid") == 0 && i + 1 < argc) {
            if (!parse_int(argv[++i], &owner_pid)) return 64;
        } else if (strcmp(argv[i], "--qemu-pid") == 0 && i + 1 < argc) {
            if (!parse_int(argv[++i], &qemu_pid)) return 64;
        } else if (strcmp(argv[i], "--vm-root") == 0 && i + 1 < argc) {
            vm_root = argv[++i];
        } else if (strcmp(argv[i], "--serial") == 0 && i + 1 < argc) {
            serial_spec = argv[++i];
        } else if (strcmp(argv[i], "--detach") == 0 && i + 1 < argc) {
            if (!parse_int(argv[++i], &allow_detach) || (allow_detach != 0 && allow_detach != 1)) return 64;
        } else if (strcmp(argv[i], "--allow-storage") == 0 && i + 1 < argc) {
            if (!parse_int(argv[++i], &allow_storage) || (allow_storage != 0 && allow_storage != 1)) return 64;
        } else {
            return 64;
        }
    }

    if (qemu_fd < 3 || !have_vid || !have_pid || !have_loc || !usb_validate_device_ids(vid, pid, location)) {
        return 64;
    }
    if (serial_spec && strcmp(serial_spec, "none") != 0) {
        char decoded_serial[129];
        if (strncmp(serial_spec, "hex:", 4) != 0 ||
            !usb_decode_hex_serial(serial_spec + 4, decoded_serial, sizeof(decoded_serial))) {
            return 64;
        }
    }
    if (allow_detach && geteuid() != 0) {
        emit_status(status_fd, "STATUS:NEEDS_HELPER\n");
        return EXIT_NEEDS_HELPER;
    }

    // Install termination handlers before DiskArbitration unmount so Mac sleep
    // interrupts unmount cleanly and rolls back any unmounted volumes.
    signal(SIGPIPE, SIG_IGN);
    struct sigaction sa;
    memset(&sa, 0, sizeof(sa));
    sa.sa_handler = handle_signal;
    sigaction(SIGTERM, &sa, NULL);
    sigaction(SIGINT, &sa, NULL);

    struct stat fd_info;
    if (fstat(qemu_fd, &fd_info) != 0 || !S_ISSOCK(fd_info.st_mode)) return 64;
    if (status_fd >= 0) {
        struct stat st_info;
        if (fstat(status_fd, &st_info) != 0 || !S_ISFIFO(st_info.st_mode)) return 64;
    }

    uint8_t target_bus = 0, target_ports[6] = {0};
    size_t target_port_count = 0;
    if (!usb_location_decode(location, &target_bus, target_ports, &target_port_count)) return 64;

    int device_class = 0;
    bool built_in = false, non_removable = false;
    char iokit_serial[160] = {0};
    if (!usb_iokit_inspect_location(location, (uint16_t)vid, (uint16_t)pid,
                                    &device_class, &built_in, &non_removable,
                                    iokit_serial, sizeof(iokit_serial))) {
        emit_status(status_fd, "STATUS:ABSENT\n");
        return EXIT_ABSENT;
    }
    if (serial_spec && !usb_serial_matches_spec(iokit_serial, serial_spec)) {
        emit_status(status_fd, "STATUS:ABSENT\n");
        return EXIT_ABSENT;
    }
    uint32_t boot_locs[16] = {0}, vm_locs[16] = {0};
    size_t boot_count = 0, vm_count = 0;
    if (!usb_iokit_backing_locations_for_path("/", boot_locs, 16, &boot_count) ||
        (vm_root && vm_root[0] == '/' && !usb_iokit_backing_locations_for_path(vm_root, vm_locs, 16, &vm_count))) {
        emit_status(status_fd, "STATUS:BLOCKED:Could not verify protected Mac or VM disks before attaching this USB device.\n");
        return EXIT_BLOCKED;
    }
    int safety = usb_safety_check_properties_multi(
        device_class, built_in, non_removable, location,
        boot_locs, boot_count, vm_locs, vm_count
    );
    if (safety != USB_SAFETY_OK) {
        char line[256];
        snprintf(line, sizeof(line), "STATUS:BLOCKED:%s\n", usb_safety_reason(safety));
        emit_status(status_fd, line);
        return EXIT_BLOCKED;
    }

    if (!allow_storage) {
        // Check USB interface descriptors before unmounting any macOS volumes so a
        // storage device missed by IOKit is rejected cleanly without touching mounts.
        libusb_context *probe_ctx = NULL;
        if (libusb_init(&probe_ctx) != 0 || !probe_ctx) {
            emit_status(status_fd, "STATUS:ERROR:Could not initialize USB subsystem.\n");
            return 1;
        }
        libusb_device *probe_dev = find_exact_device(
            probe_ctx, (uint16_t)vid, (uint16_t)pid,
            target_bus, target_ports, target_port_count
        );
        if (!probe_dev) {
            libusb_exit(probe_ctx);
            emit_status(status_fd, "STATUS:ABSENT\n");
            return EXIT_ABSENT;
        }
        bool maybe_storage = device_may_have_mass_storage(probe_dev);
        libusb_unref_device(probe_dev);
        libusb_exit(probe_ctx);
        if (maybe_storage) {
            emit_status(status_fd, "STATUS:REQUIRES_STORAGE_EJECT\n");
            return EXIT_REQUIRES_STORAGE_EJECT;
        }
    }

    struct usb_mounted_volumes mounted_snapshot;
    memset(&mounted_snapshot, 0, sizeof(mounted_snapshot));
    char rollback_note[320] = {0};
    if (allow_detach) {
        // Hold a DiskArbitration mount approval callback from before unmount
        // through usbredirhost capture so macOS cannot automount a volume mid-attach.
        if (!usb_mount_guard_start(&g_mount_guard, location)) {
            emit_status(status_fd, "STATUS:ERROR:Could not guard macOS mounts while attaching this USB drive.\n");
            return 1;
        }
        char unmount_err[256] = {0};
        int um = usb_unmount_device_volumes(
            location,
            &g_stop_requested,
            &mounted_snapshot,
            unmount_progress_cb,
            &status_fd,
            unmount_err,
            sizeof(unmount_err)
        );
        if (um != USB_UNMOUNT_OK) {
            rollback_mounted_volumes(&mounted_snapshot, status_fd, rollback_note, sizeof(rollback_note));
            if (g_stop_requested) {
                if (rollback_note[0]) emit_status_with_rollback(status_fd, "STATUS:ERROR:", NULL, rollback_note);
                return 0;
            }
            const char *msg = unmount_err[0]
                ? unmount_err
                : "Close files or apps using this drive on your Mac, then try again.";
            emit_status_with_rollback(status_fd, "STATUS:VOLUME_BUSY:", msg, rollback_note);
            return EXIT_VOLUME_BUSY;
        }
        if (mounted_snapshot.count > 0) {
            emit_status(status_fd, "STATUS:UNMOUNTING\n");
        }
    }

    struct pid_identity owner_id = capture_pid((pid_t)owner_pid);
    struct pid_identity qemu_id = capture_pid((pid_t)qemu_pid);
    if (g_stop_requested || (owner_pid > 1 && !owner_id.valid) || (qemu_pid > 1 && !qemu_id.valid)) {
        rollback_mounted_volumes(&mounted_snapshot, status_fd, rollback_note, sizeof(rollback_note));
        if (rollback_note[0]) emit_status_with_rollback(status_fd, "STATUS:ERROR:", NULL, rollback_note);
        return 0;
    }

    signal(SIGPIPE, SIG_IGN);
    int no_sigpipe = 1;
    (void)setsockopt(qemu_fd, SOL_SOCKET, SO_NOSIGPIPE, &no_sigpipe, sizeof(no_sigpipe));
    int flags = fcntl(qemu_fd, F_GETFL, 0);
    if (flags < 0 || fcntl(qemu_fd, F_SETFL, flags | O_NONBLOCK) != 0) {
        rollback_mounted_volumes(&mounted_snapshot, status_fd, rollback_note, sizeof(rollback_note));
        if (rollback_note[0]) emit_status_with_rollback(status_fd, "STATUS:ERROR:", NULL, rollback_note);
        return 1;
    }

    struct server_state state;
    memset(&state, 0, sizeof(state));
    state.qemu_fd = qemu_fd;
    state.status_fd = status_fd;
    state.wake_pipe[0] = state.wake_pipe[1] = -1;
    if (pipe(state.wake_pipe) != 0) {
        rollback_mounted_volumes(&mounted_snapshot, status_fd, rollback_note, sizeof(rollback_note));
        if (rollback_note[0]) emit_status_with_rollback(status_fd, "STATUS:ERROR:", NULL, rollback_note);
        return 1;
    }
    for (int i = 0; i < 2; ++i) {
        fcntl(state.wake_pipe[i], F_SETFD, FD_CLOEXEC);
        int pf = fcntl(state.wake_pipe[i], F_GETFL, 0);
        if (pf >= 0) fcntl(state.wake_pipe[i], F_SETFL, pf | O_NONBLOCK);
    }

    if (libusb_init(&state.usb_ctx) != 0) {
        rollback_mounted_volumes(&mounted_snapshot, status_fd, rollback_note, sizeof(rollback_note));
        emit_status_with_rollback(status_fd, "STATUS:ERROR:", "Could not initialize USB subsystem.", rollback_note);
        return 1;
    }

    libusb_device *device = find_exact_device(state.usb_ctx, (uint16_t)vid, (uint16_t)pid,
                                              target_bus, target_ports, target_port_count);
    if (!device) {
        rollback_mounted_volumes(&mounted_snapshot, status_fd, rollback_note, sizeof(rollback_note));
        if (rollback_note[0]) emit_status_with_rollback(status_fd, "STATUS:ERROR:", NULL, rollback_note);
        else emit_status(status_fd, "STATUS:ABSENT\n");
        libusb_exit(state.usb_ctx);
        return EXIT_ABSENT;
    }

    libusb_device_handle *handle = NULL;
    int open_rc = libusb_open(device, &handle);
    if (open_rc != 0 || !handle) {
        libusb_unref_device(device);
        libusb_exit(state.usb_ctx);
        rollback_mounted_volumes(&mounted_snapshot, status_fd, rollback_note, sizeof(rollback_note));
        if (open_rc == LIBUSB_ERROR_ACCESS && !allow_detach) {
            emit_status(status_fd, "STATUS:NEEDS_HELPER\n");
            return EXIT_NEEDS_HELPER;
        }
        if (rollback_note[0]) {
            emit_status_with_rollback(status_fd, "STATUS:ERROR:", "Could not open USB device.", rollback_note);
            return 1;
        }
        if (open_rc == LIBUSB_ERROR_NO_DEVICE) {
            emit_status(status_fd, "STATUS:ABSENT\n");
            return EXIT_ABSENT;
        }
        if (open_rc == LIBUSB_ERROR_BUSY) {
            emit_status(status_fd, "STATUS:BUSY\n");
            return EXIT_BUSY;
        }
        char detail[256];
        snprintf(detail, sizeof(detail), "Could not open USB device (%s).", libusb_error_name(open_rc));
        emit_status_with_rollback(status_fd, "STATUS:ERROR:", detail, rollback_note);
        return 1;
    }

    // Verify exact serial on the opened libusb handle before claiming interfaces,
    // eliminating TOCTOU swap races with a same-model replacement at the same port.
    if (serial_spec) {
        struct libusb_device_descriptor desc;
        char actual_serial[160] = {0};
        if (libusb_get_device_descriptor(device, &desc) != 0) {
            libusb_close(handle);
            libusb_unref_device(device);
            libusb_exit(state.usb_ctx);
            rollback_mounted_volumes(&mounted_snapshot, status_fd, rollback_note, sizeof(rollback_note));
            if (rollback_note[0]) emit_status_with_rollback(status_fd, "STATUS:ERROR:", NULL, rollback_note);
            else emit_status(status_fd, "STATUS:ABSENT\n");
            return EXIT_ABSENT;
        }
        if (desc.iSerialNumber != 0) {
            int slen = read_usb_serial_utf8(handle, desc.iSerialNumber, actual_serial, sizeof(actual_serial));
            if (slen < 0) {
                libusb_close(handle);
                libusb_unref_device(device);
                libusb_exit(state.usb_ctx);
                rollback_mounted_volumes(&mounted_snapshot, status_fd, rollback_note, sizeof(rollback_note));
                if (slen == LIBUSB_ERROR_ACCESS && !allow_detach) {
                    emit_status(status_fd, "STATUS:NEEDS_HELPER\n");
                    return EXIT_NEEDS_HELPER;
                }
                if (rollback_note[0]) emit_status_with_rollback(status_fd, "STATUS:ERROR:", NULL, rollback_note);
                else emit_status(status_fd, "STATUS:ABSENT\n");
                return EXIT_ABSENT;
            }
        }
        if (!usb_serial_matches_spec(actual_serial, serial_spec)) {
            libusb_close(handle);
            libusb_unref_device(device);
            libusb_exit(state.usb_ctx);
            rollback_mounted_volumes(&mounted_snapshot, status_fd, rollback_note, sizeof(rollback_note));
            if (rollback_note[0]) emit_status_with_rollback(status_fd, "STATUS:ERROR:", NULL, rollback_note);
            else emit_status(status_fd, "STATUS:ABSENT\n");
            return EXIT_ABSENT;
        }
    }

    if (!allow_storage && device_may_have_mass_storage(device)) {
        libusb_close(handle);
        libusb_unref_device(device);
        libusb_exit(state.usb_ctx);
        rollback_mounted_volumes(&mounted_snapshot, status_fd, rollback_note, sizeof(rollback_note));
        if (rollback_note[0]) emit_status_with_rollback(status_fd, "STATUS:ERROR:", NULL, rollback_note);
        else emit_status(status_fd, "STATUS:REQUIRES_STORAGE_EJECT\n");
        return EXIT_REQUIRES_STORAGE_EJECT;
    }

    if (!allow_detach && any_kernel_driver_active(device, handle)) {
        libusb_close(handle);
        libusb_unref_device(device);
        libusb_exit(state.usb_ctx);
        emit_status(status_fd, "STATUS:NEEDS_HELPER\n");
        return EXIT_NEEDS_HELPER;
    }
    libusb_unref_device(device);

    if (g_stop_requested) {
        libusb_close(handle);
        libusb_exit(state.usb_ctx);
        rollback_mounted_volumes(&mounted_snapshot, status_fd, rollback_note, sizeof(rollback_note));
        if (rollback_note[0]) emit_status_with_rollback(status_fd, "STATUS:ERROR:", NULL, rollback_note);
        return 0;
    }

    if (allow_detach) {
        // Final pre-capture verification: if macOS automounted a volume between
        // the earlier unmount pass and capture, abort cleanly and retry rather
        // than detaching a mounted filesystem without DiskArbitration unmount.
        struct usb_mounted_volumes late_mounts;
        if (!usb_mounted_volumes_snapshot_current(location, &late_mounts) || late_mounts.count > 0) {
            libusb_close(handle);
            libusb_exit(state.usb_ctx);
            rollback_mounted_volumes(&mounted_snapshot, status_fd, rollback_note, sizeof(rollback_note));
            emit_status_with_rollback(
                status_fd,
                "STATUS:VOLUME_BUSY:",
                "macOS mounted a volume on this USB drive while attaching. Try again.",
                rollback_note
            );
            return EXIT_VOLUME_BUSY;
        }
    }
    state.stop_requested = g_stop_requested;
    g_state = &state;

    state.host = usbredirhost_open_full(
        state.usb_ctx,
        handle,
        log_cb,
        read_cb,
        write_cb,
        flush_writes_cb,
        alloc_lock_cb,
        lock_cb,
        unlock_cb,
        free_lock_cb,
        &state,
        "omarchy-usb-server",
        usbredirparser_warning,
        0
    );
    if (!state.host) {
        // usbredirhost_open_full closes handle on failure.
        libusb_exit(state.usb_ctx);
        rollback_mounted_volumes(&mounted_snapshot, status_fd, rollback_note, sizeof(rollback_note));
        if (!allow_detach) {
            emit_status(status_fd, "STATUS:NEEDS_HELPER\n");
            return EXIT_NEEDS_HELPER;
        }
        if (rollback_note[0]) {
            emit_status_with_rollback(status_fd, "STATUS:ERROR:", "The USB device is in use by another Mac app.", rollback_note);
            return 1;
        }
        emit_status(status_fd, "STATUS:BUSY\n");
        return EXIT_BUSY;
    }

    // Interfaces are now captured from macOS drivers; release the mount guard.
    usb_mount_guard_stop(&g_mount_guard);

    pthread_t usb_thread;
    if (pthread_create(&usb_thread, NULL, libusb_event_thread, &state) != 0) {
        usbredirhost_close(state.host);
        libusb_exit(state.usb_ctx);
        rollback_mounted_volumes(&mounted_snapshot, status_fd, rollback_note, sizeof(rollback_note));
        emit_status_with_rollback(status_fd, "STATUS:ERROR:", "Could not start USB event thread.", rollback_note);
        return 1;
    }

    emit_status(status_fd, "STATUS:ATTACHED\n");

    int exit_code = 0;
    while (!state.stop_requested) {
        if (!pid_alive(&owner_id) || !pid_alive(&qemu_id)) break;
        struct pollfd fds[2];
        fds[0].fd = state.qemu_fd;
        fds[0].events = POLLIN | (usbredirhost_has_data_to_write(state.host) > 0 ? POLLOUT : 0);
        fds[0].revents = 0;
        fds[1].fd = state.wake_pipe[0];
        fds[1].events = POLLIN;
        fds[1].revents = 0;

        int ready = poll(fds, 2, 250);
        if (ready < 0) {
            if (errno == EINTR) continue;
            exit_code = 1;
            break;
        }
        if (fds[1].revents & POLLIN) {
            uint8_t drain[64];
            while (read(state.wake_pipe[0], drain, sizeof(drain)) > 0) {}
        }
        if (state.stop_requested) break;
        if (fds[0].revents & (POLLERR | POLLHUP | POLLNVAL)) break;
        if (fds[0].revents & POLLIN) {
            int rc = usbredirhost_read_guest_data(state.host);
            if (rc == usbredirhost_read_device_lost) {
                emit_status(status_fd, "STATUS:DISCONNECTED\n");
                break;
            }
            if (rc < 0) {
                if (rc == usbredirhost_read_device_rejected) {
                    emit_status(status_fd, "STATUS:ERROR:QEMU rejected the USB device.\n");
                }
                break;
            }
        }
        if (usbredirhost_has_data_to_write(state.host) > 0 && (fds[0].revents & POLLOUT || fds[1].revents & POLLIN)) {
            if (usbredirhost_write_guest_data(state.host) < 0) break;
        }
    }

    state.libusb_completed = 1;
    libusb_interrupt_event_handler(state.usb_ctx);
    pthread_join(usb_thread, NULL);

    usbredirhost_close(state.host);
    state.host = NULL;
    libusb_exit(state.usb_ctx);
    close(state.wake_pipe[0]);
    close(state.wake_pipe[1]);
    close(qemu_fd);
    if (status_fd >= 0) close(status_fd);
    return exit_code;
}
