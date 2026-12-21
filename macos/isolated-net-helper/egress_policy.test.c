#undef NDEBUG
#include "egress_policy.h"

#include <arpa/inet.h>
#include <assert.h>
#include <stdio.h>
#include <string.h>
#include <sys/un.h>

static uint32_t parse_v4(const char *text) {
    struct in_addr a;
    assert(inet_pton(AF_INET, text, &a) == 1);
    return a.s_addr;
}

static void parse_v6(const char *text, uint8_t out[16]) {
    struct in6_addr a;
    assert(inet_pton(AF_INET6, text, &a) == 1);
    memcpy(out, a.s6_addr, 16);
}

static size_t build_ipv4_frame(uint8_t *buf, uint8_t ihl, uint16_t flags_frag, uint8_t proto,
                               const char *dst_ip, uint16_t sport, uint16_t dport,
                               uint8_t icmp_type) {
    memset(buf, 0, 128);
    buf[12] = 0x08;
    buf[13] = 0x00;
    uint8_t *ip = buf + 14;
    ip[0] = (uint8_t)((4U << 4) | (ihl & 0x0fU));
    uint16_t hdr_len = (uint16_t)(ihl * 4);
    uint16_t tot_len = (uint16_t)(hdr_len + 20);
    ip[2] = (uint8_t)(tot_len >> 8);
    ip[3] = (uint8_t)(tot_len & 0xffU);
    ip[6] = (uint8_t)(flags_frag >> 8);
    ip[7] = (uint8_t)(flags_frag & 0xffU);
    ip[8] = 64;
    ip[9] = proto;
    uint32_t src = parse_v4("10.0.2.15");
    uint32_t dst = parse_v4(dst_ip);
    memcpy(ip + 12, &src, 4);
    memcpy(ip + 16, &dst, 4);
    uint8_t *l4 = ip + hdr_len;
    if (proto == IPPROTO_TCP || proto == IPPROTO_UDP) {
        l4[0] = (uint8_t)(sport >> 8);
        l4[1] = (uint8_t)(sport & 0xffU);
        l4[2] = (uint8_t)(dport >> 8);
        l4[3] = (uint8_t)(dport & 0xffU);
    } else if (proto == IPPROTO_ICMP) {
        l4[0] = icmp_type;
    }
    return 14 + tot_len;
}

static size_t build_ipv6_frame(uint8_t *buf, uint8_t next_hdr, const char *dst_ip,
                               uint16_t sport, uint16_t dport, uint8_t icmp6_type) {
    memset(buf, 0, 128);
    buf[12] = 0x86;
    buf[13] = 0xdd;
    uint8_t *ip6 = buf + 14;
    ip6[0] = 0x60;
    ip6[4] = 0;
    ip6[5] = 20;
    ip6[6] = next_hdr;
    ip6[7] = 64;
    parse_v6("fec0::15", ip6 + 8);
    parse_v6(dst_ip, ip6 + 24);
    uint8_t *l4 = ip6 + 40;
    if (next_hdr == IPPROTO_TCP || next_hdr == IPPROTO_UDP) {
        l4[0] = (uint8_t)(sport >> 8);
        l4[1] = (uint8_t)(sport & 0xffU);
        l4[2] = (uint8_t)(dport >> 8);
        l4[3] = (uint8_t)(dport & 0xffU);
    } else if (next_hdr == IPPROTO_ICMPV6) {
        l4[0] = icmp6_type;
    }
    return 14 + 40 + 20;
}

static void test_ipv4_ranges(void) {
    struct egress_host_nets nets;
    egress_host_nets_init(&nets);

    static const char *const blocked[] = {
        "0.0.0.0", "0.255.255.255",
        "10.0.0.0", "10.0.2.2", "10.0.2.3", "10.0.2.15", "10.0.2.255", "10.255.255.255",
        "100.64.0.0", "100.64.0.1", "100.100.100.100", "100.119.18.6", "100.127.255.255",
        "127.0.0.0", "127.0.0.1", "127.0.0.2", "127.255.255.255",
        "169.254.0.1", "169.254.169.254", "169.254.255.255",
        "172.16.0.0", "172.16.0.1", "172.31.255.255",
        "192.0.0.1", "192.0.2.1", "192.88.99.1",
        "192.168.0.0", "192.168.1.1", "192.168.139.3", "192.168.255.255",
        "198.18.0.1", "198.19.255.255",
        "198.51.100.1",
        "203.0.113.1",
        "224.0.0.1", "224.0.0.251", "239.255.255.250",
        "240.0.0.0", "255.255.255.255",
    };
    for (size_t i = 0; i < sizeof(blocked) / sizeof(blocked[0]); ++i) {
        assert(!egress_ipv4_is_public_unicast(parse_v4(blocked[i]), &nets));
    }

    static const char *const allowed[] = {
        "1.1.1.1", "8.8.8.8", "9.9.9.9",
        "93.184.216.34", "100.63.255.255", "100.128.0.0",
        "172.15.255.255", "172.32.0.1",
        "192.167.255.255", "192.169.0.1",
        "198.17.255.255", "198.20.0.1",
        "223.255.255.254",
    };
    for (size_t i = 0; i < sizeof(allowed) / sizeof(allowed[0]); ++i) {
        assert(egress_ipv4_is_public_unicast(parse_v4(allowed[i]), &nets));
    }

    /* Dynamic host public IP and its on-link /24 must be blocked. */
    assert(egress_host_nets_add_v4(&nets, parse_v4("198.51.101.42"), parse_v4("255.255.255.0")));
    assert(!egress_ipv4_is_public_unicast(parse_v4("198.51.101.42"), &nets));
    assert(!egress_ipv4_is_public_unicast(parse_v4("198.51.101.1"), &nets));
    assert(egress_ipv4_is_public_unicast(parse_v4("198.51.102.1"), &nets));

    /* A bogus /0 mask must narrow to /32 (only the exact host IP), never blocking the internet. */
    assert(egress_host_nets_add_v4(&nets, parse_v4("1.2.3.4"), parse_v4("0.0.0.0")));
    assert(!egress_ipv4_is_public_unicast(parse_v4("1.2.3.4"), &nets));
    assert(egress_ipv4_is_public_unicast(parse_v4("1.1.1.1"), &nets));
}

static void test_ipv6_ranges(void) {
    struct egress_host_nets nets;
    egress_host_nets_init(&nets);

    static const char *const blocked[] = {
        "::", "::1",
        "::127.0.0.1", "::ffff:127.0.0.1", "::ffff:10.0.2.2", "::ffff:93.184.216.34",
        "64:ff9b::127.0.0.1", "64:ff9b::1.1.1.1", "64:ff9b:1::10.0.0.1",
        "100::1",
        "2001::1", "2001:0:4136:e378:8000:63bf:3fff:fdd2",
        "2001:2::1", "2001:10::1", "2001:20::1", "2001:db8::1",
        "2002:7f00:1::1", "2002:0a00:0202::1",
        "3fff::1",
        "fc00::1", "fd33:63b7:f53c:10::1", "fdff:ffff::1",
        "fe80::1", "fe80:0004::1", "fe80:0011::1234", "febf::1",
        "fec0::2", "fec0::3", "fec0::15",
        "ff02::1", "ff02::2", "ff02:0004::fb", "ff05::1:3",
    };
    for (size_t i = 0; i < sizeof(blocked) / sizeof(blocked[0]); ++i) {
        uint8_t ip6[16];
        parse_v6(blocked[i], ip6);
        assert(!egress_ipv6_is_public_unicast(ip6, 0, &nets));
    }

    /* Non-zero scope ID must always be rejected even on a public IPv6. */
    uint8_t cf6[16];
    parse_v6("2606:4700:4700::1111", cf6);
    assert(egress_ipv6_is_public_unicast(cf6, 0, &nets));
    assert(!egress_ipv6_is_public_unicast(cf6, 4, &nets));

    uint8_t ex6[16];
    parse_v6("2606:2800:220:1:248:1893:25c8:1946", ex6);
    assert(egress_ipv6_is_public_unicast(ex6, 0, &nets));

    /* Dynamic host public IPv6 /64 prefix must be blocked. */
    uint8_t host6[16], neighbor6[16], other6[16];
    parse_v6("2606:4700:abcd::42", host6);
    parse_v6("2606:4700:abcd::1", neighbor6);
    parse_v6("2606:4700:abce::1", other6);
    assert(egress_host_nets_add_v6(&nets, host6, 64));
    assert(!egress_ipv6_is_public_unicast(host6, 0, &nets));
    assert(!egress_ipv6_is_public_unicast(neighbor6, 0, &nets));
    assert(egress_ipv6_is_public_unicast(other6, 0, &nets));
}

static void test_sockaddr_validation(void) {
    struct egress_host_nets nets;
    egress_host_nets_init(&nets);

    struct sockaddr_in sin = {0};
    sin.sin_family = AF_INET;
    sin.sin_addr.s_addr = parse_v4("1.1.1.1");
    sin.sin_port = htons(443);
    assert(egress_sockaddr_is_allowed((struct sockaddr *)&sin, sizeof(sin), IPPROTO_TCP, &nets));
    assert(!egress_sockaddr_is_allowed((struct sockaddr *)&sin, sizeof(sin) - 1, IPPROTO_TCP, &nets));
    sin.sin_port = 0;
    assert(!egress_sockaddr_is_allowed((struct sockaddr *)&sin, sizeof(sin), IPPROTO_TCP, &nets));
    assert(egress_sockaddr_is_allowed((struct sockaddr *)&sin, sizeof(sin), IPPROTO_ICMP, &nets));

    sin.sin_addr.s_addr = parse_v4("127.0.0.1");
    sin.sin_port = htons(80);
    assert(!egress_sockaddr_is_allowed((struct sockaddr *)&sin, sizeof(sin), IPPROTO_TCP, &nets));

    struct sockaddr_in6 sin6 = {0};
    sin6.sin6_family = AF_INET6;
    sin6.sin6_port = htons(443);
    parse_v6("2606:4700:4700::1111", sin6.sin6_addr.s6_addr);
    assert(egress_sockaddr_is_allowed((struct sockaddr *)&sin6, sizeof(sin6), IPPROTO_TCP, &nets));
    sin6.sin6_scope_id = 1;
    assert(!egress_sockaddr_is_allowed((struct sockaddr *)&sin6, sizeof(sin6), IPPROTO_TCP, &nets));
    sin6.sin6_scope_id = 0;
    parse_v6("::ffff:127.0.0.1", sin6.sin6_addr.s6_addr);
    assert(!egress_sockaddr_is_allowed((struct sockaddr *)&sin6, sizeof(sin6), IPPROTO_TCP, &nets));
    parse_v6("fe80:0004::1", sin6.sin6_addr.s6_addr);
    assert(!egress_sockaddr_is_allowed((struct sockaddr *)&sin6, sizeof(sin6), IPPROTO_TCP, &nets));

    struct sockaddr_un sun = {0};
    sun.sun_family = AF_UNIX;
    assert(!egress_sockaddr_is_allowed((struct sockaddr *)&sun, sizeof(sun), IPPROTO_TCP, &nets));
}

static void test_frame_classification(void) {
    struct egress_host_nets nets;
    egress_host_nets_init(&nets);
    uint8_t buf[128];
    size_t len;

    /* ARP allowed */
    memset(buf, 0, sizeof(buf));
    buf[12] = 0x08; buf[13] = 0x06;
    assert(egress_classify_guest_frame(buf, 42, &nets) == EGRESS_FRAME_ALLOW_SLIRP);
    assert(egress_classify_guest_frame(buf, 41, &nets) == EGRESS_FRAME_DROP);

    /* 802.1Q VLAN tag bypass attempt MUST be dropped */
    buf[12] = 0x81; buf[13] = 0x00;
    assert(egress_classify_guest_frame(buf, 64, &nets) == EGRESS_FRAME_DROP);

    /* Virtual NAT addresses on non-service ports MUST be dropped */
    len = build_ipv4_frame(buf, 5, 0, IPPROTO_TCP, "10.0.2.2", 40000, 80, 0);
    assert(egress_classify_guest_frame(buf, len, &nets) == EGRESS_FRAME_DROP);
    len = build_ipv4_frame(buf, 5, 0, IPPROTO_TCP, "10.0.2.2", 40000, 22, 0);
    assert(egress_classify_guest_frame(buf, len, &nets) == EGRESS_FRAME_DROP);
    len = build_ipv4_frame(buf, 5, 0, IPPROTO_UDP, "10.0.2.2", 40000, 53, 0);
    assert(egress_classify_guest_frame(buf, len, &nets) == EGRESS_FRAME_DROP);
    len = build_ipv4_frame(buf, 5, 0, IPPROTO_ICMP, "10.0.2.2", 0, 0, 8);
    assert(egress_classify_guest_frame(buf, len, &nets) == EGRESS_FRAME_DROP);
    /* DHCP (68 -> 67) to 10.0.2.2 and 255.255.255.255 is allowed */
    len = build_ipv4_frame(buf, 5, 0, IPPROTO_UDP, "10.0.2.2", 68, 67, 0);
    assert(egress_classify_guest_frame(buf, len, &nets) == EGRESS_FRAME_ALLOW_SLIRP);
    len = build_ipv4_frame(buf, 5, 0, IPPROTO_UDP, "255.255.255.255", 68, 67, 0);
    assert(egress_classify_guest_frame(buf, len, &nets) == EGRESS_FRAME_ALLOW_SLIRP);
    /* Non-DHCP broadcast & 10.0.2.255 MUST be dropped */
    len = build_ipv4_frame(buf, 5, 0, IPPROTO_UDP, "255.255.255.255", 40000, 80, 0);
    assert(egress_classify_guest_frame(buf, len, &nets) == EGRESS_FRAME_DROP);
    len = build_ipv4_frame(buf, 5, 0, IPPROTO_UDP, "10.0.2.255", 68, 67, 0);
    assert(egress_classify_guest_frame(buf, len, &nets) == EGRESS_FRAME_DROP);
    len = build_ipv4_frame(buf, 5, 0, IPPROTO_TCP, "10.0.2.255", 40000, 80, 0);
    assert(egress_classify_guest_frame(buf, len, &nets) == EGRESS_FRAME_DROP);

    /* Virtual DNS 10.0.2.3: unfragmented UDP/53 -> DNS proxy, unfragmented TCP/53 -> slirp Unix DNS proxy */
    len = build_ipv4_frame(buf, 5, 0, IPPROTO_UDP, "10.0.2.3", 40000, 53, 0);
    assert(egress_classify_guest_frame(buf, len, &nets) == EGRESS_FRAME_DNS_PROXY);
    len = build_ipv4_frame(buf, 5, 0x2000, IPPROTO_UDP, "10.0.2.3", 40000, 53, 0); /* MF fragment */
    assert(egress_classify_guest_frame(buf, len, &nets) == EGRESS_FRAME_DROP);
    len = build_ipv4_frame(buf, 5, 0, IPPROTO_UDP, "10.0.2.3", 40000, 80, 0);
    assert(egress_classify_guest_frame(buf, len, &nets) == EGRESS_FRAME_DROP);
    len = build_ipv4_frame(buf, 5, 0, IPPROTO_TCP, "10.0.2.3", 40000, 53, 0);
    assert(egress_classify_guest_frame(buf, len, &nets) == EGRESS_FRAME_ALLOW_SLIRP);
    len = build_ipv4_frame(buf, 5, 0x2000, IPPROTO_TCP, "10.0.2.3", 40000, 53, 0); /* MF fragment */
    assert(egress_classify_guest_frame(buf, len, &nets) == EGRESS_FRAME_DROP);
    len = build_ipv4_frame(buf, 5, 0, IPPROTO_TCP, "10.0.2.3", 40000, 80, 0);
    assert(egress_classify_guest_frame(buf, len, &nets) == EGRESS_FRAME_DROP);

    /* IPv4 options / source routing (ihl > 5) MUST be dropped even to public IP */
    len = build_ipv4_frame(buf, 6, 0, IPPROTO_TCP, "1.1.1.1", 40000, 443, 0);
    assert(egress_classify_guest_frame(buf, len, &nets) == EGRESS_FRAME_DROP);

    /* Public IPv4 TCP/UDP/ICMP-echo allowed; non-echo ICMP dropped */
    len = build_ipv4_frame(buf, 5, 0, IPPROTO_TCP, "93.184.216.34", 40000, 443, 0);
    assert(egress_classify_guest_frame(buf, len, &nets) == EGRESS_FRAME_ALLOW_SLIRP);
    len = build_ipv4_frame(buf, 5, 0, IPPROTO_UDP, "1.1.1.1", 40000, 443, 0);
    assert(egress_classify_guest_frame(buf, len, &nets) == EGRESS_FRAME_ALLOW_SLIRP);
    len = build_ipv4_frame(buf, 5, 0, IPPROTO_ICMP, "1.1.1.1", 0, 0, 8);
    assert(egress_classify_guest_frame(buf, len, &nets) == EGRESS_FRAME_ALLOW_SLIRP);
    len = build_ipv4_frame(buf, 5, 0, IPPROTO_ICMP, "1.1.1.1", 0, 0, 13); /* timestamp */
    assert(egress_classify_guest_frame(buf, len, &nets) == EGRESS_FRAME_DROP);

    /* Private IPv4 TCP/UDP/ICMP dropped */
    len = build_ipv4_frame(buf, 5, 0, IPPROTO_TCP, "127.0.0.1", 40000, 80, 0);
    assert(egress_classify_guest_frame(buf, len, &nets) == EGRESS_FRAME_DROP);
    len = build_ipv4_frame(buf, 5, 0, IPPROTO_TCP, "192.168.1.1", 40000, 80, 0);
    assert(egress_classify_guest_frame(buf, len, &nets) == EGRESS_FRAME_DROP);
    len = build_ipv4_frame(buf, 5, 0, IPPROTO_TCP, "100.64.0.1", 40000, 80, 0);
    assert(egress_classify_guest_frame(buf, len, &nets) == EGRESS_FRAME_DROP);

    /* IPv6 virtual & public checks */
    len = build_ipv6_frame(buf, IPPROTO_UDP, "fec0::3", 40000, 53, 0);
    assert(egress_classify_guest_frame(buf, len, &nets) == EGRESS_FRAME_DNS_PROXY);
    len = build_ipv6_frame(buf, IPPROTO_TCP, "fec0::3", 40000, 53, 0);
    assert(egress_classify_guest_frame(buf, len, &nets) == EGRESS_FRAME_ALLOW_SLIRP);
    len = build_ipv6_frame(buf, 44 /* Fragment Header */, "fec0::3", 40000, 53, 0);
    assert(egress_classify_guest_frame(buf, len, &nets) == EGRESS_FRAME_DROP);
    len = build_ipv6_frame(buf, IPPROTO_UDP, "fec0::3", 40000, 80, 0);
    assert(egress_classify_guest_frame(buf, len, &nets) == EGRESS_FRAME_DROP);
    len = build_ipv6_frame(buf, IPPROTO_TCP, "fec0::3", 40000, 80, 0);
    assert(egress_classify_guest_frame(buf, len, &nets) == EGRESS_FRAME_DROP);
    len = build_ipv6_frame(buf, IPPROTO_ICMPV6, "fec0::3", 0, 0, 135); /* unicast NUD NS */
    assert(egress_classify_guest_frame(buf, len, &nets) == EGRESS_FRAME_ALLOW_SLIRP);
    len = build_ipv6_frame(buf, IPPROTO_ICMPV6, "fec0::3", 0, 0, 128); /* Echo blocked */
    assert(egress_classify_guest_frame(buf, len, &nets) == EGRESS_FRAME_DROP);
    len = build_ipv6_frame(buf, IPPROTO_TCP, "fec0::2", 40000, 53, 0);
    assert(egress_classify_guest_frame(buf, len, &nets) == EGRESS_FRAME_DROP);
    len = build_ipv6_frame(buf, IPPROTO_TCP, "fec0::2", 40000, 80, 0);
    assert(egress_classify_guest_frame(buf, len, &nets) == EGRESS_FRAME_DROP);
    len = build_ipv6_frame(buf, IPPROTO_ICMPV6, "ff02::2", 0, 0, 133); /* RS */
    assert(egress_classify_guest_frame(buf, len, &nets) == EGRESS_FRAME_ALLOW_SLIRP);
    len = build_ipv6_frame(buf, IPPROTO_TCP, "::1", 40000, 80, 0);
    assert(egress_classify_guest_frame(buf, len, &nets) == EGRESS_FRAME_DROP);
    len = build_ipv6_frame(buf, IPPROTO_TCP, "::ffff:127.0.0.1", 40000, 80, 0);
    assert(egress_classify_guest_frame(buf, len, &nets) == EGRESS_FRAME_DROP);
    len = build_ipv6_frame(buf, IPPROTO_TCP, "fe80:0004::1", 40000, 80, 0);
    assert(egress_classify_guest_frame(buf, len, &nets) == EGRESS_FRAME_DROP);
    len = build_ipv6_frame(buf, 43 /* Routing Header */, "2606:4700:4700::1111", 40000, 443, 0);
    assert(egress_classify_guest_frame(buf, len, &nets) == EGRESS_FRAME_DROP);
    len = build_ipv6_frame(buf, IPPROTO_TCP, "2606:4700:4700::1111", 40000, 443, 0);
    assert(egress_classify_guest_frame(buf, len, &nets) == EGRESS_FRAME_ALLOW_SLIRP);
}

static void test_full_host_tables(void) {
    struct egress_host_nets nets;
    uint8_t ip6[16];
    parse_v6("2606:4700:4700::", ip6);
    uint32_t ip4 = parse_v4("1.1.1.1");
    egress_host_nets_init(&nets);
    for (size_t i = 0; i < EGRESS_MAX_HOST_NETS; ++i) {
        assert(egress_host_nets_add_v4(&nets, htonl((uint32_t)i), UINT32_MAX));
    }
    assert(egress_host_nets_add_v4(&nets, 0, UINT32_MAX));
    assert(nets.valid);
    assert(!egress_host_nets_add_v4(&nets, ip4, UINT32_MAX));
    assert(!nets.valid);
    assert(!egress_ipv4_is_public_unicast(ip4, &nets));
    assert(!egress_ipv6_is_public_unicast(ip6, 0, &nets));

    egress_host_nets_init(&nets);
    for (size_t i = 0; i < EGRESS_MAX_HOST_NETS; ++i) {
        ip6[15] = (uint8_t)i;
        assert(egress_host_nets_add_v6(&nets, ip6, 128));
    }
    assert(egress_host_nets_add_v6(&nets, ip6, 128));
    assert(nets.valid);
    ip6[14] = 1;
    assert(!egress_host_nets_add_v6(&nets, ip6, 128));
    assert(!nets.valid);
    assert(!egress_ipv6_is_public_unicast(ip6, 0, &nets));
    assert(!egress_ipv4_is_public_unicast(ip4, &nets));
}

int main(void) {
    test_full_host_tables();
    test_ipv4_ranges();
    test_ipv6_ranges();
    test_sockaddr_validation();
    test_frame_classification();
    puts("egress_policy.test: PASS");
    return 0;
}
