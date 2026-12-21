#undef NDEBUG
#include "dns_proxy.h"

#include <arpa/inet.h>
#include <assert.h>
#include <stdio.h>
#include <poll.h>
#include <unistd.h>
#include <string.h>

static size_t encode_name(const char *domain, uint8_t *out) {
    size_t pos = 0;
    const char *p = domain;
    while (*p) {
        const char *dot = strchr(p, '.');
        size_t llen = dot ? (size_t)(dot - p) : strlen(p);
        out[pos++] = (uint8_t)llen;
        memcpy(out + pos, p, llen);
        pos += llen;
        if (!dot) break;
        p = dot + 1;
    }
    out[pos++] = 0;
    return pos;
}

static size_t build_query(uint8_t *buf, uint16_t txid, const char *domain,
                          uint16_t qtype, uint16_t qclass) {
    memset(buf, 0, 512);
    buf[0] = (uint8_t)(txid >> 8);
    buf[1] = (uint8_t)(txid & 0xffU);
    buf[2] = 0x01; /* RD */
    buf[5] = 1;    /* QDCOUNT=1 */
    size_t pos = 12;
    pos += encode_name(domain, buf + pos);
    buf[pos++] = (uint8_t)(qtype >> 8);
    buf[pos++] = (uint8_t)(qtype & 0xffU);
    buf[pos++] = (uint8_t)(qclass >> 8);
    buf[pos++] = (uint8_t)(qclass & 0xffU);
    return pos;
}

static size_t build_response_with_rr(uint8_t *buf, const uint8_t *query, size_t qlen,
                                     uint16_t rtype, const uint8_t *rdata, uint16_t rdlen,
                                     bool in_additional) {
    memcpy(buf, query, qlen);
    buf[2] = 0x81; /* QR=1, RD=1 */
    buf[3] = 0x80; /* RA=1 */
    buf[6] = 0;
    buf[7] = in_additional ? 0 : 1;
    buf[10] = 0;
    buf[11] = in_additional ? 1 : 0;
    size_t pos = qlen;
    /* Compression pointer to QNAME at offset 12 */
    buf[pos++] = 0xc0;
    buf[pos++] = 0x0c;
    buf[pos++] = (uint8_t)(rtype >> 8);
    buf[pos++] = (uint8_t)(rtype & 0xffU);
    buf[pos++] = 0; buf[pos++] = 1; /* IN */
    buf[pos++] = 0; buf[pos++] = 0; buf[pos++] = 0; buf[pos++] = 60; /* TTL */
    buf[pos++] = (uint8_t)(rdlen >> 8);
    buf[pos++] = (uint8_t)(rdlen & 0xffU);
    memcpy(buf + pos, rdata, rdlen);
    pos += rdlen;
    return pos;
}

static void test_query_validation(void) {
    struct egress_host_nets nets;
    egress_host_nets_init(&nets);
    struct dns_parsed_query parsed;
    uint8_t q[512];
    size_t len;

    /* Valid public query */
    len = build_query(q, 0x1234, "example.com", 1, 1);
    assert(dns_validate_query(q, len, &nets, &parsed) == DNS_QUERY_FORWARD);
    assert(strcmp(parsed.qname, "example.com") == 0);

    /* Single-label and local domains -> NXDOMAIN */
    static const char *const local_names[] = {
        "localhost", "macbook", "router",
        "foo.local", "host.localhost", "nas.lan", "printer.home.arpa",
        "box.localdomain", "metadata.google.internal",
        "1.0.0.127.in-addr.arpa", "2.2.0.10.in-addr.arpa",
        "1.1.168.192.in-addr.arpa", "6.18.119.100.in-addr.arpa",
        "254.169.in-addr.arpa", "172.in-addr.arpa",
        "1.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.ip6.arpa",
        "1.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.8.e.f.ip6.arpa",
        "d.f.ip6.arpa",
    };
    for (size_t i = 0; i < sizeof(local_names) / sizeof(local_names[0]); ++i) {
        len = build_query(q, 0x2222, local_names[i], 1, 1);
        assert(dns_validate_query(q, len, &nets, &parsed) == DNS_QUERY_NXDOMAIN);
    }

    /* Public reverse DNS is allowed */
    len = build_query(q, 0x3333, "1.1.1.1.in-addr.arpa", 12, 1);
    assert(dns_validate_query(q, len, &nets, &parsed) == DNS_QUERY_FORWARD);

    /* AXFR/ANY/non-IN -> REFUSED */
    len = build_query(q, 0x4444, "example.com", 252, 1);
    assert(dns_validate_query(q, len, &nets, &parsed) == DNS_QUERY_REFUSED);
    len = build_query(q, 0x4445, "example.com", 255, 1);
    assert(dns_validate_query(q, len, &nets, &parsed) == DNS_QUERY_REFUSED);
    len = build_query(q, 0x4446, "example.com", 1, 3 /* CH */);
    assert(dns_validate_query(q, len, &nets, &parsed) == DNS_QUERY_REFUSED);

    /* Malformed: QR=1, OPCODE!=0, trailing garbage -> DROP */
    len = build_query(q, 0x5555, "example.com", 1, 1);
    q[2] |= 0x80;
    assert(dns_validate_query(q, len, &nets, &parsed) == DNS_QUERY_DROP);
    len = build_query(q, 0x5556, "example.com", 1, 1);
    q[len] = 0x42;
    assert(dns_validate_query(q, len + 1, &nets, &parsed) == DNS_QUERY_DROP);
}

static void test_response_rebinding_and_scrubbing(void) {
    struct egress_host_nets nets;
    egress_host_nets_init(&nets);
    struct in_addr host_pub;
    assert(inet_pton(AF_INET, "198.51.101.9", &host_pub) == 1);
    assert(egress_host_nets_add_v4(&nets, host_pub.s_addr, htonl(0xffffff00U)));

    uint8_t q[512], resp[512];
    size_t qlen = build_query(q, 0x7777, "rebind.example.com", 1, 1);

    /* Valid public IPv4 answer passes */
    uint8_t pub4[4] = {93, 184, 216, 34};
    size_t rlen = build_response_with_rr(resp, q, qlen, 1, pub4, 4, false);
    assert(dns_response_is_allowed(resp, rlen, q, qlen, &nets));

    /* DNS rebinding A answers MUST be rejected (Answer AND Additional sections!) */
    static const uint8_t bad_v4[][4] = {
        {127, 0, 0, 1},
        {10, 0, 2, 2},
        {100, 64, 0, 1},
        {169, 254, 169, 254},
        {172, 16, 0, 5},
        {192, 168, 1, 1},
        {198, 51, 101, 9}, /* dynamic host interface IP! */
        {0, 0, 0, 0},
        {224, 0, 0, 1},
    };
    for (size_t i = 0; i < sizeof(bad_v4) / sizeof(bad_v4[0]); ++i) {
        rlen = build_response_with_rr(resp, q, qlen, 1, bad_v4[i], 4, false);
        assert(!dns_response_is_allowed(resp, rlen, q, qlen, &nets));
        rlen = build_response_with_rr(resp, q, qlen, 1, bad_v4[i], 4, true);
        assert(!dns_response_is_allowed(resp, rlen, q, qlen, &nets));
    }

    /* AAAA rebinding answers MUST be rejected */
    static const char *const bad_v6[] = {
        "::1", "::ffff:127.0.0.1", "64:ff9b::127.0.0.1", "fe80::1", "fe80:0004::1",
        "fc00::1", "fd33:63b7:f53c:10::1", "fec0::2", "ff02::1", "2001:db8::1", "2002:7f00:1::1",
    };
    size_t qlen6 = build_query(q, 0x7778, "rebind6.example.com", 28, 1);
    for (size_t i = 0; i < sizeof(bad_v6) / sizeof(bad_v6[0]); ++i) {
        struct in6_addr a6;
        assert(inet_pton(AF_INET6, bad_v6[i], &a6) == 1);
        rlen = build_response_with_rr(resp, q, qlen6, 28, a6.s6_addr, 16, false);
        assert(!dns_response_is_allowed(resp, rlen, q, qlen6, &nets));
    }

    /* Valid public IPv6 passes */
    struct in6_addr pub6;
    assert(inet_pton(AF_INET6, "2606:4700:4700::1111", &pub6) == 1);
    rlen = build_response_with_rr(resp, q, qlen6, 28, pub6.s6_addr, 16, false);
    assert(dns_response_is_allowed(resp, rlen, q, qlen6, &nets));

    /* HTTPS RR (type 65) smuggling private ipv4hint (key 4) MUST be rejected! */
    size_t qlen_https = build_query(q, 0x7779, "svc.example.com", 65, 1);
    uint8_t svcb_bad[] = {
        0x00, 0x01, /* priority=1 */
        0x00,       /* target=. */
        0x00, 0x04, /* key=ipv4hint */
        0x00, 0x04, /* len=4 */
        127, 0, 0, 1
    };
    rlen = build_response_with_rr(resp, q, qlen_https, 65, svcb_bad, sizeof(svcb_bad), false);
    assert(!dns_response_is_allowed(resp, rlen, q, qlen_https, &nets));

    uint8_t svcb_ok[] = {
        0x00, 0x01,
        0x00,
        0x00, 0x04,
        0x00, 0x04,
        1, 1, 1, 1
    };
    rlen = build_response_with_rr(resp, q, qlen_https, 65, svcb_ok, sizeof(svcb_ok), false);
    assert(dns_response_is_allowed(resp, rlen, q, qlen_https, &nets));

    /* DNS pointer-compression loop MUST be rejected safely without hanging */
    rlen = build_response_with_rr(resp, q, qlen, 1, pub4, 4, false);
    resp[qlen] = 0xc0;
    resp[qlen + 1] = (uint8_t)qlen; /* self-loop pointer! */
    assert(!dns_response_is_allowed(resp, rlen, q, qlen, &nets));

    /* Synthetic REFUSED reply preserves TXID and Question with RCODE=5 and 0 answers */
    uint8_t err_reply[512];
    size_t elen = dns_build_error_reply(q, qlen, 0xabcd, 5, err_reply, sizeof(err_reply));
    assert(elen == qlen);
    assert(err_reply[0] == 0xab && err_reply[1] == 0xcd);
    assert((err_reply[2] & 0x80) == 0x80);
    assert((err_reply[3] & 0x0f) == 5);
    assert(err_reply[6] == 0 && err_reply[7] == 0);
}

struct captured_reply {
    uint8_t frame[1600];
    size_t len;
    unsigned count;
};

static void capture_reply_cb(const uint8_t *frame, size_t len, void *opaque) {
    struct captured_reply *cap = opaque;
    assert(len <= sizeof(cap->frame));
    memcpy(cap->frame, frame, len);
    cap->len = len;
    cap->count++;
}

static void test_resolver_fallback_and_servfail(void) {
    struct dns_proxy proxy;
    memset(&proxy, 0, sizeof(proxy));
    for (size_t i = 0; i < DNS_PROXY_MAX_PENDING; ++i) {
        proxy.pending[i].fd = -1;
    }

    uint8_t q[512];
    size_t qlen = build_query(q, 0x4242, "example.com", 1, 1);

    /* Simulate a pending entry with a single resolver timing out -> emits SERVFAIL (RCODE=2). */
    proxy.resolver_count = 1;
    struct dns_pending *e = &proxy.pending[0];
    e->active = true;
    e->fd = -1;
    e->created_ns = 1000;
    e->attempt_ns = 1000;
    e->resolver_index = 0;
    e->guest_txid = 0x4242;
    e->ip_family = AF_INET;
    e->guest_port = 53000;
    uint8_t gip[4] = {10, 0, 2, 15};
    uint8_t sip[4] = {10, 0, 2, 3};
    memcpy(e->guest_ip, gip, 4);
    memcpy(e->server_ip, sip, 4);
    memcpy(e->query_copy, q, qlen);
    e->query_len = qlen;
    e->question_end = qlen;

    struct captured_reply cap = {0};
    struct dns_pending first = *e;
    /* Before timeout: nothing sent */
    dns_proxy_tick(&proxy, 1000 + DNS_PROXY_ATTEMPT_TIMEOUT_NS - 1, capture_reply_cb, &cap);
    assert(cap.count == 0);
    assert(e->active);

    /* At attempt timeout with no secondary resolver: SERVFAIL emitted and slot freed */
    dns_proxy_tick(&proxy, 1000 + DNS_PROXY_ATTEMPT_TIMEOUT_NS, capture_reply_cb, &cap);
    assert(cap.count == 1);
    assert(!e->active);
    assert(cap.len >= 14 + 20 + 8 + 12);
    const uint8_t *dns = cap.frame + 14 + 20 + 8;
    assert(dns[0] == 0x42 && dns[1] == 0x42);
    assert((dns[2] & 0x80) == 0x80);
    assert((dns[3] & 0x0f) == 2 /* SERVFAIL */);

    *e = first;
    cap.count = 0;
    proxy.resolver_count = DNS_PROXY_MAX_RESOLVERS;
    int servers[DNS_PROXY_MAX_RESOLVERS];
    for (size_t i = 0; i < proxy.resolver_count; ++i) {
        servers[i] = socket(AF_INET, SOCK_DGRAM, 0);
        assert(servers[i] >= 0);
        struct sockaddr_in local = { .sin_family = AF_INET, .sin_addr.s_addr = htonl(INADDR_LOOPBACK) };
        assert(bind(servers[i], (struct sockaddr *)&local, sizeof(local)) == 0);
        struct dns_resolver *resolver = &proxy.resolvers[i];
        resolver->addrlen = sizeof(resolver->addr);
        assert(getsockname(servers[i], (struct sockaddr *)&resolver->addr, &resolver->addrlen) == 0);
    }
    uint64_t now = first.created_ns;
    for (size_t i = 1; i < proxy.resolver_count; ++i) {
        now += DNS_PROXY_TIMEOUT_NS / proxy.resolver_count;
        dns_proxy_tick(&proxy, now, capture_reply_cb, &cap);
        assert(e->active && e->resolver_index == i && cap.count == 0);
        struct sockaddr_in client;
        socklen_t client_len = sizeof(client);
        struct pollfd ready = { .fd = servers[i], .events = POLLIN };
        assert(poll(&ready, 1, 1000) == 1);
        assert(recvfrom(servers[i], q, sizeof(q), 0, (struct sockaddr *)&client, &client_len) == (ssize_t)qlen);
        if (i + 1 == proxy.resolver_count) {
            uint8_t response[512], address[] = {1, 1, 1, 1};
            size_t len = build_response_with_rr(response, q, qlen, 1, address, sizeof(address), false);
            assert(sendto(servers[i], response, len, 0, (struct sockaddr *)&client, client_len) == (ssize_t)len);
            ready.fd = e->fd;
            assert(poll(&ready, 1, 1000) == 1);
            dns_proxy_handle_readable(&proxy, 0, now, NULL, capture_reply_cb, &cap);
            assert(!e->active && cap.count == 1 && cap.len == 42 + len);
            assert(dns[0] == 0x42 && dns[1] == 0x42 && (dns[3] & 0x0f) == 0);
        }
    }
    for (size_t i = 0; i < proxy.resolver_count; ++i) {
        close(servers[i]);
    }
}

int main(void) {
    test_query_validation();
    test_response_rebinding_and_scrubbing();
    test_resolver_fallback_and_servfail();
    puts("dns_proxy.test: PASS");
    return 0;
}
