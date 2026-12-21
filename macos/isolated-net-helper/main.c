#include "dns_proxy.h"
#include "egress_policy.h"

#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <libslirp.h>
#include <limits.h>
#include <poll.h>
#include <signal.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/resource.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <time.h>
#include <unistd.h>

#define MAX_FRAME_SIZE 65536
#define TX_BUFFER_SIZE (256 * 1024)
#define MAX_SLIRP_SOCKETS 512
#define MAX_POLL_FDS 1024
#define HOST_NETS_REFRESH_NS (5ULL * 1000000000ULL)

struct helper_timer {
    SlirpTimerId id;
    void *cb_opaque;
    int64_t expire_ns;
    bool armed;
    struct helper_timer *next;
};

struct helper_state {
    Slirp *slirp;
    struct egress_host_nets host_nets;
    struct dns_proxy dns;
    struct helper_timer *timers;

    int listen_fd;
    int client_fd;
    bool client_accepted;
    char socket_path[PATH_MAX];
    pid_t parent_pid;

    uint8_t rx_buf[4 + MAX_FRAME_SIZE];
    size_t rx_len;

    uint8_t tx_buf[TX_BUFFER_SIZE];
    size_t tx_off;
    size_t tx_len;

    struct pollfd pollfds[MAX_POLL_FDS];
    nfds_t pollfd_count;
};

static volatile sig_atomic_t stop_requested = 0;

static void handle_signal(int sig) {
    (void)sig;
    stop_requested = 1;
}

static uint64_t monotonic_ns(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000000000ULL + (uint64_t)ts.tv_nsec;
}

static int set_nonblock_cloexec(int fd) {
    int flags = fcntl(fd, F_GETFL, 0);
    if (flags < 0 || fcntl(fd, F_SETFL, flags | O_NONBLOCK) < 0) {
        return -1;
    }
    if (fcntl(fd, F_SETFD, FD_CLOEXEC) < 0) {
        return -1;
    }
    return 0;
}

static bool flush_tx(struct helper_state *st) {
    if (st->client_fd < 0) {
        st->tx_off = 0;
        st->tx_len = 0;
        return true;
    }
    while (st->tx_len > 0) {
        ssize_t n = send(st->client_fd, st->tx_buf + st->tx_off, st->tx_len, MSG_DONTWAIT);
        if (n < 0 && errno == EINTR) {
            continue;
        }
        if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) {
            break;
        }
        if (n <= 0) {
            return false;
        }
        st->tx_off += (size_t)n;
        st->tx_len -= (size_t)n;
    }
    if (st->tx_len == 0) {
        st->tx_off = 0;
    }
    return true;
}

static void queue_frame_to_qemu(const uint8_t *frame, size_t len, void *opaque) {
    struct helper_state *st = opaque;
    if (st->client_fd < 0 || len == 0 || len > MAX_FRAME_SIZE) {
        return;
    }
    if (!flush_tx(st)) {
        stop_requested = 1;
        return;
    }
    /* Drop whole frames under backpressure, never partial stream frames. */
    if (len + 4 > sizeof(st->tx_buf) - st->tx_len) {
        return;
    }
    if (st->tx_off + st->tx_len + len + 4 > sizeof(st->tx_buf)) {
        memmove(st->tx_buf, st->tx_buf + st->tx_off, st->tx_len);
        st->tx_off = 0;
    }
    uint32_t hdr = htonl((uint32_t)len);
    uint8_t *dst = st->tx_buf + st->tx_off + st->tx_len;
    memcpy(dst, &hdr, 4);
    memcpy(dst + 4, frame, len);
    st->tx_len += len + 4;
    if (!flush_tx(st)) {
        stop_requested = 1;
    }
}

static slirp_ssize_t slirp_send_packet(const void *buf, size_t len, void *opaque) {
    queue_frame_to_qemu((const uint8_t *)buf, len, opaque);
    return (slirp_ssize_t)len;
}

static void slirp_guest_error(const char *msg, void *opaque) {
    (void)opaque;
    fprintf(stderr, "[isolated-net] guest error: %s\n", msg ? msg : "unknown");
}

static int64_t slirp_clock_get_ns(void *opaque) {
    (void)opaque;
    return (int64_t)monotonic_ns();
}

static void *slirp_timer_new_opaque(SlirpTimerId id, void *cb_opaque, void *opaque) {
    struct helper_state *st = opaque;
    struct helper_timer *t = calloc(1, sizeof(*t));
    if (!t) {
        return NULL;
    }
    t->id = id;
    t->cb_opaque = cb_opaque;
    t->next = st->timers;
    st->timers = t;
    return t;
}

static void slirp_timer_free(void *timer_ptr, void *opaque) {
    struct helper_state *st = opaque;
    struct helper_timer **cursor = &st->timers;
    while (*cursor) {
        if (*cursor == timer_ptr) {
            struct helper_timer *dead = *cursor;
            *cursor = dead->next;
            free(dead);
            return;
        }
        cursor = &(*cursor)->next;
    }
}

static void slirp_timer_mod(void *timer_ptr, int64_t expire_ms, void *opaque) {
    (void)opaque;
    struct helper_timer *t = timer_ptr;
    if (!t) {
        return;
    }
    t->expire_ns = expire_ms * 1000000LL;
    t->armed = true;
}

static void slirp_register_poll_socket(slirp_os_socket fd, void *opaque) {
    (void)fd;
    (void)opaque;
}

static void slirp_unregister_poll_socket(slirp_os_socket fd, void *opaque) {
    (void)fd;
    (void)opaque;
}

static void slirp_notify(void *opaque) {
    (void)opaque;
}

static int slirp_add_poll_cb(slirp_os_socket fd, int events, void *opaque) {
    struct helper_state *st = opaque;
    if (st->pollfd_count >= MAX_POLL_FDS) {
        return -1;
    }
    short pe = 0;
    if (events & SLIRP_POLL_IN) pe |= POLLIN;
    if (events & SLIRP_POLL_OUT) pe |= POLLOUT;
    if (events & SLIRP_POLL_PRI) pe |= POLLPRI;
    int idx = (int)st->pollfd_count++;
    st->pollfds[idx].fd = fd;
    st->pollfds[idx].events = pe;
    st->pollfds[idx].revents = 0;
    return idx;
}

static int slirp_get_revents_cb(int idx, void *opaque) {
    struct helper_state *st = opaque;
    if (idx < 0 || (nfds_t)idx >= st->pollfd_count) {
        return 0;
    }
    short r = st->pollfds[idx].revents;
    int out = 0;
    if (r & POLLIN) out |= SLIRP_POLL_IN;
    if (r & POLLOUT) out |= SLIRP_POLL_OUT;
    if (r & POLLPRI) out |= SLIRP_POLL_PRI;
    if (r & POLLERR) out |= SLIRP_POLL_ERR;
    if (r & POLLHUP) out |= SLIRP_POLL_HUP;
    return out;
}

static bool slirp_egress_filter_cb(const struct sockaddr *addr, socklen_t addrlen,
                                   int protocol, void *opaque) {
    struct helper_state *st = opaque;
    return egress_sockaddr_is_allowed(addr, addrlen, protocol, &st->host_nets);
}

static void run_timers(struct helper_state *st, uint64_t now_ns) {
    bool fired;
    do {
        fired = false;
        for (struct helper_timer *t = st->timers; t; t = t->next) {
            if (t->armed && t->expire_ns <= (int64_t)now_ns) {
                t->armed = false;
                slirp_handle_timer(st->slirp, t->id, t->cb_opaque);
                fired = true;
                break;
            }
        }
    } while (fired);
}

static int next_timer_timeout_ms(const struct helper_state *st, uint64_t now_ns, int cap_ms) {
    int best = cap_ms;
    for (const struct helper_timer *t = st->timers; t; t = t->next) {
        if (!t->armed) {
            continue;
        }
        if (t->expire_ns <= (int64_t)now_ns) {
            return 0;
        }
        uint64_t diff_ms = ((uint64_t)t->expire_ns - now_ns) / 1000000ULL;
        if (diff_ms < (uint64_t)best) {
            best = (int)diff_ms;
        }
    }
    return best;
}

static bool read_from_qemu(struct helper_state *st, uint64_t now_ns) {
    size_t budget = sizeof(st->rx_buf);
    while (budget > 0) {
        if (st->rx_len < sizeof(st->rx_buf)) {
            size_t space = sizeof(st->rx_buf) - st->rx_len;
            ssize_t n = recv(st->client_fd, st->rx_buf + st->rx_len,
                             space < budget ? space : budget, MSG_DONTWAIT);
            if (n < 0 && errno == EINTR) {
                continue;
            }
            if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) {
                break;
            }
            if (n <= 0) {
                return false;
            }
            st->rx_len += (size_t)n;
            budget -= (size_t)n;
        }

        size_t consumed = 0;
        while (st->rx_len - consumed >= 4) {
            uint32_t frame_len_be;
            memcpy(&frame_len_be, st->rx_buf + consumed, 4);
            uint32_t frame_len = ntohl(frame_len_be);
            if (frame_len < 14 || frame_len > MAX_FRAME_SIZE) {
                fprintf(stderr, "[isolated-net] invalid Ethernet frame length: %u\n", frame_len);
                return false;
            }
            if (st->rx_len - consumed < 4 + frame_len) {
                break;
            }
            const uint8_t *frame = st->rx_buf + consumed + 4;
            enum egress_frame_action action =
                egress_classify_guest_frame(frame, frame_len, &st->host_nets);
            if (action == EGRESS_FRAME_ALLOW_SLIRP) {
                slirp_input(st->slirp, frame, (int)frame_len);
            } else if (action == EGRESS_FRAME_DNS_PROXY) {
                dns_proxy_handle_guest_frame(&st->dns, frame, frame_len, now_ns,
                                             &st->host_nets, queue_frame_to_qemu, st);
            }
            consumed += 4 + frame_len;
        }
        if (consumed > 0) {
            memmove(st->rx_buf, st->rx_buf + consumed, st->rx_len - consumed);
            st->rx_len -= consumed;
        }
        if (consumed == 0 && st->rx_len == sizeof(st->rx_buf)) {
            return false;
        }
    }
    return true;
}

static int bind_unix_listener(const char *path) {
    struct sockaddr_un addr;
    memset(&addr, 0, sizeof(addr));
    addr.sun_family = AF_UNIX;

    char tmp_path[PATH_MAX];
    int n = snprintf(tmp_path, sizeof(tmp_path), "%s.tmp", path);
    if (n <= 0 || (size_t)n >= sizeof(addr.sun_path) || strlen(path) >= sizeof(addr.sun_path)) {
        fprintf(stderr, "[isolated-net] socket path too long: %s\n", path);
        return -1;
    }

    unlink(tmp_path);
    unlink(path);

    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) {
        perror("[isolated-net] socket");
        return -1;
    }
    if (set_nonblock_cloexec(fd) < 0) {
        close(fd);
        return -1;
    }

    strlcpy(addr.sun_path, tmp_path, sizeof(addr.sun_path));
    if (bind(fd, (struct sockaddr *)&addr, sizeof(addr)) < 0) {
        perror("[isolated-net] bind");
        close(fd);
        return -1;
    }
    if (chmod(tmp_path, 0600) < 0) {
        perror("[isolated-net] chmod");
        unlink(tmp_path);
        close(fd);
        return -1;
    }
    if (listen(fd, 1) < 0) {
        perror("[isolated-net] listen");
        unlink(tmp_path);
        close(fd);
        return -1;
    }
    if (rename(tmp_path, path) < 0) {
        perror("[isolated-net] rename");
        unlink(tmp_path);
        close(fd);
        return -1;
    }
    return fd;
}

static void enforce_fd_limit(void) {
    struct rlimit rl;
    if (getrlimit(RLIMIT_NOFILE, &rl) == 0) {
        rlim_t cap = 1024;
        if (rl.rlim_cur > cap) {
            rl.rlim_cur = cap;
            (void)setrlimit(RLIMIT_NOFILE, &rl);
        }
    }
}

int main(int argc, char **argv) {
    const char *socket_path = NULL;
    pid_t parent_pid = 0;

    for (int i = 1; i < argc; ++i) {
        if (strcmp(argv[i], "--socket") == 0 && i + 1 < argc) {
            socket_path = argv[++i];
        } else if (strcmp(argv[i], "--parent-pid") == 0 && i + 1 < argc) {
            char *end = NULL;
            long v = strtol(argv[++i], &end, 10);
            if (!end || *end != '\0' || v <= 0) {
                fprintf(stderr, "[isolated-net] invalid --parent-pid\n");
                return 64;
            }
            parent_pid = (pid_t)v;
        } else {
            fprintf(stderr, "Usage: omarchy-isolated-net --socket PATH [--parent-pid PID]\n");
            return 64;
        }
    }
    if (!socket_path || socket_path[0] != '/') {
        fprintf(stderr, "[isolated-net] --socket must be an absolute path\n");
        return 64;
    }

    signal(SIGPIPE, SIG_IGN);
    signal(SIGINT, handle_signal);
    signal(SIGTERM, handle_signal);
    signal(SIGHUP, handle_signal);
    enforce_fd_limit();

    struct helper_state st;
    memset(&st, 0, sizeof(st));
    st.listen_fd = -1;
    st.client_fd = -1;
    st.parent_pid = parent_pid;
    strlcpy(st.socket_path, socket_path, sizeof(st.socket_path));

    egress_host_nets_init(&st.host_nets);
    if (!egress_host_nets_maybe_refresh(&st.host_nets, monotonic_ns(), HOST_NETS_REFRESH_NS)) {
        fprintf(stderr, "[isolated-net] failed to discover host network interfaces\n");
        return 1;
    }
    dns_proxy_init(&st.dns);

    SlirpConfig cfg;
    memset(&cfg, 0, sizeof(cfg));
    cfg.version = 6;
    cfg.restricted = false;
    cfg.in_enabled = true;
    inet_pton(AF_INET, "10.0.2.0", &cfg.vnetwork);
    inet_pton(AF_INET, "255.255.255.0", &cfg.vnetmask);
    inet_pton(AF_INET, "10.0.2.2", &cfg.vhost);
    inet_pton(AF_INET, "10.0.2.15", &cfg.vdhcp_start);
    inet_pton(AF_INET, "10.0.2.3", &cfg.vnameserver);
    cfg.in6_enabled = true;
    inet_pton(AF_INET6, "fec0::", &cfg.vprefix_addr6);
    cfg.vprefix_len = 64;
    inet_pton(AF_INET6, "fec0::2", &cfg.vhost6);
    inet_pton(AF_INET6, "fec0::3", &cfg.vnameserver6);
    cfg.if_mtu = 1500;
    cfg.if_mru = 1500;
    cfg.disable_host_loopback = true;
    cfg.disable_dns = true;
    cfg.enable_emu = false;

    static const SlirpCb callbacks = {
        .send_packet = slirp_send_packet,
        .guest_error = slirp_guest_error,
        .clock_get_ns = slirp_clock_get_ns,
        .timer_new_opaque = slirp_timer_new_opaque,
        .timer_free = slirp_timer_free,
        .timer_mod = slirp_timer_mod,
        .register_poll_socket = slirp_register_poll_socket,
        .unregister_poll_socket = slirp_unregister_poll_socket,
        .notify = slirp_notify,
    };

    st.slirp = slirp_new(&cfg, &callbacks, &st);
    if (!st.slirp) {
        fprintf(stderr, "[isolated-net] failed to initialize libslirp\n");
        dns_proxy_cleanup(&st.dns);
        return 1;
    }
    slirp_set_egress_filter(st.slirp, slirp_egress_filter_cb, &st);
    slirp_set_max_sockets(st.slirp, MAX_SLIRP_SOCKETS);

    st.listen_fd = bind_unix_listener(st.socket_path);
    if (st.listen_fd < 0) {
        slirp_cleanup(st.slirp);
        dns_proxy_cleanup(&st.dns);
        return 1;
    }

    int rc = 0;
    while (!stop_requested) {
        if (st.parent_pid > 0 && getppid() != st.parent_pid) {
            break;
        }
        uint64_t now = monotonic_ns();
        egress_host_nets_maybe_refresh(&st.host_nets, now, HOST_NETS_REFRESH_NS);
        dns_proxy_tick(&st.dns, now, queue_frame_to_qemu, &st);
        run_timers(&st, now);

        st.pollfd_count = 0;
        int listen_idx = -1;
        int client_idx = -1;
        int dns_indices[DNS_PROXY_MAX_PENDING];

        if (st.listen_fd >= 0) {
            listen_idx = (int)st.pollfd_count++;
            st.pollfds[listen_idx].fd = st.listen_fd;
            st.pollfds[listen_idx].events = POLLIN;
            st.pollfds[listen_idx].revents = 0;
        }
        if (st.client_fd >= 0) {
            client_idx = (int)st.pollfd_count++;
            st.pollfds[client_idx].fd = st.client_fd;
            st.pollfds[client_idx].events = POLLIN | (st.tx_len > 0 ? POLLOUT : 0);
            st.pollfds[client_idx].revents = 0;
        }
        for (size_t i = 0; i < DNS_PROXY_MAX_PENDING; ++i) {
            dns_indices[i] = -1;
            if (st.dns.pending[i].active && st.dns.pending[i].fd >= 0 &&
                st.pollfd_count < MAX_POLL_FDS) {
                int idx = (int)st.pollfd_count++;
                st.pollfds[idx].fd = st.dns.pending[i].fd;
                st.pollfds[idx].events = POLLIN;
                st.pollfds[idx].revents = 0;
                dns_indices[i] = idx;
            }
        }

        uint32_t slirp_timeout = 250;
        slirp_pollfds_fill_socket(st.slirp, &slirp_timeout, slirp_add_poll_cb, &st);
        int timeout_ms = next_timer_timeout_ms(&st, now, (int)(slirp_timeout < 250 ? slirp_timeout : 250));

        int ready = poll(st.pollfds, st.pollfd_count, timeout_ms);
        if (ready < 0) {
            if (errno == EINTR) {
                continue;
            }
            perror("[isolated-net] poll");
            rc = 1;
            break;
        }

        now = monotonic_ns();
        slirp_pollfds_poll(st.slirp, ready < 0, slirp_get_revents_cb, &st);

        if (listen_idx >= 0 && (st.pollfds[listen_idx].revents & POLLIN)) {
            int accepted = accept(st.listen_fd, NULL, NULL);
            if (accepted >= 0) {
                int no_sigpipe = 1;
                setsockopt(accepted, SOL_SOCKET, SO_NOSIGPIPE, &no_sigpipe, sizeof(no_sigpipe));
                if (set_nonblock_cloexec(accepted) == 0 && !st.client_accepted) {
                    st.client_fd = accepted;
                    st.client_accepted = true;
                    close(st.listen_fd);
                    st.listen_fd = -1;
                } else {
                    close(accepted);
                }
            }
        }

        for (size_t i = 0; i < DNS_PROXY_MAX_PENDING; ++i) {
            if (dns_indices[i] >= 0 && (st.pollfds[dns_indices[i]].revents & (POLLIN | POLLERR | POLLHUP))) {
                dns_proxy_handle_readable(&st.dns, i, now, &st.host_nets, queue_frame_to_qemu, &st);
            }
        }

        if (client_idx >= 0) {
            short rev = st.pollfds[client_idx].revents;
            if (rev & POLLOUT) {
                if (!flush_tx(&st)) {
                    break;
                }
            }
            if (rev & (POLLIN | POLLHUP | POLLERR)) {
                if (!read_from_qemu(&st, now)) {
                    break;
                }
            }
        }
    }

    if (st.client_fd >= 0) close(st.client_fd);
    if (st.listen_fd >= 0) close(st.listen_fd);
    unlink(st.socket_path);
    dns_proxy_cleanup(&st.dns);
    slirp_cleanup(st.slirp);
    while (st.timers) {
        struct helper_timer *t = st.timers;
        st.timers = t->next;
        free(t);
    }
    return rc;
}
