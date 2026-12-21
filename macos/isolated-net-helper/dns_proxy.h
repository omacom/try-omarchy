#ifndef OMARCHY_ISOLATED_NET_DNS_PROXY_H
#define OMARCHY_ISOLATED_NET_DNS_PROXY_H

#include "egress_policy.h"

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <sys/socket.h>

#define DNS_PROXY_MAX_PENDING 64
#define DNS_PROXY_MAX_RESOLVERS 4
#define DNS_PROXY_MAX_UDP_PAYLOAD 1450
#define DNS_PROXY_ATTEMPT_TIMEOUT_NS (1500ULL * 1000000ULL)
#define DNS_PROXY_TIMEOUT_NS (3ULL * 1000000000ULL)

enum dns_query_verdict {
    DNS_QUERY_DROP = 0,
    DNS_QUERY_NXDOMAIN = 1,
    DNS_QUERY_REFUSED = 2,
    DNS_QUERY_FORWARD = 3,
};

struct dns_parsed_query {
    uint16_t txid;
    uint16_t flags;
    size_t question_end;
    uint16_t qtype;
    uint16_t qclass;
    char qname[256];
};

struct dns_resolver {
    struct sockaddr_storage addr;
    socklen_t addrlen;
};

struct dns_pending {
    bool active;
    int fd;
    uint64_t created_ns;
    uint64_t attempt_ns;
    size_t resolver_index;
    uint16_t guest_txid;
    uint16_t upstream_txid;
    uint8_t guest_mac[6];
    uint8_t server_mac[6];
    int ip_family;
    uint8_t guest_ip[16];
    uint8_t server_ip[16];
    uint16_t guest_port;
    uint8_t query_copy[DNS_PROXY_MAX_UDP_PAYLOAD];
    size_t query_len;
    size_t question_end;
    struct dns_resolver upstream;
};

struct dns_proxy {
    struct dns_resolver resolvers[DNS_PROXY_MAX_RESOLVERS];
    size_t resolver_count;
    uint64_t resolvers_loaded_ns;
    struct dns_pending pending[DNS_PROXY_MAX_PENDING];
};

typedef void (*dns_send_frame_cb)(const uint8_t *frame, size_t len, void *opaque);

enum dns_query_verdict dns_validate_query(const uint8_t *packet, size_t len,
                                          const struct egress_host_nets *host_nets,
                                          struct dns_parsed_query *out);

bool dns_response_is_allowed(const uint8_t *packet, size_t len,
                             const uint8_t *expected_query, size_t expected_question_end,
                             const struct egress_host_nets *host_nets);

size_t dns_build_error_reply(const uint8_t *query, size_t question_end,
                             uint16_t txid, uint8_t rcode,
                             uint8_t *out, size_t out_cap);

size_t dns_wrap_udp_reply_frame(int ip_family,
                                const uint8_t guest_mac[6], const uint8_t server_mac[6],
                                const uint8_t guest_ip[16], const uint8_t server_ip[16],
                                uint16_t guest_port,
                                const uint8_t *dns_payload, size_t dns_len,
                                uint8_t *out, size_t out_cap);

void dns_proxy_init(struct dns_proxy *proxy);
void dns_proxy_cleanup(struct dns_proxy *proxy);
void dns_proxy_load_resolvers_from_file(struct dns_proxy *proxy, const char *path);
void dns_proxy_maybe_reload_resolvers(struct dns_proxy *proxy, uint64_t now_ns);
void dns_proxy_handle_guest_frame(struct dns_proxy *proxy,
                                  const uint8_t *frame, size_t len,
                                  uint64_t now_ns,
                                  const struct egress_host_nets *host_nets,
                                  dns_send_frame_cb send_cb, void *opaque);
void dns_proxy_handle_readable(struct dns_proxy *proxy, size_t slot,
                               uint64_t now_ns,
                               const struct egress_host_nets *host_nets,
                               dns_send_frame_cb send_cb, void *opaque);
void dns_proxy_tick(struct dns_proxy *proxy, uint64_t now_ns,
                    dns_send_frame_cb send_cb, void *opaque);
void dns_proxy_expire(struct dns_proxy *proxy, uint64_t now_ns);

#endif
