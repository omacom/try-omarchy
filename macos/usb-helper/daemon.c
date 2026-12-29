#include <CommonCrypto/CommonDigest.h>
#include <Security/Security.h>
#include <SystemConfiguration/SystemConfiguration.h>
#include <dispatch/dispatch.h>
#include <errno.h>
#include <fcntl.h>
#include <libproc.h>
#include <mach-o/dyld.h>
#include <signal.h>
#include <spawn.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <sys/wait.h>
#include <unistd.h>
#include <xpc/xpc.h>
#include "usb-build.h"
#include "usb-safety.h"
#include "usb-removal.h"

static pid_t session_pid = -1;
static pid_t active_qemu_pid = -1;
static xpc_connection_t active_peer = NULL;
static char active_stage[PATH_MAX] = {0};
static int removal_pipe = -1;
static char resources[PATH_MAX];
static char helper[PATH_MAX];
static char qemu_path[PATH_MAX];
static dispatch_source_t termination;

static bool matches_executable(pid_t pid, uid_t uid, const char *expected_path) {
    struct proc_bsdinfo info;
    if (pid <= 1 || proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, sizeof(info)) != sizeof(info) || info.pbi_uid != uid) {
        return false;
    }
    char actual[PROC_PIDPATHINFO_MAXSIZE], canonical[PATH_MAX], actual_canonical[PATH_MAX];
    if (!realpath(expected_path, canonical) || proc_pidpath(pid, actual, sizeof(actual)) <= 0) return false;
    return realpath(actual, actual_canonical) && !strcmp(canonical, actual_canonical);
}

static bool is_descendant_of(pid_t child, pid_t ancestor, uid_t uid) {
    pid_t cursor = child;
    for (int hop = 0; hop < 4 && cursor > 1; ++hop) {
        if (cursor == ancestor) return true;
        struct proc_bsdinfo info;
        if (proc_pidinfo(cursor, PROC_PIDTBSDINFO, 0, &info, sizeof(info)) != sizeof(info)) return false;
        if (info.pbi_uid != uid) return false;
        pid_t parent = (pid_t)info.pbi_ppid;
        if (parent == cursor) return false;
        cursor = parent;
    }
    return cursor == ancestor;
}

static bool valid_owner_chain(pid_t peer_pid, pid_t owner_pid, pid_t app_pid, uid_t uid) {
    if (!matches_executable(app_pid, uid, helper)) return false;
    struct proc_bsdinfo peer_info;
    if (proc_pidinfo(peer_pid, PROC_PIDTBSDINFO, 0, &peer_info, sizeof(peer_info)) != sizeof(peer_info)) return false;
    if (peer_info.pbi_uid != uid || (pid_t)peer_info.pbi_ppid != owner_pid) return false;
    if (owner_pid == app_pid) return true;
    // The bridge helper is launched by run-qemu-gpu.sh under app_pid: verify both
    // the bundled helper executable and strict ancestry back to app_pid.
    return matches_executable(owner_pid, uid, helper) && is_descendant_of(owner_pid, app_pid, uid);
}

static bool copy_verified(const char *name, const char *expected, int directory, const char *destination) {
    char source[PATH_MAX];
    if (snprintf(source, sizeof(source), "%s/usb/%s", resources, name) >= (int)sizeof(source)) return false;
    int input = open(source, O_RDONLY | O_NOFOLLOW);
    struct stat info;
    if (input < 0) return false;
    if (fstat(input, &info) || !S_ISREG(info.st_mode) || info.st_size > 16 * 1024 * 1024) {
        close(input);
        return false;
    }
    int output = openat(directory, destination, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0500);
    if (output < 0) {
        close(input);
        return false;
    }
    CC_SHA256_CTX hash;
    CC_SHA256_Init(&hash);
    unsigned char buffer[16384], digest[CC_SHA256_DIGEST_LENGTH];
    ssize_t count;
    bool valid = true;
    while ((count = read(input, buffer, sizeof(buffer))) > 0) {
        CC_SHA256_Update(&hash, buffer, (CC_LONG)count);
        ssize_t offset = 0;
        while (offset < count) {
            ssize_t written = write(output, buffer + offset, (size_t)(count - offset));
            if (written < 0 && errno == EINTR) continue;
            if (written <= 0) { valid = false; break; }
            offset += written;
        }
        if (!valid) break;
    }
    if (count < 0 || fsync(output)) valid = false;
    CC_SHA256_Final(digest, &hash);
    close(input);
    close(output);
    char hex[65];
    for (size_t i = 0; i < sizeof(digest); ++i) sprintf(hex + 2 * i, "%02x", digest[i]);
    return valid && !strcmp(hex, expected);
}

static void cleanup_stage(const char *stage) {
    if (!stage || strncmp(stage, "/private/tmp/omarchy-usb.", 25) != 0) return;
    int dir = open(stage, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    if (dir >= 0) {
        unlinkat(dir, "server", 0);
        close(dir);
    }
    rmdir(stage);
}

static void stop_active_session(void) {
    if (session_pid > 0) {
        kill(session_pid, SIGTERM);
        int status = 0;
        bool exited = false;
        // Allow up to 18 s so bounded 12 s volume rollback or libusb Darwin's
        // 10 s re-enumeration completes cleanly before SIGKILL.
        for (int attempt = 0; attempt < 180; ++attempt) {
            pid_t done = waitpid(session_pid, &status, WNOHANG);
            if (done == session_pid || (done < 0 && errno == ECHILD)) {
                exited = true;
                break;
            }
            usleep(100000);
        }
        if (!exited) {
            kill(-session_pid, SIGKILL);
            while (waitpid(session_pid, &status, 0) < 0 && errno == EINTR) {}
        }
        session_pid = -1;
    }
    if (active_stage[0]) {
        cleanup_stage(active_stage);
        active_stage[0] = '\0';
    }
    active_qemu_pid = -1;
    active_peer = NULL;
}

static void reap_finished_session(void) {
    if (session_pid <= 0) return;
    pid_t done = waitpid(session_pid, NULL, WNOHANG);
    if (done == session_pid || (done < 0 && errno == ECHILD)) {
        session_pid = -1;
        if (active_stage[0]) {
            cleanup_stage(active_stage);
            active_stage[0] = '\0';
        }
        active_qemu_pid = -1;
        active_peer = NULL;
    }
}

static bool parse_hex_u32(const char *raw, uint32_t *out) {
    if (!raw || strncmp(raw, "0x", 2) != 0) return false;
    size_t len = strlen(raw + 2);
    if (len == 0 || len > 8 || strspn(raw + 2, "0123456789abcdefABCDEF") != len) return false;
    char *end = NULL;
    unsigned long value = strtoul(raw + 2, &end, 16);
    if (*end != '\0' || value > UINT32_MAX) return false;
    *out = (uint32_t)value;
    return true;
}

static bool valid_vm_root(const char *path, uid_t uid) {
    if (!path || !*path) return true;
    if (path[0] != '/' || strlen(path) >= PATH_MAX || strchr(path, '\n') || strchr(path, '\r')) return false;
    struct stat info;
    return lstat(path, &info) == 0 && S_ISDIR(info.st_mode) && info.st_uid == uid;
}

static const char *start_session(xpc_connection_t peer, xpc_object_t request) {
    uid_t uid = xpc_connection_get_euid(peer), console_uid = 0;
    CFStringRef console = SCDynamicStoreCopyConsoleUser(NULL, &console_uid, NULL);
    if (console) CFRelease(console);
    if (!uid || uid != console_uid) return "Only the active signed-in user can share USB devices.";

    const char *version = xpc_dictionary_get_string(request, "version");
    const char *vid_text = xpc_dictionary_get_string(request, "vid");
    const char *pid_text = xpc_dictionary_get_string(request, "pid");
    const char *loc_text = xpc_dictionary_get_string(request, "location");
    const char *app_text = xpc_dictionary_get_string(request, "app");
    const char *vm_root = xpc_dictionary_get_string(request, "vm_root");
    const char *serial_spec = xpc_dictionary_get_string(request, "serial");
    const char *allow_storage = xpc_dictionary_get_string(request, "allow_storage");
    int64_t owner = xpc_dictionary_get_int64(request, "owner");
    int64_t qemu = xpc_dictionary_get_int64(request, "qemu");

    uint32_t vid = 0, pid = 0, location = 0;
    if (!version || strcmp(version, "1") != 0 || !vid_text || !pid_text || !loc_text || !app_text ||
        !parse_hex_u32(vid_text, &vid) || !parse_hex_u32(pid_text, &pid) || !parse_hex_u32(loc_text, &location) ||
        !usb_validate_device_ids(vid, pid, location) ||
        owner <= 1 || owner > INT_MAX || qemu <= 1 || qemu > INT_MAX ||
        !valid_vm_root(vm_root, uid) ||
        (allow_storage && strcmp(allow_storage, "0") != 0 && strcmp(allow_storage, "1") != 0)) {
        return "Invalid USB passthrough request.";
    }
    if (serial_spec && *serial_spec && strcmp(serial_spec, "none") != 0) {
        char decoded[129];
        if (strncmp(serial_spec, "hex:", 4) != 0 ||
            !usb_decode_hex_serial(serial_spec + 4, decoded, sizeof(decoded))) {
            return "Invalid USB serial identity.";
        }
    }

    char *end = NULL;
    long app_pid = strtol(app_text, &end, 10);
    if (!*app_text || *end || app_pid <= 1 || app_pid > INT_MAX) {
        return "Invalid application identity.";
    }
    if (!valid_owner_chain(xpc_connection_get_pid(peer), (pid_t)owner, (pid_t)app_pid, uid)) {
        return "The USB request does not belong to this app launch.";
    }
    if (!matches_executable((pid_t)qemu, uid, qemu_path)) {
        return "The USB target is not this app's QEMU process.";
    }

    int qemu_fd = xpc_dictionary_dup_fd(request, "socket");
    int status_fd = xpc_dictionary_dup_fd(request, "status");
    if (qemu_fd < 0 || status_fd < 0) {
        if (qemu_fd >= 0) close(qemu_fd);
        if (status_fd >= 0) close(status_fd);
        return "Missing USB channel descriptor.";
    }
    struct stat sock_info, pipe_info;
    pid_t peer_pid = 0;
    socklen_t peer_len = sizeof(peer_pid);
    bool fds_valid = fstat(qemu_fd, &sock_info) == 0 && S_ISSOCK(sock_info.st_mode) &&
        getsockopt(qemu_fd, SOL_LOCAL, LOCAL_PEERPID, &peer_pid, &peer_len) == 0 &&
        peer_pid == (pid_t)qemu &&
        fstat(status_fd, &pipe_info) == 0 && S_ISFIFO(pipe_info.st_mode);
    if (!fds_valid) {
        close(qemu_fd);
        close(status_fd);
        return "The USB channel does not connect to this VM's QEMU process.";
    }

    int device_class = 0;
    bool built_in = false, non_removable = false;
    char iokit_serial[160] = {0};
    if (!usb_iokit_inspect_location(location, (uint16_t)vid, (uint16_t)pid,
                                    &device_class, &built_in, &non_removable,
                                    iokit_serial, sizeof(iokit_serial))) {
        close(qemu_fd);
        close(status_fd);
        return "The selected USB device is not connected at that port.";
    }
    if (serial_spec && *serial_spec && !usb_serial_matches_spec(iokit_serial, serial_spec)) {
        close(qemu_fd);
        close(status_fd);
        return "A different USB device is connected at that port.";
    }
    uint32_t boot_locs[16] = {0}, vm_locs[16] = {0};
    size_t boot_count = 0, vm_count = 0;
    if (!usb_iokit_backing_locations_for_path("/", boot_locs, 16, &boot_count) ||
        (vm_root && *vm_root && !usb_iokit_backing_locations_for_path(vm_root, vm_locs, 16, &vm_count))) {
        close(qemu_fd);
        close(status_fd);
        return "Could not verify protected Mac or VM disks before attaching this USB device.";
    }
    int safety = usb_safety_check_properties_multi(
        device_class, built_in, non_removable, location,
        boot_locs, boot_count, vm_locs, vm_count
    );
    if (safety != USB_SAFETY_OK) {
        close(qemu_fd);
        close(status_fd);
        return usb_safety_reason(safety);
    }

    reap_finished_session();
    if (usb_removal_pending(&removal_pipe)) {
        close(qemu_fd);
        close(status_fd);
        return "USB helper is stopping for removal or repair.";
    }
    if (session_pid > 0 && active_qemu_pid > 0 && active_qemu_pid != (pid_t)qemu) {
        close(qemu_fd);
        close(status_fd);
        return "USB helper is already sharing a device with another Omarchy VM.";
    }
    if (session_pid > 0) {
        stop_active_session();
    }

    char stage[PATH_MAX];
    strcpy(stage, "/private/tmp/omarchy-usb.XXXXXX");
    if (!mkdtemp(stage)) {
        close(qemu_fd);
        close(status_fd);
        return "Cannot create the private USB helper session.";
    }
    int directory = open(stage, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    bool prepared = directory >= 0 && copy_verified("omarchy-usb-server", SERVER_SHA256, directory, "server");
    if (directory >= 0) close(directory);
    if (!prepared) {
        cleanup_stage(stage);
        close(qemu_fd);
        close(status_fd);
        return "The bundled USB server failed verification.";
    }

    char executable[PATH_MAX];
    char vid_arg[16], pid_arg[16], loc_arg[16], owner_arg[32], qemu_arg[32];
    snprintf(executable, sizeof(executable), "%s/server", stage);
    snprintf(vid_arg, sizeof(vid_arg), "0x%04x", vid);
    snprintf(pid_arg, sizeof(pid_arg), "0x%04x", pid);
    snprintf(loc_arg, sizeof(loc_arg), "0x%08x", location);
    snprintf(owner_arg, sizeof(owner_arg), "%lld", owner);
    snprintf(qemu_arg, sizeof(qemu_arg), "%lld", qemu);

    char *args[24];
    int argc = 0;
    args[argc++] = executable;
    args[argc++] = "--fd"; args[argc++] = "3";
    args[argc++] = "--status-fd"; args[argc++] = "4";
    args[argc++] = "--vid"; args[argc++] = vid_arg;
    args[argc++] = "--pid"; args[argc++] = pid_arg;
    args[argc++] = "--location"; args[argc++] = loc_arg;
    args[argc++] = "--owner-pid"; args[argc++] = owner_arg;
    args[argc++] = "--qemu-pid"; args[argc++] = qemu_arg;
    args[argc++] = "--detach"; args[argc++] = "1";
    args[argc++] = "--allow-storage"; args[argc++] = (char *)(allow_storage ? allow_storage : "1");
    if (serial_spec && *serial_spec) {
        args[argc++] = "--serial";
        args[argc++] = (char *)serial_spec;
    }
    if (vm_root && *vm_root) {
        args[argc++] = "--vm-root";
        args[argc++] = (char *)vm_root;
    }
    args[argc] = NULL;

    // Move both FDs above 4 first so dup2(qemu_fd, 3) can never clobber status_fd.
    if (qemu_fd < 5) {
        int moved = fcntl(qemu_fd, F_DUPFD_CLOEXEC, 5);
        close(qemu_fd);
        if (moved < 0) {
            close(status_fd);
            cleanup_stage(stage);
            return "Cannot prepare the USB channel descriptor.";
        }
        qemu_fd = moved;
    }
    if (status_fd < 5) {
        int moved = fcntl(status_fd, F_DUPFD_CLOEXEC, 5);
        close(status_fd);
        if (moved < 0) {
            close(qemu_fd);
            cleanup_stage(stage);
            return "Cannot prepare the USB status descriptor.";
        }
        status_fd = moved;
    }

    char *environment[] = {"PATH=/usr/bin:/bin", NULL};
    posix_spawn_file_actions_t actions;
    posix_spawn_file_actions_init(&actions);
    posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0);
    posix_spawn_file_actions_addopen(&actions, STDOUT_FILENO, "/dev/null", O_WRONLY, 0);
    posix_spawn_file_actions_adddup2(&actions, qemu_fd, 3);
    posix_spawn_file_actions_adddup2(&actions, status_fd, 4);
    posix_spawn_file_actions_addclose(&actions, qemu_fd);
    posix_spawn_file_actions_addclose(&actions, status_fd);

    posix_spawnattr_t attributes;
    int error = posix_spawnattr_init(&attributes);
    if (!error) {
        error = posix_spawnattr_setflags(&attributes, POSIX_SPAWN_SETPGROUP);
        if (!error) error = posix_spawnattr_setpgroup(&attributes, 0);
        if (!error) error = posix_spawn(&session_pid, executable, &actions, &attributes, args, environment);
        posix_spawnattr_destroy(&attributes);
    }
    posix_spawn_file_actions_destroy(&actions);
    close(qemu_fd);
    close(status_fd);

    if (error) {
        session_pid = -1;
        cleanup_stage(stage);
        return "The bundled USB server could not start.";
    }
    snprintf(active_stage, sizeof(active_stage), "%s", stage);
    active_qemu_pid = (pid_t)qemu;
    active_peer = peer;
    return NULL;
}

static bool locate(void) {
    char executable[PATH_MAX], location[PATH_MAX];
    uint32_t size = sizeof(executable);
    if (_NSGetExecutablePath(executable, &size)) return false;
    char *slash = strrchr(executable, '/');
    if (!slash) return false;
    *slash = 0;
    return snprintf(helper, sizeof(helper), "%s/omarchy-vm-helper", executable) < (int)sizeof(helper) &&
        snprintf(location, sizeof(location), "%s/%s", executable, USB_RESOURCES) < (int)sizeof(location) &&
        realpath(location, resources) &&
        snprintf(qemu_path, sizeof(qemu_path), "%s/runtime/bin/Try Omarchy", resources) < (int)sizeof(qemu_path);
}

static bool client_matches(void) {
    char client[PATH_MAX];
    if (snprintf(client, sizeof(client), "%s/usb/omarchy-usb-client", resources) >= (int)sizeof(client)) return false;
    CFURLRef url = CFURLCreateFromFileSystemRepresentation(NULL, (const UInt8 *)client, (CFIndex)strlen(client), false);
    SecStaticCodeRef code = NULL;
    SecRequirementRef requirement = NULL;
    bool valid = url &&
        SecStaticCodeCreateWithPath(url, kSecCSDefaultFlags, &code) == errSecSuccess &&
        SecRequirementCreateWithString(CFSTR(CLIENT_REQUIREMENT), kSecCSDefaultFlags, &requirement) == errSecSuccess &&
        SecStaticCodeCheckValidity(code, kSecCSDefaultFlags, requirement) == errSecSuccess;
    if (requirement) CFRelease(requirement);
    if (code) CFRelease(code);
    if (url) CFRelease(url);
    return valid;
}

static int check(void) {
    const char *problem = NULL;
    if (access(helper, X_OK)) {
        problem = "The helper is not beside the daemon.";
    } else if (!usb_matches_payload(resources, "omarchy-usb-server", SERVER_SHA256)) {
        problem = "The USB server differs from the one this daemon was built with.";
    } else if (!client_matches()) {
        problem = "The USB client does not satisfy the daemon's requirement: " CLIENT_REQUIREMENT;
    }
    if (problem) {
        fprintf(stderr, "omarchy-usb-daemon: %s\n", problem);
        return 1;
    }
    printf("%s\n", USB_SERVICE_NAME);
    return 0;
}

int main(int argc, char **argv) {
    bool checking = argc == 2 && !strcmp(argv[1], "check");
    if (!locate()) {
        if (checking) fprintf(stderr, "omarchy-usb-daemon: The USB runtime is not at %s beside the daemon.\n", USB_RESOURCES);
        return 1;
    }
    if (checking) return check();
    if (argc != 1 || geteuid() != 0) return 1;

    signal(SIGTERM, SIG_IGN);
    termination = dispatch_source_create(DISPATCH_SOURCE_TYPE_SIGNAL, SIGTERM, 0, dispatch_get_main_queue());
    dispatch_source_set_event_handler(termination, ^{
        stop_active_session();
        exit(0);
    });
    dispatch_resume(termination);

    xpc_connection_t listener = xpc_connection_create_mach_service(
        USB_SERVICE_NAME, dispatch_get_main_queue(), XPC_CONNECTION_MACH_SERVICE_LISTENER);
    if (xpc_connection_set_peer_code_signing_requirement(listener, CLIENT_REQUIREMENT)) return 1;
    xpc_connection_set_event_handler(listener, ^(xpc_object_t peer) {
        if (xpc_get_type(peer) != XPC_TYPE_CONNECTION) return;
        xpc_connection_set_target_queue(peer, dispatch_get_main_queue());
        xpc_connection_set_event_handler(peer, ^(xpc_object_t event) {
            if (xpc_get_type(event) == XPC_TYPE_ERROR) {
                if (active_peer == peer) stop_active_session();
                return;
            }
            if (xpc_get_type(event) != XPC_TYPE_DICTIONARY) return;
            xpc_object_t reply = xpc_dictionary_create_reply(event);
            if (!reply) return;
            const char *operation = xpc_dictionary_get_string(event, "operation");
            const char *error = NULL;
            if (operation && !strcmp(operation, "start")) {
                error = start_session(peer, event);
            } else if (operation && !strcmp(operation, "stop")) {
                if (active_peer == peer) stop_active_session();
            } else if (operation && !strcmp(operation, "reserve-removal")) {
                pid_t owner = xpc_dictionary_get_int64(event, "owner");
                if (!valid_owner_chain(xpc_connection_get_pid(peer), owner, owner, xpc_connection_get_euid(peer))) {
                    error = "Only the bundled app can reserve USB helper removal.";
                } else {
                    reap_finished_session();
                    bool active = session_pid > 0;
                    bool reserved = usb_reserve_removal(&removal_pipe, active, event);
                    xpc_dictionary_set_bool(reply, "active", active);
                    xpc_dictionary_set_bool(reply, "reserved", reserved);
                }
            } else if (operation && !strcmp(operation, "ping")) {
                reap_finished_session();
                xpc_dictionary_set_bool(reply, "active", session_pid > 0);
            } else {
                error = "Unsupported USB operation.";
            }
            if (error) {
                xpc_dictionary_set_string(reply, "error", error);
            } else {
                xpc_dictionary_set_string(reply, "resources", resources);
                xpc_dictionary_set_string(reply, "server_sha256", SERVER_SHA256);
            }
            xpc_connection_send_message(peer, reply);
            xpc_release(reply);
        });
        xpc_connection_resume(peer);
    });
    xpc_connection_resume(listener);
    dispatch_main();
}
