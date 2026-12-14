#include <errno.h>
#include <fcntl.h>
#include <ifaddrs.h>
#include <libproc.h>
#include <limits.h>
#include <net/if.h>
#include <netinet/in.h>
#include <signal.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/file.h>
#include <sys/ioctl.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/sysctl.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>
#include <vmnet/vmnet.h>

/* Same commands and member flag as xnu if_bridgevar.h. -private is not in ifconfig. */
#define BRIDGE_GET_FLAGS 2
#define BRIDGE_SET_FLAGS 3
#define BRIDGE_PRIVATE 0x0800
#define VMENET_LIMIT 128

#pragma pack(push, 4)
struct bridge_member {
    char name[IFNAMSIZ];
    uint32_t flags;
    uint32_t stpflags;
    uint32_t path_cost;
    uint8_t port, priority, proto, role, state;
    uint32_t addr_count, addr_max, addr_exceeded;
    uint8_t pad[32];
};
#pragma pack(pop)

struct name_list {
    char names[VMENET_LIMIT][IFNAMSIZ];
    size_t count;
};

static volatile sig_atomic_t stopping;
static const char *compatibility_key = "net.link.bridge.use_dhcp_xid";
static void stop(int value) { (void)value; stopping = 1; }
static bool process_info(pid_t pid, struct proc_bsdinfo *info) {
    return proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, info, sizeof(*info)) == sizeof(*info);
}
static bool same_process(pid_t pid, const struct proc_bsdinfo *original) {
    struct proc_bsdinfo current;
    return process_info(pid, &current) && current.pbi_status != 5 &&
        current.pbi_uid == original->pbi_uid &&
        current.pbi_start_tvsec == original->pbi_start_tvsec &&
        current.pbi_start_tvusec == original->pbi_start_tvusec;
}
static pid_t parse_pid(const char *text) {
    char *end;
    long result = strtol(text, &end, 10);
    return *text && !*end && result > 1 && result <= INT_MAX ? (pid_t)result : -1;
}
static void marker(int directory, const char *name, const char *value) {
    int fd = openat(directory, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0644);
    if (fd >= 0) { (void)write(fd, value, strlen(value)); close(fd); }
}
static bool change_setting(int value) {
    return sysctlbyname(compatibility_key, NULL, NULL, &value, sizeof(value)) == 0;
}
static void terminate(pid_t child) {
    if (child < 1) return;
    kill(child, SIGTERM);
    for (int i = 0; i < 50; ++i) {
        if (waitpid(child, NULL, WNOHANG) == child) return;
        usleep(100000);
    }
    kill(child, SIGKILL);
    (void)waitpid(child, NULL, 0);
}
/* Caller pattern allows 32 characters; ifconfig and IFNAMSIZ stop at 15. */
static bool safe_name(const char *name) {
    size_t length;
    if (!name || (length = strlen(name)) == 0 || length >= IFNAMSIZ || length > 32) return false;
    if (!((name[0] >= 'A' && name[0] <= 'Z') || (name[0] >= 'a' && name[0] <= 'z'))) return false;
    for (size_t i = 1; i < length; ++i) {
        char c = name[i];
        if (!((c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9'))) return false;
    }
    return true;
}
static bool vmenet_name(const char *name) {
    if (!safe_name(name) || !strncmp(name, "en", 2)) return false;
    if (strncmp(name, "vmenet", 6) || !name[6]) return false;
    for (const char *p = name + 6; *p; ++p) if (*p < '0' || *p > '9') return false;
    return true;
}
static bool remember(struct name_list *list, const char *name) {
    if (strlen(name) >= IFNAMSIZ) return false;
    for (size_t i = 0; i < list->count; ++i) if (!strcmp(list->names[i], name)) return true;
    if (list->count >= VMENET_LIMIT) return false;
    memcpy(list->names[list->count], name, strlen(name) + 1);
    list->count++;
    return true;
}
static bool list_vmenets(struct name_list *list) {
    struct ifaddrs *addrs = NULL;
    list->count = 0;
    if (getifaddrs(&addrs)) return false;
    bool ok = true;
    for (struct ifaddrs *ifa = addrs; ifa && ok; ifa = ifa->ifa_next) {
        if (!ifa->ifa_addr || ifa->ifa_addr->sa_family != AF_LINK) continue;
        if (strncmp(ifa->ifa_name, "vmenet", 6)) continue;
        ok = remember(list, ifa->ifa_name);
    }
    freeifaddrs(addrs);
    return ok;
}
static bool bridge_named(const char *name, bool *is_bridge);
static bool list_bridges(struct name_list *list) {
    struct ifaddrs *addrs = NULL;
    list->count = 0;
    if (getifaddrs(&addrs)) return false;
    bool ok = true;
    for (struct ifaddrs *ifa = addrs; ifa && ok; ifa = ifa->ifa_next) {
        bool is_bridge = false;
        if (!ifa->ifa_addr || ifa->ifa_addr->sa_family != AF_LINK) continue;
        if (!bridge_named(ifa->ifa_name, &is_bridge)) ok = false;
        else if (is_bridge) ok = remember(list, ifa->ifa_name);
    }
    freeifaddrs(addrs);
    return ok;
}
static bool name_known(const struct name_list *list, const char *name) {
    for (size_t i = 0; i < list->count; ++i) if (!strcmp(list->names[i], name)) return true;
    return false;
}
static bool interface_ready(const char *name) {
    struct ifaddrs *addrs = NULL;
    bool up = false, has_ipv4 = false;
    if (getifaddrs(&addrs)) return false;
    for (struct ifaddrs *ifa = addrs; ifa; ifa = ifa->ifa_next) {
        if (!ifa->ifa_name || strcmp(ifa->ifa_name, name)) continue;
        if (ifa->ifa_flags & IFF_UP) up = true;
        if (ifa->ifa_addr && ifa->ifa_addr->sa_family == AF_INET) has_ipv4 = true;
    }
    freeifaddrs(addrs);
    return up && has_ipv4;
}
static bool subnet_in_use(const struct ifaddrs *addrs, uint32_t network) {
    for (const struct ifaddrs *ifa = addrs; ifa; ifa = ifa->ifa_next) {
        if (!ifa->ifa_addr || ifa->ifa_addr->sa_family != AF_INET) continue;
        struct sockaddr_in address;
        memcpy(&address, ifa->ifa_addr, sizeof(address));
        uint32_t host = ntohl(address.sin_addr.s_addr);
        uint32_t mask = 0xffffff00u;
        if (ifa->ifa_netmask && ifa->ifa_netmask->sa_family == AF_INET) {
            struct sockaddr_in netmask;
            memcpy(&netmask, ifa->ifa_netmask, sizeof(netmask));
            uint32_t value = ntohl(netmask.sin_addr.s_addr);
            if (value) mask = value;
        }
        uint32_t existing = host & mask;
        if ((network & mask) == existing || (existing & 0xffffff00u) == network) return true;
    }
    return false;
}
static bool pick_private_slash24(const struct ifaddrs *addrs, int first, int second_hi, int second_lo, char *gateway, size_t size, uint32_t *gateway_addr) {
    for (int second = second_hi; second >= second_lo; --second) {
        for (int third = 254; third >= 0; --third) {
            uint32_t network = ((uint32_t)first << 24) | ((uint32_t)second << 16) | ((uint32_t)third << 8);
            if (subnet_in_use(addrs, network)) continue;
            int written = snprintf(gateway, size, "%d.%d.%d.1", first, second, third);
            if (written > 0 && (size_t)written < size) {
                *gateway_addr = network | 1u;
                return true;
            }
            return false;
        }
    }
    return false;
}
/* vmnet_start_address_key requires an RFC 1918 range; choose an unused /24 so
   host mode gets a fresh temporary bridge without colliding with host subnets. */
static bool choose_host_gateway(char *gateway, size_t size, uint32_t *gateway_addr) {
    struct ifaddrs *addrs = NULL;
    if (getifaddrs(&addrs)) return false;
    bool found = pick_private_slash24(addrs, 172, 31, 16, gateway, size, gateway_addr) ||
        pick_private_slash24(addrs, 192, 168, 168, gateway, size, gateway_addr) ||
        pick_private_slash24(addrs, 10, 254, 0, gateway, size, gateway_addr);
    freeifaddrs(addrs);
    return found;
}
/* getifaddrs reports bridges as IFT_ETHER. A bridge driver answers
   BRIDGE_GET_FLAGS for a zeroed member struct with ENOENT, whereas non-bridge
   drivers fail with EOPNOTSUPP, ENOTTY, or EINVAL. */
static bool bridge_named(const char *name, bool *is_bridge) {
    *is_bridge = false;
    if (!safe_name(name)) return true;
    int fd = socket(AF_INET, SOCK_DGRAM, 0);
    if (fd < 0) return false;
    struct bridge_member probe;
    memset(&probe, 0, sizeof(probe));
    struct ifdrv request;
    memset(&request, 0, sizeof(request));
    bool copied = strlcpy(request.ifd_name, name, sizeof(request.ifd_name)) < sizeof(request.ifd_name);
    request.ifd_cmd = BRIDGE_GET_FLAGS;
    request.ifd_len = sizeof(probe);
    request.ifd_data = &probe;
    int rc = copied ? ioctl(fd, SIOCGDRVSPEC, &request) : -1;
    int error = errno;
    close(fd);
    if (!copied) return false;
    *is_bridge = rc == 0 || error == ENOENT;
    return true;
}
static bool bridge_command(const char *bridge, unsigned long command, void *data, size_t length, bool set) {
    int fd = socket(AF_INET, SOCK_DGRAM, 0);
    if (fd < 0) return false;
    struct ifdrv request;
    memset(&request, 0, sizeof(request));
    bool ok = strlcpy(request.ifd_name, bridge, sizeof(request.ifd_name)) < sizeof(request.ifd_name);
    request.ifd_cmd = command;
    request.ifd_len = length;
    request.ifd_data = data;
    if (ok) ok = ioctl(fd, set ? SIOCSDRVSPEC : SIOCGDRVSPEC, &request) == 0;
    int error = errno;
    close(fd);
    errno = error;
    return ok;
}
/* 1 member, 0 not a member, -1 inspection failed. */
static int member_of(const char *bridge, const char *member) {
    struct bridge_member request;
    memset(&request, 0, sizeof(request));
    if (strlcpy(request.name, member, sizeof(request.name)) >= sizeof(request.name)) return -1;
    if (bridge_command(bridge, BRIDGE_GET_FLAGS, &request, sizeof(request), false)) return 1;
    return errno == ENOENT ? 0 : -1;
}
static bool run_ifconfig(const char *bridge, const char *operation, const char *member) {
    pid_t pid = fork();
    if (pid < 0) return false;
    if (pid == 0) {
        signal(SIGTERM, SIG_DFL); signal(SIGINT, SIG_DFL); signal(SIGHUP, SIG_DFL);
        char *args[] = {"/sbin/ifconfig", (char *)bridge, (char *)operation, (char *)member, NULL};
        char *envp[] = {NULL};
        execve("/sbin/ifconfig", args, envp);
        _exit(127);
    }
    int status = 0;
    pid_t got;
    do got = waitpid(pid, &status, 0); while (got < 0 && errno == EINTR);
    return got == pid && WIFEXITED(status) && WEXITSTATUS(status) == 0;
}
static bool clear_private(const char *bridge, const char *member) {
    struct bridge_member request;
    memset(&request, 0, sizeof(request));
    if (strlcpy(request.name, member, sizeof(request.name)) >= sizeof(request.name)) return false;
    if (!bridge_command(bridge, BRIDGE_GET_FLAGS, &request, sizeof(request), false)) return false;
    if (!(request.flags & BRIDGE_PRIVATE)) return true;
    request.flags &= ~BRIDGE_PRIVATE;
    if (!bridge_command(bridge, BRIDGE_SET_FLAGS, &request, sizeof(request), true)) return false;
    memset(&request, 0, sizeof(request));
    if (strlcpy(request.name, member, sizeof(request.name)) >= sizeof(request.name)) return false;
    if (!bridge_command(bridge, BRIDGE_GET_FLAGS, &request, sizeof(request), false)) return false;
    return (request.flags & BRIDGE_PRIVATE) == 0;
}
/* 1 found, 0 not ready yet, -1 inspection failed or ambiguous. Identify this
   child's temporary host bridge by the unique gateway /24 chosen for it. */
static int find_host_bridge(const struct name_list *bridges_before, const char *user_bridge, uint32_t expected_gateway, char *owner, size_t owner_size) {
    struct ifaddrs *addrs = NULL;
    size_t matches = 0;
    bool ok = true;
    owner[0] = 0;
    if (getifaddrs(&addrs)) {
        fprintf(stderr, "Could not list host interfaces.\n");
        return -1;
    }
    for (struct ifaddrs *ifa = addrs; ifa && ok; ifa = ifa->ifa_next) {
        if (!ifa->ifa_name || !ifa->ifa_addr || ifa->ifa_addr->sa_family != AF_INET) continue;
        if (!ifa->ifa_netmask || ifa->ifa_netmask->sa_family != AF_INET) continue;
        if (!strcmp(ifa->ifa_name, user_bridge) || name_known(bridges_before, ifa->ifa_name)) continue;
        struct sockaddr_in address, netmask;
        memcpy(&address, ifa->ifa_addr, sizeof(address));
        memcpy(&netmask, ifa->ifa_netmask, sizeof(netmask));
        if (ntohl(address.sin_addr.s_addr) != expected_gateway || ntohl(netmask.sin_addr.s_addr) != 0xffffff00u) continue;
        bool is_bridge = false;
        if (!bridge_named(ifa->ifa_name, &is_bridge)) { ok = false; break; }
        if (!is_bridge) continue;
        if (matches && !strcmp(owner, ifa->ifa_name)) continue;
        if (!matches && strlcpy(owner, ifa->ifa_name, owner_size) >= owner_size) { ok = false; break; }
        matches++;
    }
    freeifaddrs(addrs);
    if (!ok) {
        fprintf(stderr, "Could not inspect temporary host bridges.\n");
        return -1;
    }
    if (!matches) return 0;
    if (matches != 1) {
        fprintf(stderr, "Expected one temporary host bridge, found %zu.\n", matches);
        return -1;
    }
    return 1;
}
/* 1 moved, 0 not on a bridge yet, -1 do not continue. Only a vmenet attached
   solely to this child's temporary host bridge is moved. */
static int move_vmenet(const char *user_bridge, const char *expected_owner, const char *member, const struct name_list *bridges_before, char *added) {
    char owner[IFNAMSIZ];
    struct name_list bridges = {0};
    size_t matches = 0;
    added[0] = 0;
    if (!vmenet_name(member)) {
        fprintf(stderr, "Refusing to move %s.\n", member); return -1;
    }
    if (!safe_name(expected_owner) || name_known(bridges_before, expected_owner) || !strcmp(expected_owner, user_bridge)) {
        fprintf(stderr, "Refusing bridge name %s.\n", expected_owner); return -1;
    }
    if (!list_bridges(&bridges)) {
        fprintf(stderr, "Could not list bridges.\n"); return -1;
    }
    for (size_t i = 0; i < bridges.count; ++i) {
        int membership = member_of(bridges.names[i], member);
        if (membership < 0) { fprintf(stderr, "Could not inspect %s.\n", bridges.names[i]); return -1; }
        if (!membership) continue;
        if (!matches) memcpy(owner, bridges.names[i], IFNAMSIZ);
        matches++;
    }
    if (!matches) return 0;
    if (matches != 1) {
        fprintf(stderr, "%s is a member of %zu bridges; expected one.\n", member, matches);
        return -1;
    }
    if (strcmp(owner, expected_owner)) {
        fprintf(stderr, "Refusing to take %s from %s; expected %s.\n", member, owner, expected_owner);
        return -1;
    }
    if (!run_ifconfig(owner, "deletem", member)) {
        fprintf(stderr, "Could not remove %s from %s.\n", member, owner); return -1;
    }
    if (!run_ifconfig(user_bridge, "addm", member)) {
        fprintf(stderr, "Could not add %s to %s.\n", member, user_bridge);
        if (!run_ifconfig(owner, "addm", member))
            fprintf(stderr, "Could not put %s back on %s.\n", member, owner);
        return -1;
    }
    memcpy(added, member, strlen(member) + 1);
    if (!clear_private(user_bridge, member)) {
        fprintf(stderr, "Could not clear the private flag on %s.\n", member); return -1;
    }
    /* man ifconfig: "learn interface" and "discover interface", not "learning". */
    if (!run_ifconfig(user_bridge, "learn", member) || !run_ifconfig(user_bridge, "discover", member)) {
        fprintf(stderr, "Could not set learning and discover on %s.\n", member); return -1;
    }
    return 1;
}

int main(int argc, char **argv) {
    if (argc == 2 && !strcmp(argv[1], "--interfaces")) {
        xpc_object_t list = vmnet_copy_shared_interface_list();
        if (!list) return 1;
        for (size_t i = 0; i < xpc_array_get_count(list); ++i)
            puts(xpc_array_get_string(list, i));
        xpc_release(list);
        return 0;
    }
    bool join_requested = argc == 9 && !strcmp(argv[8], "join");
    if (!(argc == 8 || join_requested) || strcmp(argv[1], "run") || geteuid() != 0) return 64;
    const char *stage = argv[2], *interface = argv[3], *stop_path = argv[6];
    bool compatibility = !strcmp(argv[7], "1");
    if (!compatibility && strcmp(argv[7], "0")) return 64;
    if (join_requested && compatibility) return 64;
    if (strncmp(stage, "/private/tmp/omarchy-network.", 29) || strchr(stage + 29, '/')) return 64;
    int directory = open(stage, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    struct stat statbuf;
    if (directory < 0 || fstat(directory, &statbuf) || statbuf.st_uid != 0 || (statbuf.st_mode & 022)) return 1;
    int result = 1, lock = -1, previous = -1;
    bool changed = false, joining = false;
    pid_t child = -1;
    pid_t owner = parse_pid(argv[4]), app = parse_pid(argv[5]);
    struct proc_bsdinfo owner_info, app_info;
    struct name_list bridges_before = {0};
    char added[IFNAMSIZ] = {0};
    if (owner < 0 || app < 0 || !process_info(owner, &owner_info) ||
        !process_info(app, &app_info) || !owner_info.pbi_uid || owner_info.pbi_uid != app_info.pbi_uid) {
        fprintf(stderr, "The launching application is no longer available.\n"); goto finish;
    }
    signal(SIGTERM, stop); signal(SIGINT, stop); signal(SIGHUP, stop);
    signal(SIGPIPE, SIG_IGN);
    char helper[PATH_MAX], socket_path[PATH_MAX], interface_argument[128];
    if (snprintf(helper, sizeof(helper), "%s/socket_vmnet", stage) >= (int)sizeof(helper) ||
        snprintf(socket_path, sizeof(socket_path), "%s/network.sock", stage) >= (int)sizeof(socket_path) ||
        snprintf(interface_argument, sizeof(interface_argument), "--vmnet-interface=%s", interface) >= (int)sizeof(interface_argument)) goto finish;
    lock = open("/private/var/run/try-omarchy-network.lock", O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0600);
    if (lock < 0 || fstat(lock, &statbuf) || !S_ISREG(statbuf.st_mode) || statbuf.st_uid != 0 ||
        statbuf.st_nlink != 1 || (statbuf.st_mode & 077) || flock(lock, LOCK_EX | LOCK_NB)) {
        fprintf(stderr, "Another bridged Try Omarchy session is active, or its lock is unavailable.\n"); goto finish;
    }
    if (join_requested) {
        bool is_bridge = false;
        if (!safe_name(interface) || !bridge_named(interface, &is_bridge) || !is_bridge || !interface_ready(interface)) {
            fprintf(stderr, "That network is not an active bridge on this Mac. Omarchy will not use another adapter.\n");
            goto finish;
        }
        joining = true;
    }
    /* Restore a Wi-Fi compatibility value left by a crashed bridged session.
       Join never changes the sysctl itself. */
    char pending[4] = {0};
    ssize_t count = pread(lock, pending, sizeof(pending), 0);
    if (count < 0) goto finish;
    if (count) {
        if (count != 2 || pending[1] != '\n' || (pending[0] != '0' && pending[0] != '1') ||
            !change_setting(pending[0] - '0') || ftruncate(lock, 0) || fsync(lock)) {
            fprintf(stderr, "Cannot restore the previous Wi-Fi compatibility setting.\n"); goto finish;
        }
    }
    if (!joining && compatibility) {
        size_t length = sizeof(previous);
        if (sysctlbyname(compatibility_key, &previous, &length, NULL, 0)) {
            if (errno != ENOENT) { perror("Read Wi-Fi compatibility"); goto finish; }
        } else {
            if (length != sizeof(previous) || (previous != 0 && previous != 1)) goto finish;
            if (previous == 1) {
                if (pwrite(lock, "1\n", 2, 0) != 2 || fsync(lock)) goto finish;
                changed = true;
                if (!change_setting(0)) { perror("Enable Wi-Fi compatibility"); goto finish; }
            }
        }
    }
    char gateway_argument[64] = {0};
    uint32_t host_gateway = 0;
    if (joining) {
        char gateway[32];
        if (!choose_host_gateway(gateway, sizeof(gateway), &host_gateway) ||
            snprintf(gateway_argument, sizeof(gateway_argument), "--vmnet-gateway=%s", gateway) >= (int)sizeof(gateway_argument)) {
            fprintf(stderr, "Could not choose a temporary host network address.\n"); goto finish;
        }
    }
    if (joining && !list_bridges(&bridges_before)) {
        fprintf(stderr, "Could not list bridges.\n"); goto finish;
    }
    child = fork();
    if (child < 0) goto finish;
    if (child == 0) {
        close(lock); close(directory);
        if (joining)
            execl(helper, helper, "--vmnet-mode=host", gateway_argument,
                "--vmnet-mask=255.255.255.0", socket_path, (char *)NULL);
        else
            execl(helper, helper, "--vmnet-mode=bridged", interface_argument, socket_path, (char *)NULL);
        _exit(127);
    }
    bool ready = false, temp_bridge_seen = false;
    struct timespec started, now;
    clock_gettime(CLOCK_MONOTONIC, &started);
    while (!stopping && same_process(owner, &owner_info) && same_process(app, &app_info) && access(stop_path, F_OK)) {
        int status;
        if (waitpid(child, &status, WNOHANG) == child) {
            child = -1;
            fprintf(stderr, "The network helper exited unexpectedly.\n"); goto finish;
        }
        if (!ready && fstatat(directory, "network.sock", &statbuf, AT_SYMLINK_NOFOLLOW) == 0 && S_ISSOCK(statbuf.st_mode)) {
            bool settled = true;
            if (joining) {
                char temp_bridge[IFNAMSIZ] = {0};
                settled = false;
                /* socket_vmnet binds network.sock before vmnet creates the bridge and vmenet. */
                int bridge_found = find_host_bridge(&bridges_before, interface, host_gateway, temp_bridge, sizeof(temp_bridge));
                if (bridge_found < 0) goto finish;
                if (bridge_found == 1) {
                    struct name_list now_list;
                    size_t found = 0;
                    char member[IFNAMSIZ] = {0};
                    temp_bridge_seen = true;
                    if (!list_vmenets(&now_list)) {
                        fprintf(stderr, "Could not list vmenet interfaces.\n"); goto finish;
                    }
                    for (size_t i = 0; i < now_list.count; ++i) {
                        int membership = member_of(temp_bridge, now_list.names[i]);
                        if (membership < 0) {
                            fprintf(stderr, "Could not inspect %s.\n", temp_bridge); goto finish;
                        }
                        if (!membership) continue;
                        if (!vmenet_name(now_list.names[i])) {
                            fprintf(stderr, "Refusing unexpected interface %s.\n", now_list.names[i]); goto finish;
                        }
                        if (!found) memcpy(member, now_list.names[i], IFNAMSIZ);
                        found++;
                    }
                    if (found > 1) {
                        fprintf(stderr, "Expected one vmenet interface on %s, found %zu.\n", temp_bridge, found); goto finish;
                    }
                    if (found == 1) {
                        int moved = move_vmenet(interface, temp_bridge, member, &bridges_before, added);
                        if (moved < 0) goto finish;
                        if (moved == 1) settled = true;
                    }
                }
            }
            if (settled) {
                if (fchownat(directory, "network.sock", owner_info.pbi_uid, -1, AT_SYMLINK_NOFOLLOW) ||
                    fchmodat(directory, "network.sock", 0600, 0)) goto finish;
                if (fchmod(directory, 0711)) goto finish;
                marker(directory, "ready", "ready\n");
                ready = true;
            }
        }
        clock_gettime(CLOCK_MONOTONIC, &now);
        if (!ready && now.tv_sec - started.tv_sec > 15) {
            fprintf(stderr, joining
                ? (temp_bridge_seen ? "No vmenet interface joined the temporary bridge.\n" : "The temporary host bridge did not appear.\n")
                : "The bridge did not become ready.\n");
            goto finish;
        }
        usleep(100000);
    }
    result = 0;
finish:
    if (added[0] && member_of(interface, added) == 1 && !run_ifconfig(interface, "deletem", added)) {
        fprintf(stderr, "Could not remove %s from %s.\n", added, interface);
        result = 1;
    }
    terminate(child);
    if (changed) {
        if (!change_setting(previous)) {
            fprintf(stderr, "Wi-Fi restoration failed. Restore %s to %d.\n", compatibility_key, previous);
            result = 1;
        } else if (ftruncate(lock, 0) || fsync(lock)) {
            fprintf(stderr, "Could not clear the Wi-Fi recovery record.\n"); result = 1;
        } else fprintf(stderr, "Wi-Fi compatibility restored.\n");
    }
    if (lock >= 0) close(lock);
    fchmod(directory, 0711);
    marker(directory, result ? "failed" : "done", result ? "failed\n" : "done\n");
    /* Leave a short window for the launcher to read the result and error log. */
    sleep(10);
    const char *files[] = {"network.sock", "link-state", "link-state.tmp", "ready", "done", "failed", "log", "socket_vmnet", "supervisor"};
    for (size_t i = 0; i < sizeof(files) / sizeof(files[0]); ++i) unlinkat(directory, files[i], 0);
    close(directory);
    rmdir(stage);
    return result;
}
