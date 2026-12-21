#ifndef OMARCHY_ISOLATED_NET_EGRESS_POLICY_H
#define OMARCHY_ISOLATED_NET_EGRESS_POLICY_H

#include <netinet/in.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <sys/socket.h>

#define EGRESS_MAX_HOST_NETS 128
#define EGRESS_HOST_NETS_STALE_NS (60ULL * 1000000000ULL)

struct egress_host_net4 {
    uint32_t addr_host;
    uint32_t mask_host;
};

struct egress_host_net6 {
    uint8_t addr[16];
    uint8_t prefix_len;
};

struct egress_host_nets {
    struct egress_host_net4 v4[EGRESS_MAX_HOST_NETS];
    size_t v4_count;
    struct egress_host_net6 v6[EGRESS_MAX_HOST_NETS];
    size_t v6_count;
    uint64_t last_refresh_ns;
    bool valid;
};

enum egress_frame_action {
    EGRESS_FRAME_DROP = 0,
    EGRESS_FRAME_ALLOW_SLIRP = 1,
    EGRESS_FRAME_DNS_PROXY = 2,
};

void egress_host_nets_init(struct egress_host_nets *nets);
bool egress_host_nets_add_v4(struct egress_host_nets *nets, uint32_t addr_be, uint32_t mask_be);
bool egress_host_nets_add_v6(struct egress_host_nets *nets, const uint8_t addr[16], uint8_t prefix_len);
bool egress_host_nets_refresh(struct egress_host_nets *nets);
bool egress_host_nets_maybe_refresh(struct egress_host_nets *nets, uint64_t now_ns, uint64_t interval_ns);

bool egress_ipv4_is_public_unicast(uint32_t ip_be, const struct egress_host_nets *host_nets);
bool egress_ipv6_is_public_unicast(const uint8_t ip[16], uint32_t scope_id,
                                   const struct egress_host_nets *host_nets);

bool egress_sockaddr_is_allowed(const struct sockaddr *addr, socklen_t addrlen,
                                int protocol, const struct egress_host_nets *host_nets);

enum egress_frame_action egress_classify_guest_frame(const uint8_t *frame, size_t len,
                                                     const struct egress_host_nets *host_nets);

#endif
