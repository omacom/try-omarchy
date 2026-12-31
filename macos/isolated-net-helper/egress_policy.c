#include "egress_policy.h"

#include <arpa/inet.h>
#include <ifaddrs.h>
#include <net/if.h>
#include <string.h>
#include <time.h>

static uint16_t read_be16(const uint8_t *p) {
    return (uint16_t)(((uint16_t)p[0] << 8) | p[1]);
}

static uint32_t read_be32(const uint8_t *p) {
    return ((uint32_t)p[0] << 24) | ((uint32_t)p[1] << 16) |
           ((uint32_t)p[2] << 8) | (uint32_t)p[3];
}

static bool ipv4_mask_is_contiguous(uint32_t mask_host, unsigned *prefix_len) {
    if (mask_host == 0) {
        *prefix_len = 0;
        return true;
    }
    uint32_t inv = ~mask_host;
    if ((inv & (inv + 1U)) != 0) {
        return false;
    }
    unsigned bits = 0;
    for (uint32_t m = mask_host; m & 0x80000000U; m <<= 1) {
        bits++;
    }
    *prefix_len = bits;
    return true;
}

static bool ipv6_mask_prefix_len(const uint8_t mask[16], uint8_t *out_len) {
    unsigned len = 0;
    bool seen_zero = false;
    for (size_t i = 0; i < 16; ++i) {
        for (int bit = 7; bit >= 0; --bit) {
            bool set = (mask[i] & (1U << bit)) != 0;
            if (set) {
                if (seen_zero) {
                    return false;
                }
                len++;
            } else {
                seen_zero = true;
            }
        }
    }
    *out_len = (uint8_t)len;
    return true;
}

static bool ipv6_prefix_matches(const uint8_t ip[16], const uint8_t net[16], uint8_t prefix_len) {
    if (prefix_len > 128) {
        return false;
    }
    size_t full_bytes = prefix_len / 8U;
    unsigned rem_bits = prefix_len % 8U;
    if (full_bytes > 0 && memcmp(ip, net, full_bytes) != 0) {
        return false;
    }
    if (rem_bits > 0) {
        uint8_t mask = (uint8_t)(0xffU << (8U - rem_bits));
        if ((ip[full_bytes] & mask) != (net[full_bytes] & mask)) {
            return false;
        }
    }
    return true;
}

static void strip_kame_embedded_scope(uint8_t addr[16]) {
    /* macOS/BSD embeds link-local interface index in bytes 2..3 for fe80::/10 and ff02::/16. */
    if ((addr[0] == 0xfe && (addr[1] & 0xc0) == 0x80) ||
        (addr[0] == 0xff && (addr[1] & 0x0f) == 0x02)) {
        addr[2] = 0;
        addr[3] = 0;
    }
}

void egress_host_nets_init(struct egress_host_nets *nets) {
    memset(nets, 0, sizeof(*nets));
    nets->valid = true;
}

bool egress_host_nets_add_v4(struct egress_host_nets *nets, uint32_t addr_be, uint32_t mask_be) {
    if (!nets) {
        return false;
    }
    uint32_t addr_host = ntohl(addr_be);
    uint32_t mask_host = ntohl(mask_be);
    unsigned prefix_len = 0;
    if (!ipv4_mask_is_contiguous(mask_host, &prefix_len) || prefix_len < 8) {
        mask_host = 0xffffffffU;
    }
    uint32_t network = addr_host & mask_host;
    for (size_t i = 0; i < nets->v4_count; ++i) {
        if (nets->v4[i].addr_host == network && nets->v4[i].mask_host == mask_host) {
            return true;
        }
    }
    if (nets->v4_count >= EGRESS_MAX_HOST_NETS) {
        nets->valid = false;
        return false;
    }
    nets->v4[nets->v4_count].addr_host = network;
    nets->v4[nets->v4_count].mask_host = mask_host;
    nets->v4_count++;
    return true;
}

bool egress_host_nets_add_v6(struct egress_host_nets *nets, const uint8_t addr[16], uint8_t prefix_len) {
    if (!nets || !addr) {
        return false;
    }
    uint8_t normalized[16];
    memcpy(normalized, addr, 16);
    strip_kame_embedded_scope(normalized);
    if (prefix_len < 32 || prefix_len > 128) {
        prefix_len = 128;
    }
    for (size_t i = 0; i < nets->v6_count; ++i) {
        if (nets->v6[i].prefix_len == prefix_len &&
            ipv6_prefix_matches(normalized, nets->v6[i].addr, prefix_len)) {
            return true;
        }
    }
    if (nets->v6_count >= EGRESS_MAX_HOST_NETS) {
        nets->valid = false;
        return false;
    }
    memcpy(nets->v6[nets->v6_count].addr, normalized, 16);
    nets->v6[nets->v6_count].prefix_len = prefix_len;
    nets->v6_count++;
    return true;
}

bool egress_host_nets_refresh(struct egress_host_nets *nets) {
    struct ifaddrs *list = NULL;
    if (!nets || getifaddrs(&list) != 0) {
        return false;
    }
    struct egress_host_nets fresh;
    egress_host_nets_init(&fresh);

    for (struct ifaddrs *item = list; item != NULL; item = item->ifa_next) {
        if (!item->ifa_addr) {
            continue;
        }
        if (item->ifa_flags & IFF_LOOPBACK) {
            continue;
        }
        if (item->ifa_addr->sa_family == AF_INET) {
            const struct sockaddr_in *sin = (const struct sockaddr_in *)item->ifa_addr;
            egress_host_nets_add_v4(&fresh, sin->sin_addr.s_addr, htonl(0xffffffffU));
            if (item->ifa_netmask && item->ifa_netmask->sa_family == AF_INET) {
                const struct sockaddr_in *mask = (const struct sockaddr_in *)item->ifa_netmask;
                unsigned prefix_len = 0;
                unsigned min_prefix = (item->ifa_flags & IFF_POINTOPOINT) ? 16 : 8;
                if (ipv4_mask_is_contiguous(ntohl(mask->sin_addr.s_addr), &prefix_len) &&
                    prefix_len >= min_prefix && prefix_len <= 32) {
                    egress_host_nets_add_v4(&fresh, sin->sin_addr.s_addr, mask->sin_addr.s_addr);
                }
            }
            if ((item->ifa_flags & IFF_POINTOPOINT) &&
                item->ifa_dstaddr && item->ifa_dstaddr->sa_family == AF_INET) {
                const struct sockaddr_in *peer = (const struct sockaddr_in *)item->ifa_dstaddr;
                egress_host_nets_add_v4(&fresh, peer->sin_addr.s_addr, htonl(0xffffffffU));
            }
        } else if (item->ifa_addr->sa_family == AF_INET6) {
            const struct sockaddr_in6 *sin6 = (const struct sockaddr_in6 *)item->ifa_addr;
            egress_host_nets_add_v6(&fresh, sin6->sin6_addr.s6_addr, 128);
            if (!(item->ifa_flags & IFF_POINTOPOINT) &&
                item->ifa_netmask && item->ifa_netmask->sa_family == AF_INET6) {
                const struct sockaddr_in6 *mask6 = (const struct sockaddr_in6 *)item->ifa_netmask;
                uint8_t prefix_len = 0;
                if (ipv6_mask_prefix_len(mask6->sin6_addr.s6_addr, &prefix_len) &&
                    prefix_len >= 32 && prefix_len <= 128) {
                    egress_host_nets_add_v6(&fresh, sin6->sin6_addr.s6_addr, prefix_len);
                }
            }
            if ((item->ifa_flags & IFF_POINTOPOINT) &&
                item->ifa_dstaddr && item->ifa_dstaddr->sa_family == AF_INET6) {
                const struct sockaddr_in6 *peer6 = (const struct sockaddr_in6 *)item->ifa_dstaddr;
                egress_host_nets_add_v6(&fresh, peer6->sin6_addr.s6_addr, 128);
            }
        }
    }
    freeifaddrs(list);
    if (!fresh.valid) {
        nets->valid = false;
        return false;
    }

    uint64_t previous_refresh = nets->last_refresh_ns;
    *nets = fresh;
    nets->last_refresh_ns = previous_refresh;
    return true;
}

bool egress_host_nets_maybe_refresh(struct egress_host_nets *nets, uint64_t now_ns, uint64_t interval_ns) {
    if (!nets) {
        return false;
    }
    if (nets->last_refresh_ns == 0 || now_ns < nets->last_refresh_ns ||
        now_ns - nets->last_refresh_ns >= interval_ns) {
        if (egress_host_nets_refresh(nets)) {
            nets->last_refresh_ns = now_ns ? now_ns : 1;
            nets->valid = true;
            return true;
        }
        if (nets->last_refresh_ns == 0 ||
            (now_ns >= nets->last_refresh_ns &&
             now_ns - nets->last_refresh_ns >= EGRESS_HOST_NETS_STALE_NS)) {
            nets->valid = false;
        }
        return false;
    }
    return nets->valid;
}

bool egress_ipv4_is_public_unicast(uint32_t ip_be, const struct egress_host_nets *host_nets) {
    uint32_t ip = ntohl(ip_be);

    /* Unspecified / "this network": 0.0.0.0/8 */
    if ((ip & 0xff000000U) == 0x00000000U) return false;
    /* RFC 1918 private (includes virtual NAT 10.0.2.0/24): 10.0.0.0/8 */
    if ((ip & 0xff000000U) == 0x0a000000U) return false;
    /* RFC 6598 CGNAT / Tailscale: 100.64.0.0/10 */
    if ((ip & 0xffc00000U) == 0x64400000U) return false;
    /* Loopback: 127.0.0.0/8 */
    if ((ip & 0xff000000U) == 0x7f000000U) return false;
    /* Link-local & cloud metadata: 169.254.0.0/16 */
    if ((ip & 0xffff0000U) == 0xa9fe0000U) return false;
    /* RFC 1918 private: 172.16.0.0/12 */
    if ((ip & 0xfff00000U) == 0xac100000U) return false;
    /* IETF protocol assignments: 192.0.0.0/24 */
    if ((ip & 0xffffff00U) == 0xc0000000U) return false;
    /* TEST-NET-1: 192.0.2.0/24 */
    if ((ip & 0xffffff00U) == 0xc0000200U) return false;
    /* 6to4 relay anycast (deprecated): 192.88.99.0/24 */
    if ((ip & 0xffffff00U) == 0xc0586300U) return false;
    /* RFC 1918 private: 192.168.0.0/16 */
    if ((ip & 0xffff0000U) == 0xc0a80000U) return false;
    /* Benchmarking: 198.18.0.0/15 */
    if ((ip & 0xfffe0000U) == 0xc6120000U) return false;
    /* TEST-NET-2: 198.51.100.0/24 */
    if ((ip & 0xffffff00U) == 0xc6336400U) return false;
    /* TEST-NET-3: 203.0.113.0/24 */
    if ((ip & 0xffffff00U) == 0xcb007100U) return false;
    /* Multicast (224.0.0.0/4) and Reserved / Broadcast (240.0.0.0/4, 255.255.255.255) */
    if (ip >= 0xe0000000U) return false;

    if (host_nets) {
        if (!host_nets->valid) {
            return false;
        }
        for (size_t i = 0; i < host_nets->v4_count; ++i) {
            if ((ip & host_nets->v4[i].mask_host) == host_nets->v4[i].addr_host) {
                return false;
            }
        }
    }

    return true;
}

bool egress_ipv6_is_public_unicast(const uint8_t ip[16], uint32_t scope_id,
                                   const struct egress_host_nets *host_nets) {
    if (!ip || scope_id != 0) {
        return false;
    }

    /*
     * Default-deny everything outside global unicast 2000::/3.
     * This unconditionally blocks ::/128, ::1, ::/96, ::ffff:0:0/96,
     * 64:ff9b::/96, 64:ff9b:1::/48, 100::/64, fc00::/7, fe80::/10
     * (including macOS KAME embedded scope IDs fe80:XXXX::), fec0::/10,
     * ff00::/8, and all unassigned prefixes.
     */
    if ((ip[0] & 0xe0U) != 0x20U) {
        return false;
    }

    /* Exclude special-purpose, documentation, and IPv4-embedding tunnel ranges within 2000::/3. */
    static const uint8_t p_teredo[16] = {0x20, 0x01, 0x00, 0x00};
    static const uint8_t p_bench[16] = {0x20, 0x01, 0x00, 0x02, 0x00, 0x00};
    static const uint8_t p_orchid[16] = {0x20, 0x01, 0x00, 0x10};
    static const uint8_t p_orchid2[16] = {0x20, 0x01, 0x00, 0x20};
    static const uint8_t p_doc1[16] = {0x20, 0x01, 0x0d, 0xb8};
    static const uint8_t p_6to4[16] = {0x20, 0x02};
    static const uint8_t p_doc2[16] = {0x3f, 0xff, 0x00};

    if (ipv6_prefix_matches(ip, p_teredo, 32)) return false;
    if (ipv6_prefix_matches(ip, p_bench, 48)) return false;
    if (ipv6_prefix_matches(ip, p_orchid, 28)) return false;
    if (ipv6_prefix_matches(ip, p_orchid2, 28)) return false;
    if (ipv6_prefix_matches(ip, p_doc1, 32)) return false;
    if (ipv6_prefix_matches(ip, p_6to4, 16)) return false;
    if (ipv6_prefix_matches(ip, p_doc2, 20)) return false;

    if (host_nets) {
        if (!host_nets->valid) {
            return false;
        }
        for (size_t i = 0; i < host_nets->v6_count; ++i) {
            if (ipv6_prefix_matches(ip, host_nets->v6[i].addr, host_nets->v6[i].prefix_len)) {
                return false;
            }
        }
    }

    return true;
}

bool egress_sockaddr_is_allowed(const struct sockaddr *addr, socklen_t addrlen,
                                int protocol, const struct egress_host_nets *host_nets) {
    if (!addr) {
        return false;
    }
    bool allow_zero_port = (protocol == IPPROTO_ICMP || protocol == IPPROTO_ICMPV6 ||
                            protocol == IPPROTO_IP || protocol == IPPROTO_IPV6);
    if (addr->sa_family == AF_INET) {
        if (addrlen < (socklen_t)sizeof(struct sockaddr_in)) {
            return false;
        }
        const struct sockaddr_in *sin = (const struct sockaddr_in *)addr;
        if (!allow_zero_port && sin->sin_port == 0) {
            return false;
        }
        return egress_ipv4_is_public_unicast(sin->sin_addr.s_addr, host_nets);
    }
    if (addr->sa_family == AF_INET6) {
        if (addrlen < (socklen_t)sizeof(struct sockaddr_in6)) {
            return false;
        }
        const struct sockaddr_in6 *sin6 = (const struct sockaddr_in6 *)addr;
        if (!allow_zero_port && sin6->sin6_port == 0) {
            return false;
        }
        return egress_ipv6_is_public_unicast(sin6->sin6_addr.s6_addr,
                                             sin6->sin6_scope_id, host_nets);
    }
    return false;
}

static bool ipv6_is_virtual_dns(const uint8_t ip[16]) {
    static const uint8_t dns6[16] = {
        0xfe, 0xc0, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x03
    };
    return memcmp(ip, dns6, 16) == 0;
}

static bool ipv6_is_ndp_target(const uint8_t ip[16]) {
    static const uint8_t vhost6[16] = {
        0xfe, 0xc0, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x02
    };
    static const uint8_t all_routers[16] = {
        0xff, 0x02, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x02
    };
    static const uint8_t sol_node_prefix[13] = {
        0xff, 0x02, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x00, 0x01, 0xff
    };
    if (memcmp(ip, vhost6, 16) == 0 || memcmp(ip, all_routers, 16) == 0) {
        return true;
    }
    if (memcmp(ip, sol_node_prefix, 13) == 0) {
        return true;
    }
    if (ip[0] == 0xfe && (ip[1] & 0xc0U) == 0x80U) {
        return true;
    }
    return false;
}

enum egress_frame_action egress_classify_guest_frame(const uint8_t *frame, size_t len,
                                                     const struct egress_host_nets *host_nets) {
    if (!frame || len < 14 || len > 65536) {
        return EGRESS_FRAME_DROP;
    }
    uint16_t ethertype = read_be16(frame + 12);

    if (ethertype == 0x0806U) {
        return len >= 42 ? EGRESS_FRAME_ALLOW_SLIRP : EGRESS_FRAME_DROP;
    }

    if (ethertype == 0x0800U) {
        if (len < 34) {
            return EGRESS_FRAME_DROP;
        }
        const uint8_t *ip = frame + 14;
        uint8_t version = ip[0] >> 4;
        uint8_t ihl = ip[0] & 0x0fU;
        if (version != 4 || ihl != 5) {
            return EGRESS_FRAME_DROP;
        }
        uint16_t tot_len = read_be16(ip + 2);
        if (tot_len < 20 || (size_t)14 + tot_len > len) {
            return EGRESS_FRAME_DROP;
        }
        uint16_t flags_frag = read_be16(ip + 6);
        bool is_fragment = (flags_frag & 0x3fffU) != 0;
        uint8_t proto = ip[9];
        uint32_t dst_host = read_be32(ip + 16);
        uint32_t dst_be = htonl(dst_host);

        /* Virtual DNS server 10.0.2.3: allow unfragmented UDP/53 to our DNS proxy,
         * and unfragmented TCP/53 to libslirp's Unix-forwarded filtered TCP DNS proxy. */
        if (dst_host == 0x0a000203U) {
            if (is_fragment) {
                return EGRESS_FRAME_DROP;
            }
            if (proto == IPPROTO_UDP && tot_len >= 28) {
                uint16_t dst_port = read_be16(ip + 22);
                return dst_port == 53 ? EGRESS_FRAME_DNS_PROXY : EGRESS_FRAME_DROP;
            }
            if (proto == IPPROTO_TCP && tot_len >= 40) {
                uint16_t dst_port = read_be16(ip + 22);
                return dst_port == 53 ? EGRESS_FRAME_ALLOW_SLIRP : EGRESS_FRAME_DROP;
            }
            return EGRESS_FRAME_DROP;
        }

        /* Virtual DHCP server 10.0.2.2 or 255.255.255.255: allow only unfragmented DHCP (68 -> 67). */
        if (dst_host == 0x0a000202U || dst_host == 0xffffffffU) {
            if (is_fragment || proto != IPPROTO_UDP || tot_len < 28) {
                return EGRESS_FRAME_DROP;
            }
            uint16_t src_port = read_be16(ip + 20);
            uint16_t dst_port = read_be16(ip + 22);
            return (src_port == 68 && dst_port == 67)
                ? EGRESS_FRAME_ALLOW_SLIRP
                : EGRESS_FRAME_DROP;
        }

        if (!egress_ipv4_is_public_unicast(dst_be, host_nets)) {
            return EGRESS_FRAME_DROP;
        }

        if (proto == IPPROTO_TCP || proto == IPPROTO_UDP) {
            return EGRESS_FRAME_ALLOW_SLIRP;
        }
        if (proto == IPPROTO_ICMP) {
            if (is_fragment || tot_len < 28) {
                return EGRESS_FRAME_DROP;
            }
            uint8_t icmp_type = ip[20];
            return icmp_type == 8 ? EGRESS_FRAME_ALLOW_SLIRP : EGRESS_FRAME_DROP;
        }
        return EGRESS_FRAME_DROP;
    }

    if (ethertype == 0x86ddU) {
        if (len < 54) {
            return EGRESS_FRAME_DROP;
        }
        const uint8_t *ip6 = frame + 14;
        if ((ip6[0] >> 4) != 6) {
            return EGRESS_FRAME_DROP;
        }
        uint16_t payload_len = read_be16(ip6 + 4);
        if ((size_t)54 + payload_len > len) {
            return EGRESS_FRAME_DROP;
        }
        uint8_t next_hdr = ip6[6];
        const uint8_t *dst = ip6 + 24;

        /* Virtual IPv6 DNS server fec0::3: allow unfragmented UDP/53 to our DNS proxy,
         * unfragmented TCP/53 to libslirp's Unix-forwarded filtered TCP DNS proxy,
         * and unicast NDP NS/NA (135/136) for neighbor reachability. */
        if (ipv6_is_virtual_dns(dst)) {
            if (next_hdr == IPPROTO_UDP && payload_len >= 8) {
                uint16_t dst_port = read_be16(ip6 + 42);
                return dst_port == 53 ? EGRESS_FRAME_DNS_PROXY : EGRESS_FRAME_DROP;
            }
            if (next_hdr == IPPROTO_TCP && payload_len >= 20) {
                uint16_t dst_port = read_be16(ip6 + 42);
                return dst_port == 53 ? EGRESS_FRAME_ALLOW_SLIRP : EGRESS_FRAME_DROP;
            }
            if (next_hdr == IPPROTO_ICMPV6 && payload_len >= 8) {
                uint8_t icmp6_type = ip6[40];
                return (icmp6_type == 135 || icmp6_type == 136)
                    ? EGRESS_FRAME_ALLOW_SLIRP
                    : EGRESS_FRAME_DROP;
            }
            return EGRESS_FRAME_DROP;
        }

        /* Allow NDP (RS/NS/NA) to virtual router and solicited-node multicast. */
        if (ipv6_is_ndp_target(dst)) {
            if (next_hdr != IPPROTO_ICMPV6 || payload_len < 8) {
                return EGRESS_FRAME_DROP;
            }
            uint8_t icmp6_type = ip6[40];
            if (icmp6_type == 133 || icmp6_type == 135 || icmp6_type == 136) {
                return EGRESS_FRAME_ALLOW_SLIRP;
            }
            return EGRESS_FRAME_DROP;
        }

        if (!egress_ipv6_is_public_unicast(dst, 0, host_nets)) {
            return EGRESS_FRAME_DROP;
        }

        if (next_hdr == IPPROTO_TCP || next_hdr == IPPROTO_UDP) {
            return EGRESS_FRAME_ALLOW_SLIRP;
        }
        if (next_hdr == IPPROTO_ICMPV6) {
            if (payload_len < 8) {
                return EGRESS_FRAME_DROP;
            }
            return ip6[40] == 128 ? EGRESS_FRAME_ALLOW_SLIRP : EGRESS_FRAME_DROP;
        }
        return EGRESS_FRAME_DROP;
    }

    return EGRESS_FRAME_DROP;
}
