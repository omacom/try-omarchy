#undef NDEBUG
#include "dns_proxy.h"

#include <arpa/inet.h>
#include <assert.h>
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/resource.h>
#include <unistd.h>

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
    struct dns_proxy *proxy = calloc(1, sizeof(*proxy));
    assert(proxy != NULL);
    for (size_t i = 0; i < DNS_PROXY_MAX_PENDING; ++i) {
        proxy->pending[i].fd = -1;
    }
    for (size_t i = 0; i < DNS_PROXY_MAX_TCP_SESSIONS; ++i) {
        proxy->tcp_sessions[i].guest_fd = -1;
        proxy->tcp_sessions[i].upstream_fd = -1;
    }

    /* Configure 4 local dummy UDP resolvers (all silent) to verify resolvers #3 and #4 are reached. */
    int dummy_fds[4] = {-1, -1, -1, -1};
    proxy->resolver_count = 4;
    for (size_t i = 0; i < 4; ++i) {
        dummy_fds[i] = socket(AF_INET, SOCK_DGRAM, 0);
        assert(dummy_fds[i] >= 0);
        struct sockaddr_in sin = {0};
        sin.sin_family = AF_INET;
        sin.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
        sin.sin_port = 0;
        assert(bind(dummy_fds[i], (struct sockaddr *)&sin, sizeof(sin)) == 0);
        socklen_t slen = sizeof(sin);
        assert(getsockname(dummy_fds[i], (struct sockaddr *)&sin, &slen) == 0);
        memcpy(&proxy->resolvers[i].addr, &sin, sizeof(sin));
        proxy->resolvers[i].addrlen = sizeof(sin);
    }

    uint8_t q[512];
    size_t qlen = build_query(q, 0x4242, "example.com", 1, 1);

    struct dns_pending *e = &proxy->pending[0];
    e->active = true;
    e->fd = -1;
    uint64_t t = 1000;
    e->created_ns = t;
    e->attempt_ns = t;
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
    uint64_t step = DNS_PROXY_TIMEOUT_NS / 4;
    /* Before 1st resolver's shared budget elapses: still on resolver 0 */
    dns_proxy_tick(proxy, t + step - 1, capture_reply_cb, &cap);
    assert(cap.count == 0 && e->active && e->resolver_index == 0);

    /* Step through resolvers 1, 2, 3 within the 3-second total budget, and verify 4th answers! */
    for (size_t expected = 1; expected < 4; ++expected) {
        t += step;
        dns_proxy_tick(proxy, t, capture_reply_cb, &cap);
        assert(cap.count == 0);
        assert(e->active);
        assert(e->resolver_index == expected);
        struct sockaddr_in client;
        socklen_t client_len = sizeof(client);
        struct pollfd ready = { .fd = dummy_fds[expected], .events = POLLIN };
        assert(poll(&ready, 1, 1000) == 1);
        uint8_t inq[512];
        assert(recvfrom(dummy_fds[expected], inq, sizeof(inq), 0,
                        (struct sockaddr *)&client, &client_len) == (ssize_t)qlen);
        if (expected == 3) {
            uint8_t response[512], address[] = {1, 1, 1, 1};
            size_t rlen = build_response_with_rr(response, inq, qlen, 1, address, sizeof(address), false);
            assert(sendto(dummy_fds[expected], response, rlen, 0,
                          (struct sockaddr *)&client, client_len) == (ssize_t)rlen);
            ready.fd = e->fd;
            assert(poll(&ready, 1, 1000) == 1);
            dns_proxy_handle_readable(proxy, 0, t, NULL, capture_reply_cb, &cap);
            assert(!e->active && cap.count == 1 && cap.len == 42 + rlen);
            const uint8_t *dns_ok = cap.frame + 14 + 20 + 8;
            assert(dns_ok[0] == 0x42 && dns_ok[1] == 0x42 && (dns_ok[3] & 0x0f) == 0);
        }
    }

    /* Also verify total expiry across all 4 silent resolvers emits SERVFAIL (RCODE=2). */
    memset(&cap, 0, sizeof(cap));
    e->active = true;
    e->fd = -1;
    t = 10000;
    e->created_ns = t;
    e->attempt_ns = t;
    e->resolver_index = 0;
    for (size_t expected = 1; expected < 4; ++expected) {
        t += step;
        dns_proxy_tick(proxy, t, capture_reply_cb, &cap);
        assert(cap.count == 0 && e->active && e->resolver_index == expected);
    }
    t = 10000 + DNS_PROXY_TIMEOUT_NS;
    dns_proxy_tick(proxy, t, capture_reply_cb, &cap);
    assert(cap.count == 1);
    assert(!e->active);
    assert(cap.len >= 14 + 20 + 8 + 12);
    const uint8_t *dns = cap.frame + 14 + 20 + 8;
    assert(dns[0] == 0x42 && dns[1] == 0x42);
    assert((dns[2] & 0x80) == 0x80);
    assert((dns[3] & 0x0f) == 2 /* SERVFAIL */);

    for (size_t i = 0; i < 4; ++i) {
        close(dummy_fds[i]);
    }
    dns_proxy_cleanup(proxy);
    free(proxy);
}

static size_t build_large_response(uint8_t *out, const uint8_t *q, size_t qlen,
                                   size_t txt_records, const uint8_t *trailing_a_ip) {
    memcpy(out, q, qlen);
    out[2] = 0x81;
    out[3] = 0x80;
    uint16_t ancount = (uint16_t)(txt_records + (trailing_a_ip ? 1 : 0));
    out[6] = (uint8_t)(ancount >> 8);
    out[7] = (uint8_t)(ancount & 0xffU);
    size_t pos = qlen;
    for (size_t i = 0; i < txt_records; ++i) {
        out[pos++] = 0xc0; out[pos++] = 12;
        out[pos++] = 0; out[pos++] = 16; /* TXT */
        out[pos++] = 0; out[pos++] = 1;
        out[pos++] = 0; out[pos++] = 0; out[pos++] = 0; out[pos++] = 60;
        out[pos++] = 0; out[pos++] = 201;
        out[pos++] = 200;
        memset(out + pos, 'A', 200);
        pos += 200;
    }
    if (trailing_a_ip) {
        out[pos++] = 0xc0; out[pos++] = 12;
        out[pos++] = 0; out[pos++] = 1; /* A */
        out[pos++] = 0; out[pos++] = 1;
        out[pos++] = 0; out[pos++] = 0; out[pos++] = 0; out[pos++] = 60;
        out[pos++] = 0; out[pos++] = 4;
        memcpy(out + pos, trailing_a_ip, 4);
        pos += 4;
    }
    return pos;
}

static size_t recv_tcp_dns_frame(int fd, uint8_t *out, size_t cap) {
    size_t got = 0;
    while (got < 2) {
        ssize_t n = recv(fd, out + got, 2 - got, 0);
        assert(n > 0);
        got += (size_t)n;
    }
    uint16_t plen = (uint16_t)(((uint16_t)out[0] << 8) | out[1]);
    assert((size_t)2 + plen <= cap);
    while (got < (size_t)2 + plen) {
        ssize_t n = recv(fd, out + got, (2 + plen) - got, 0);
        assert(n > 0);
        got += (size_t)n;
    }
    return got;
}

static void drive_tcp_upstream_reply(struct dns_proxy *proxy, size_t slot, int srv,
                                     const struct egress_host_nets *nets, uint64_t now_ns,
                                     const uint8_t *resp_template, size_t resp_len) {
    assert(proxy->tcp_sessions[slot].state == DNS_TCP_UPSTREAM_IO);
    int conn = accept(srv, NULL, NULL);
    assert(conn >= 0);
    struct pollfd pfd = {.fd = proxy->tcp_sessions[slot].upstream_fd, .events = POLLOUT};
    assert(poll(&pfd, 1, 2000) == 1);
    dns_proxy_tcp_handle_upstream(proxy, slot, now_ns, nets, NULL, NULL);

    uint8_t up_in[2 + 512];
    size_t ugot = recv_tcp_dns_frame(conn, up_in, sizeof(up_in));
    assert(ugot >= 14);
    uint16_t up_txid = (uint16_t)((up_in[2] << 8) | up_in[3]);

    uint8_t up_resp[2 + 4096];
    assert(resp_len <= 4096);
    memcpy(up_resp + 2, resp_template, resp_len);
    up_resp[2] = (uint8_t)(up_txid >> 8);
    up_resp[3] = (uint8_t)(up_txid & 0xffU);
    up_resp[0] = (uint8_t)(resp_len >> 8);
    up_resp[1] = (uint8_t)(resp_len & 0xffU);
    assert(send(conn, up_resp, 2 + resp_len, 0) == (ssize_t)(2 + resp_len));
    close(conn);

    for (int spin = 0; spin < 50 &&
         (proxy->tcp_sessions[slot].state == DNS_TCP_UPSTREAM_IO ||
          proxy->tcp_sessions[slot].state == DNS_TCP_WRITE_GUEST); ++spin) {
        if (proxy->tcp_sessions[slot].state == DNS_TCP_UPSTREAM_IO) {
            struct pollfd upfd = {.fd = proxy->tcp_sessions[slot].upstream_fd, .events = POLLIN};
            (void)poll(&upfd, 1, 500);
            dns_proxy_tcp_handle_upstream(proxy, slot, now_ns, nets, NULL, NULL);
            break;
        }
        if (proxy->tcp_sessions[slot].state == DNS_TCP_WRITE_GUEST) {
            dns_proxy_tcp_handle_guest(proxy, slot, now_ns, nets);
        }
    }
}

static void test_large_tcp_dns_and_tc_upgrade(void) {
    struct egress_host_nets nets;
    egress_host_nets_init(&nets);

    uint8_t q[512];
    size_t qlen = build_query(q, 0x8811, "large.example.com", 16, 1);

    /* 1. Large (> 2 KiB) TCP DNS response validation: public allowed, hidden private A rejected! */
    uint8_t large_ok[4096];
    uint8_t pub4[4] = {93, 184, 216, 34};
    size_t ok_len = build_large_response(large_ok, q, qlen, 12, pub4);
    assert(ok_len > DNS_PROXY_MAX_UDP_PAYLOAD && ok_len < DNS_PROXY_MAX_TCP_PAYLOAD);
    assert(dns_response_is_allowed(large_ok, ok_len, q, qlen, &nets));

    uint8_t large_bad[4096];
    uint8_t priv4[4] = {127, 0, 0, 1};
    size_t bad_len = build_large_response(large_bad, q, qlen, 12, priv4);
    assert(bad_len > DNS_PROXY_MAX_UDP_PAYLOAD);
    assert(!dns_response_is_allowed(large_bad, bad_len, q, qlen, &nets));

    /* 2. End-to-end TCP DNS proxy over socketpair + local loopback mock TCP DNS server:
     *    - localhost -> NXDOMAIN (rcode=3) without contacting upstream
     *    - public large (> 2 KiB) answer -> forwarded intact over TCP
     *    - private IP smuggled at the end of a large TCP answer -> REFUSED (rcode=5)
     */
    int srv = socket(AF_INET, SOCK_STREAM, 0);
    assert(srv >= 0);
    struct sockaddr_in sin = {0};
    sin.sin_family = AF_INET;
    sin.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    sin.sin_port = 0;
    assert(bind(srv, (struct sockaddr *)&sin, sizeof(sin)) == 0);
    assert(listen(srv, 4) == 0);
    socklen_t slen = sizeof(sin);
    assert(getsockname(srv, (struct sockaddr *)&sin, &slen) == 0);

    struct dns_proxy *proxy = calloc(1, sizeof(*proxy));
    assert(proxy != NULL);
    for (size_t i = 0; i < DNS_PROXY_MAX_PENDING; ++i) proxy->pending[i].fd = -1;
    for (size_t i = 0; i < DNS_PROXY_MAX_TCP_SESSIONS; ++i) {
        proxy->tcp_sessions[i].guest_fd = -1;
        proxy->tcp_sessions[i].upstream_fd = -1;
    }
    proxy->resolver_count = 1;
    memcpy(&proxy->resolvers[0].addr, &sin, sizeof(sin));
    proxy->resolvers[0].addrlen = sizeof(sin);
    proxy->resolvers_loaded_ns = 1000;

    /* 2a. Localhost over TCP -> NXDOMAIN immediately, keeps TCP open until guest closes */
    int sp[2];
    assert(socketpair(AF_UNIX, SOCK_STREAM, 0, sp) == 0);
    assert(dns_proxy_accept_tcp(proxy, sp[0], 1000));
    uint8_t lq[512];
    size_t lqlen = build_query(lq, 0x3344, "localhost", 1, 1);
    uint8_t wire[2 + 512];
    wire[0] = (uint8_t)(lqlen >> 8); wire[1] = (uint8_t)(lqlen & 0xffU);
    memcpy(wire + 2, lq, lqlen);
    assert(send(sp[1], wire, 2 + lqlen, 0) == (ssize_t)(2 + lqlen));
    dns_proxy_tcp_handle_guest(proxy, 0, 1000, &nets);
    assert(proxy->tcp_sessions[0].state == DNS_TCP_READ_GUEST);
    uint8_t rbuf[512];
    size_t rn = recv_tcp_dns_frame(sp[1], rbuf, sizeof(rbuf));
    assert(rn >= 14);
    assert(rbuf[2] == 0x33 && rbuf[3] == 0x44);
    assert((rbuf[5] & 0x0f) == 3 /* NXDOMAIN */);
    close(sp[1]);
    dns_proxy_tcp_handle_guest(proxy, 0, 1000, &nets);
    assert(proxy->tcp_sessions[0].state == DNS_TCP_INACTIVE);

    /* 2b. Large (> 2 KiB) public answer & large rebinding answer through TCP proxy */
    for (int test_bad = 0; test_bad < 2; ++test_bad) {
        assert(socketpair(AF_UNIX, SOCK_STREAM, 0, sp) == 0);
        assert(dns_proxy_accept_tcp(proxy, sp[0], 2000));
        uint8_t qwire[2 + 512];
        qwire[0] = (uint8_t)(qlen >> 8); qwire[1] = (uint8_t)(qlen & 0xffU);
        memcpy(qwire + 2, q, qlen);
        assert(send(sp[1], qwire, 2 + qlen, 0) == (ssize_t)(2 + qlen));
        dns_proxy_tcp_handle_guest(proxy, 0, 2000, &nets);
        drive_tcp_upstream_reply(proxy, 0, srv, &nets, 2000,
                                 test_bad ? large_bad : large_ok,
                                 test_bad ? bad_len : ok_len);
        assert(proxy->tcp_sessions[0].state == DNS_TCP_READ_GUEST);

        uint8_t g_out[4096];
        size_t g_got = recv_tcp_dns_frame(sp[1], g_out, sizeof(g_out));
        assert(g_got >= 14);
        assert(g_out[2] == 0x88 && g_out[3] == 0x11);
        if (test_bad) {
            assert((g_out[5] & 0x0f) == 5 /* REFUSED */);
        } else {
            assert((g_out[5] & 0x0f) == 0 /* NOERROR */);
            assert(g_got == 2 + ok_len);
        }
        close(sp[1]);
        dns_proxy_tcp_handle_guest(proxy, 0, 2000, &nets);
        assert(proxy->tcp_sessions[0].state == DNS_TCP_INACTIVE);
    }

    /* 2c. Two pipelined queries (A + AAAA) sent in a SINGLE write() + SHUT_WR on one TCP connection */
    {
        uint8_t qa[512], qaaaa[512];
        size_t qa_len = build_query(qa, 0x1111, "example.com", 1, 1);
        size_t qaaaa_len = build_query(qaaaa, 0x2222, "example.com", 28, 1);
        uint8_t ra[512], raaaa[512];
        uint8_t pub6[16];
        assert(inet_pton(AF_INET6, "2606:4700:4700::1111", pub6) == 1);
        size_t ra_len = build_response_with_rr(ra, qa, qa_len, 1, pub4, 4, false);
        size_t raaaa_len = build_response_with_rr(raaaa, qaaaa, qaaaa_len, 28, pub6, 16, false);

        uint8_t pipelined[4 + 1024];
        size_t plen = 0;
        pipelined[plen++] = (uint8_t)(qa_len >> 8);
        pipelined[plen++] = (uint8_t)(qa_len & 0xffU);
        memcpy(pipelined + plen, qa, qa_len); plen += qa_len;
        pipelined[plen++] = (uint8_t)(qaaaa_len >> 8);
        pipelined[plen++] = (uint8_t)(qaaaa_len & 0xffU);
        memcpy(pipelined + plen, qaaaa, qaaaa_len); plen += qaaaa_len;

        assert(socketpair(AF_UNIX, SOCK_STREAM, 0, sp) == 0);
        assert(dns_proxy_accept_tcp(proxy, sp[0], 2500));
        assert(send(sp[1], pipelined, plen, 0) == (ssize_t)plen);
        assert(shutdown(sp[1], SHUT_WR) == 0);

        /* First recv reads BOTH queries + EOF; starts query 1 immediately */
        dns_proxy_tcp_handle_guest(proxy, 0, 2500, &nets);
        assert(proxy->tcp_sessions[0].guest_eof);
        assert(proxy->tcp_sessions[0].guest_rx_len == 2 + qaaaa_len);

        /* Completing query 1 flushes reply 1 AND immediately starts pipelined query 2! */
        drive_tcp_upstream_reply(proxy, 0, srv, &nets, 2500, ra, ra_len);
        assert(proxy->tcp_sessions[0].state == DNS_TCP_UPSTREAM_IO);
        assert(proxy->tcp_sessions[0].guest_rx_len == 0);

        /* Completing query 2 flushes reply 2 AND closes session cleanly (guest_eof && rx_len == 0) */
        drive_tcp_upstream_reply(proxy, 0, srv, &nets, 2500, raaaa, raaaa_len);
        assert(proxy->tcp_sessions[0].state == DNS_TCP_INACTIVE);

        uint8_t g1[512], g2[512];
        size_t n1 = recv_tcp_dns_frame(sp[1], g1, sizeof(g1));
        size_t n2 = recv_tcp_dns_frame(sp[1], g2, sizeof(g2));
        assert(n1 == 2 + ra_len && g1[2] == 0x11 && g1[3] == 0x11 && (g1[5] & 0x0f) == 0);
        assert(n2 == 2 + raaaa_len && g2[2] == 0x22 && g2[3] == 0x22 && (g2[5] & 0x0f) == 0);
        uint8_t eof_byte;
        assert(recv(sp[1], &eof_byte, 1, 0) == 0);
        close(sp[1]);
    }

    /* 2d. Sequential queries on one persistent TCP connection:
     *     localhost (NXDOMAIN) -> public A (NOERROR) -> rebind A (REFUSED) -> public AAAA (NOERROR)
     *     followed by idle timeout closing the connection cleanly. */
    {
        uint8_t qa[512], qrebind[512], qaaaa[512];
        size_t qa_len = build_query(qa, 0x4101, "example.com", 1, 1);
        size_t qreb_len = build_query(qrebind, 0x4102, "rebind.example.com", 1, 1);
        size_t qaaaa_len = build_query(qaaaa, 0x4103, "example.com", 28, 1);
        uint8_t ra[512], rreb[512], raaaa[512];
        uint8_t pub6[16];
        assert(inet_pton(AF_INET6, "2606:4700:4700::1111", pub6) == 1);
        size_t ra_len = build_response_with_rr(ra, qa, qa_len, 1, pub4, 4, false);
        size_t rreb_len = build_response_with_rr(rreb, qrebind, qreb_len, 1, priv4, 4, false);
        size_t raaaa_len = build_response_with_rr(raaaa, qaaaa, qaaaa_len, 28, pub6, 16, false);

        assert(socketpair(AF_UNIX, SOCK_STREAM, 0, sp) == 0);
        assert(dns_proxy_accept_tcp(proxy, sp[0], 2600));

        /* Query 1: localhost -> NXDOMAIN */
        assert(send(sp[1], wire, 2 + lqlen, 0) == (ssize_t)(2 + lqlen));
        dns_proxy_tcp_handle_guest(proxy, 0, 2600, &nets);
        assert(proxy->tcp_sessions[0].state == DNS_TCP_READ_GUEST);
        size_t gn = recv_tcp_dns_frame(sp[1], rbuf, sizeof(rbuf));
        assert(gn >= 14 && rbuf[2] == 0x33 && rbuf[3] == 0x44 && (rbuf[5] & 0x0f) == 3);

        /* Query 2: public A -> NOERROR */
        uint8_t w2[2 + 512];
        w2[0] = (uint8_t)(qa_len >> 8); w2[1] = (uint8_t)(qa_len & 0xffU);
        memcpy(w2 + 2, qa, qa_len);
        assert(send(sp[1], w2, 2 + qa_len, 0) == (ssize_t)(2 + qa_len));
        dns_proxy_tcp_handle_guest(proxy, 0, 2700, &nets);
        drive_tcp_upstream_reply(proxy, 0, srv, &nets, 2700, ra, ra_len);
        assert(proxy->tcp_sessions[0].state == DNS_TCP_READ_GUEST);
        gn = recv_tcp_dns_frame(sp[1], rbuf, sizeof(rbuf));
        assert(gn == 2 + ra_len && rbuf[2] == 0x41 && rbuf[3] == 0x01 && (rbuf[5] & 0x0f) == 0);

        /* Query 3: rebinding 127.0.0.1 -> REFUSED (connection stays alive!) */
        w2[0] = (uint8_t)(qreb_len >> 8); w2[1] = (uint8_t)(qreb_len & 0xffU);
        memcpy(w2 + 2, qrebind, qreb_len);
        assert(send(sp[1], w2, 2 + qreb_len, 0) == (ssize_t)(2 + qreb_len));
        dns_proxy_tcp_handle_guest(proxy, 0, 2800, &nets);
        drive_tcp_upstream_reply(proxy, 0, srv, &nets, 2800, rreb, rreb_len);
        assert(proxy->tcp_sessions[0].state == DNS_TCP_READ_GUEST);
        gn = recv_tcp_dns_frame(sp[1], rbuf, sizeof(rbuf));
        assert(gn >= 14 && rbuf[2] == 0x41 && rbuf[3] == 0x02 && (rbuf[5] & 0x0f) == 5);

        /* Query 4: public AAAA -> NOERROR */
        w2[0] = (uint8_t)(qaaaa_len >> 8); w2[1] = (uint8_t)(qaaaa_len & 0xffU);
        memcpy(w2 + 2, qaaaa, qaaaa_len);
        assert(send(sp[1], w2, 2 + qaaaa_len, 0) == (ssize_t)(2 + qaaaa_len));
        dns_proxy_tcp_handle_guest(proxy, 0, 2900, &nets);
        drive_tcp_upstream_reply(proxy, 0, srv, &nets, 2900, raaaa, raaaa_len);
        assert(proxy->tcp_sessions[0].state == DNS_TCP_READ_GUEST);
        gn = recv_tcp_dns_frame(sp[1], rbuf, sizeof(rbuf));
        assert(gn == 2 + raaaa_len && rbuf[2] == 0x41 && rbuf[3] == 0x03 && (rbuf[5] & 0x0f) == 0);

        /* Idle timeout closes persistent connection cleanly */
        dns_proxy_tick(proxy, 2900 + DNS_PROXY_TCP_IDLE_TIMEOUT_NS - 1, NULL, NULL);
        assert(proxy->tcp_sessions[0].state == DNS_TCP_READ_GUEST);
        dns_proxy_tick(proxy, 2900 + DNS_PROXY_TCP_IDLE_TIMEOUT_NS, NULL, NULL);
        assert(proxy->tcp_sessions[0].state == DNS_TCP_INACTIVE);
        close(sp[1]);
    }

    /* 2e. Per-connection query cap (DNS_PROXY_TCP_MAX_QUERIES) closes cleanly after cap */
    {
        assert(socketpair(AF_UNIX, SOCK_STREAM, 0, sp) == 0);
        assert(dns_proxy_accept_tcp(proxy, sp[0], 2950));
        for (uint32_t i = 0; i < DNS_PROXY_TCP_MAX_QUERIES; ++i) {
            assert(send(sp[1], wire, 2 + lqlen, 0) == (ssize_t)(2 + lqlen));
            dns_proxy_tcp_handle_guest(proxy, 0, 2950, &nets);
            size_t gn = recv_tcp_dns_frame(sp[1], rbuf, sizeof(rbuf));
            assert(gn >= 14 && (rbuf[5] & 0x0f) == 3);
        }
        assert(proxy->tcp_sessions[0].state == DNS_TCP_INACTIVE);
        close(sp[1]);
    }

    /* 3. UDP TC=1 reply transparently upgrades to upstream TCP and returns full answer when it fits */
    int udp_srv = socket(AF_INET, SOCK_DGRAM, 0);
    assert(udp_srv >= 0);
    struct sockaddr_in usin = {0};
    usin.sin_family = AF_INET;
    usin.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    usin.sin_port = 0;
    assert(bind(udp_srv, (struct sockaddr *)&usin, sizeof(usin)) == 0);
    socklen_t uslen = sizeof(usin);
    assert(getsockname(udp_srv, (struct sockaddr *)&usin, &uslen) == 0);

    /* Point TCP mock at same port? Simpler: pre-populate pending UDP pointing at udp_srv and resolver[0] at TCP srv! */
    int client_udp = socket(AF_INET, SOCK_DGRAM, 0);
    assert(client_udp >= 0);
    struct sockaddr_in csin = {0};
    csin.sin_family = AF_INET;
    csin.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    csin.sin_port = 0;
    assert(bind(client_udp, (struct sockaddr *)&csin, sizeof(csin)) == 0);
    socklen_t cslen = sizeof(csin);
    assert(getsockname(client_udp, (struct sockaddr *)&csin, &cslen) == 0);

    /* Send truncated (TC=1) UDP reply from udp_srv -> client_udp */
    uint8_t tc_udp[512];
    size_t tc_len = build_large_response(tc_udp, q, qlen, 0, NULL);
    tc_udp[0] = 0xaa; tc_udp[1] = 0xbb;
    tc_udp[2] |= 0x02; /* TC=1 */
    assert(sendto(udp_srv, tc_udp, tc_len, 0, (struct sockaddr *)&csin, sizeof(csin)) == (ssize_t)tc_len);

    struct dns_pending *p0 = &proxy->pending[0];
    memset(p0, 0, sizeof(*p0));
    p0->active = true;
    p0->fd = client_udp;
    p0->created_ns = 3000;
    p0->attempt_ns = 3000;
    p0->resolver_index = 0;
    p0->guest_txid = 0x8811;
    p0->upstream_txid = 0xaabb;
    p0->ip_family = AF_INET;
    p0->guest_port = 54321;
    p0->guest_udp_cap = 1232;
    uint8_t gip[4] = {10, 0, 2, 15}, sip[4] = {10, 0, 2, 3};
    memcpy(p0->guest_ip, gip, 4);
    memcpy(p0->server_ip, sip, 4);
    memcpy(p0->query_copy, q, qlen);
    p0->query_len = qlen;
    p0->question_end = qlen;
    memcpy(&p0->upstream.addr, &usin, sizeof(usin));
    p0->upstream.addrlen = sizeof(usin);

    struct captured_reply ucap = {0};
    dns_proxy_handle_readable(proxy, 0, 3000, &nets, capture_reply_cb, &ucap);
    /* Must NOT have emitted truncated reply yet; instead upgraded into tcp_sessions[0]! */
    assert(!p0->active);
    assert(ucap.count == 0);
    assert(proxy->tcp_sessions[0].state == DNS_TCP_UPSTREAM_IO);
    assert(proxy->tcp_sessions[0].udp_upgrade);

    int conn = accept(srv, NULL, NULL);
    assert(conn >= 0);
    struct pollfd pfd2 = {.fd = proxy->tcp_sessions[0].upstream_fd, .events = POLLOUT};
    assert(poll(&pfd2, 1, 2000) == 1);
    dns_proxy_tcp_handle_upstream(proxy, 0, 3000, &nets, capture_reply_cb, &ucap);
    uint8_t up_in[512];
    size_t ugot2 = 0;
    while (ugot2 < 2 + qlen) {
        ssize_t n = recv(conn, up_in + ugot2, (2 + qlen) - ugot2, 0);
        assert(n > 0);
        ugot2 += (size_t)n;
    }
    uint16_t up_txid = (uint16_t)((up_in[2] << 8) | up_in[3]);

    /* Return a 900-byte scrubbed answer (< guest_udp_cap 1232): delivered over UDP with TC=0! */
    uint8_t med_ok[2 + 1400];
    size_t med_len = build_large_response(med_ok + 2, q, qlen, 4, pub4);
    assert(med_len > 512 && med_len <= 1232);
    med_ok[2] = (uint8_t)(up_txid >> 8);
    med_ok[3] = (uint8_t)(up_txid & 0xffU);
    med_ok[0] = (uint8_t)(med_len >> 8);
    med_ok[1] = (uint8_t)(med_len & 0xffU);
    assert(send(conn, med_ok, 2 + med_len, 0) == (ssize_t)(2 + med_len));
    close(conn);

    for (int spin = 0; spin < 50 && ucap.count == 0; ++spin) {
        struct pollfd upfd = {.fd = proxy->tcp_sessions[0].upstream_fd, .events = POLLIN};
        (void)poll(&upfd, 1, 500);
        dns_proxy_tcp_handle_upstream(proxy, 0, 3000, &nets, capture_reply_cb, &ucap);
    }
    assert(ucap.count == 1);
    assert(ucap.len == 14 + 20 + 8 + med_len);
    const uint8_t *udns = ucap.frame + 14 + 20 + 8;
    assert(udns[0] == 0x88 && udns[1] == 0x11);
    assert((udns[2] & 0x02) == 0 /* TC=0 */);
    assert((udns[3] & 0x0f) == 0 /* NOERROR */);

    /* 3b & 3c. UDP TC=1 upgrade when full TCP answer exceeds guest_udp_cap (returns TC=1 fallback)
     *          vs when full TCP answer contains a smuggled private IP (returns REFUSED, never TC=1) */
    for (int test_bad = 0; test_bad < 2; ++test_bad) {
        int c2 = socket(AF_INET, SOCK_DGRAM, 0);
        assert(c2 >= 0);
        struct sockaddr_in c2sin = {0};
        c2sin.sin_family = AF_INET;
        c2sin.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
        c2sin.sin_port = 0;
        assert(bind(c2, (struct sockaddr *)&c2sin, sizeof(c2sin)) == 0);
        socklen_t c2len = sizeof(c2sin);
        assert(getsockname(c2, (struct sockaddr *)&c2sin, &c2len) == 0);
        assert(sendto(udp_srv, tc_udp, tc_len, 0, (struct sockaddr *)&c2sin, sizeof(c2sin)) == (ssize_t)tc_len);

        memset(p0, 0, sizeof(*p0));
        p0->active = true;
        p0->fd = c2;
        p0->created_ns = 4000;
        p0->attempt_ns = 4000;
        p0->resolver_index = 0;
        p0->guest_txid = 0x8811;
        p0->upstream_txid = 0xaabb;
        p0->ip_family = AF_INET;
        p0->guest_port = 54322;
        p0->guest_udp_cap = 1232;
        memcpy(p0->guest_ip, gip, 4);
        memcpy(p0->server_ip, sip, 4);
        memcpy(p0->query_copy, q, qlen);
        p0->query_len = qlen;
        p0->question_end = qlen;
        memcpy(&p0->upstream.addr, &usin, sizeof(usin));
        p0->upstream.addrlen = sizeof(usin);

        memset(&ucap, 0, sizeof(ucap));
        dns_proxy_handle_readable(proxy, 0, 4000, &nets, capture_reply_cb, &ucap);
        assert(!p0->active && ucap.count == 0);
        assert(proxy->tcp_sessions[0].state == DNS_TCP_UPSTREAM_IO);

        int cconn = accept(srv, NULL, NULL);
        assert(cconn >= 0);
        struct pollfd cpfd = {.fd = proxy->tcp_sessions[0].upstream_fd, .events = POLLOUT};
        assert(poll(&cpfd, 1, 2000) == 1);
        dns_proxy_tcp_handle_upstream(proxy, 0, 4000, &nets, capture_reply_cb, &ucap);
        size_t cgot = 0;
        while (cgot < 2 + qlen) {
            ssize_t n = recv(cconn, up_in + cgot, (2 + qlen) - cgot, 0);
            assert(n > 0);
            cgot += (size_t)n;
        }
        uint16_t ctxid = (uint16_t)((up_in[2] << 8) | up_in[3]);

        uint8_t big_resp[2 + 4096];
        size_t blen = test_bad ? bad_len : ok_len;
        memcpy(big_resp + 2, test_bad ? large_bad : large_ok, blen);
        big_resp[2] = (uint8_t)(ctxid >> 8);
        big_resp[3] = (uint8_t)(ctxid & 0xffU);
        big_resp[0] = (uint8_t)(blen >> 8);
        big_resp[1] = (uint8_t)(blen & 0xffU);
        assert(send(cconn, big_resp, 2 + blen, 0) == (ssize_t)(2 + blen));
        close(cconn);

        for (int spin = 0; spin < 50 && ucap.count == 0; ++spin) {
            struct pollfd upfd = {.fd = proxy->tcp_sessions[0].upstream_fd, .events = POLLIN};
            (void)poll(&upfd, 1, 500);
            dns_proxy_tcp_handle_upstream(proxy, 0, 4000, &nets, capture_reply_cb, &ucap);
        }
        assert(ucap.count == 1);
        const uint8_t *rdns = ucap.frame + 14 + 20 + 8;
        assert(rdns[0] == 0x88 && rdns[1] == 0x11);
        if (test_bad) {
            assert((rdns[2] & 0x02) == 0 /* TC=0 */);
            assert((rdns[3] & 0x0f) == 5 /* REFUSED */);
        } else {
            assert((rdns[2] & 0x02) != 0 /* TC=1 fallback so guest retries over TCP */);
            assert((rdns[3] & 0x0f) == 0 /* NOERROR */);
        }
    }

    close(udp_srv);
    close(srv);
    dns_proxy_cleanup(proxy);
    free(proxy);
}

static pthread_t g_main_tid;
static pthread_mutex_t g_close_mu = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t g_close_cv = PTHREAD_COND_INITIALIZER;
static int g_stalled_fd = -1;
static bool g_stall_all = false;
static unsigned g_async_closed = 0;

static int gated_tcp_close(int fd) {
    assert(!pthread_equal(pthread_self(), g_main_tid));
    pthread_mutex_lock(&g_close_mu);
    while (g_stall_all || fd == g_stalled_fd) {
        pthread_cond_wait(&g_close_cv, &g_close_mu);
    }
    int rc = close(fd);
    assert(rc == 0);
    g_async_closed++;
    pthread_cond_broadcast(&g_close_cv);
    pthread_mutex_unlock(&g_close_mu);
    return rc;
}

static void wait_async_closed(unsigned expected) {
    pthread_mutex_lock(&g_close_mu);
    for (int i = 0; i < 500 && g_async_closed < expected; ++i) {
        struct timespec delay = { .tv_nsec = 10 * 1000 * 1000 };
        pthread_cond_timedwait_relative_np(&g_close_cv, &g_close_mu, &delay);
    }
    assert(g_async_closed == expected);
    pthread_mutex_unlock(&g_close_mu);
}

static void test_async_tcp_close_does_not_block(void) {
    g_main_tid = pthread_self();
    pthread_mutex_lock(&g_close_mu);
    g_stalled_fd = -1;
    g_stall_all = false;
    g_async_closed = 0;
    pthread_mutex_unlock(&g_close_mu);

    struct egress_host_nets nets;
    egress_host_nets_init(&nets);

    /* Two mock TCP resolvers: silent_srv (accepts and never replies) and working srv. */
    int silent_srv = socket(AF_INET, SOCK_STREAM, 0);
    int srv = socket(AF_INET, SOCK_STREAM, 0);
    assert(silent_srv >= 0 && srv >= 0);
    struct sockaddr_in ssin = {0}, wsin = {0};
    ssin.sin_family = AF_INET;
    ssin.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    wsin.sin_family = AF_INET;
    wsin.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    socklen_t slen = sizeof(ssin), wlen = sizeof(wsin);
    assert(bind(silent_srv, (struct sockaddr *)&ssin, slen) == 0 && listen(silent_srv, 4) == 0);
    assert(getsockname(silent_srv, (struct sockaddr *)&ssin, &slen) == 0);
    assert(bind(srv, (struct sockaddr *)&wsin, wlen) == 0 && listen(srv, 4) == 0);
    assert(getsockname(srv, (struct sockaddr *)&wsin, &wlen) == 0);

    struct dns_proxy *proxy = calloc(1, sizeof(*proxy));
    assert(proxy != NULL);
    dns_proxy_init(proxy);
    dns_proxy_set_tcp_close_fn(proxy, gated_tcp_close);
    proxy->resolver_count = 2;
    memcpy(&proxy->resolvers[0].addr, &wsin, sizeof(wsin));
    proxy->resolvers[0].addrlen = sizeof(wsin);
    memcpy(&proxy->resolvers[1].addr, &wsin, sizeof(wsin));
    proxy->resolvers[1].addrlen = sizeof(wsin);
    proxy->resolvers_loaded_ns = 1000;

    uint8_t q1[512], q2[512], r1[512], r2[512];
    uint8_t pub4[4] = {93, 184, 216, 34};
    size_t q1_len = build_query(q1, 0x7101, "example.com", 1, 1);
    size_t q2_len = build_query(q2, 0x7102, "example.com", 1, 1);
    size_t r1_len = build_response_with_rr(r1, q1, q1_len, 1, pub4, 4, false);
    size_t r2_len = build_response_with_rr(r2, q2, q2_len, 1, pub4, 4, false);

    /* 1. Stall close() on query #1's upstream TCP fd; verify event loop returns immediately
     *    AND query #2 completes and closes on another worker while fd1 is still stalled! */
    int sp[2];
    assert(socketpair(AF_UNIX, SOCK_STREAM, 0, sp) == 0);
    assert(dns_proxy_accept_tcp(proxy, sp[0], 1000));
    uint8_t wire[2 + 512];
    wire[0] = (uint8_t)(q1_len >> 8); wire[1] = (uint8_t)(q1_len & 0xffU);
    memcpy(wire + 2, q1, q1_len);
    assert(send(sp[1], wire, 2 + q1_len, 0) == (ssize_t)(2 + q1_len));
    dns_proxy_tcp_handle_guest(proxy, 0, 1000, &nets);
    int fd1 = proxy->tcp_sessions[0].upstream_fd;
    assert(fd1 >= 0);

    pthread_mutex_lock(&g_close_mu);
    g_stalled_fd = fd1;
    pthread_mutex_unlock(&g_close_mu);

    drive_tcp_upstream_reply(proxy, 0, srv, &nets, 1000, r1, r1_len);
    assert(proxy->tcp_sessions[0].state == DNS_TCP_READ_GUEST);
    assert(proxy->tcp_sessions[0].upstream_fd == -1);
    uint8_t gbuf[512];
    size_t gn = recv_tcp_dns_frame(sp[1], gbuf, sizeof(gbuf));
    assert(gn == 2 + r1_len && gbuf[2] == 0x71 && gbuf[3] == 0x01);

    /* Query #2 on the same connection completes and closes fd2 on worker #2 while fd1 is stalled */
    wire[0] = (uint8_t)(q2_len >> 8); wire[1] = (uint8_t)(q2_len & 0xffU);
    memcpy(wire + 2, q2, q2_len);
    assert(send(sp[1], wire, 2 + q2_len, 0) == (ssize_t)(2 + q2_len));
    dns_proxy_tcp_handle_guest(proxy, 0, 1100, &nets);
    int fd2 = proxy->tcp_sessions[0].upstream_fd;
    assert(fd2 >= 0 && fd2 != fd1);
    drive_tcp_upstream_reply(proxy, 0, srv, &nets, 1100, r2, r2_len);
    gn = recv_tcp_dns_frame(sp[1], gbuf, sizeof(gbuf));
    assert(gn == 2 + r2_len && gbuf[2] == 0x71 && gbuf[3] == 0x02);
    wait_async_closed(1);
    assert(fcntl(fd2, F_GETFD) == -1 && errno == EBADF);

    /* Release stalled fd1 and verify it closes cleanly before proceeding. */
    pthread_mutex_lock(&g_close_mu);
    g_stalled_fd = -1;
    pthread_cond_broadcast(&g_close_cv);
    pthread_mutex_unlock(&g_close_mu);
    wait_async_closed(2);
    assert(fcntl(fd1, F_GETFD) == -1 && errno == EBADF);

    /* 2. Retry path on resolver timeout closes old upstream_fd asynchronously without blocking.
     *    Stall fd_retry BEFORE ticking so the replacement socket cannot reuse its fd number. */
    memcpy(&proxy->resolvers[0].addr, &ssin, sizeof(ssin));
    proxy->resolvers[0].addrlen = sizeof(ssin);
    assert(send(sp[1], wire, 2 + q2_len, 0) == (ssize_t)(2 + q2_len));
    dns_proxy_tcp_handle_guest(proxy, 0, 2000, &nets);
    int silent_conn = accept(silent_srv, NULL, NULL);
    assert(silent_conn >= 0);
    int fd_retry = proxy->tcp_sessions[0].upstream_fd;
    assert(fd_retry >= 0);

    pthread_mutex_lock(&g_close_mu);
    g_stalled_fd = fd_retry;
    pthread_mutex_unlock(&g_close_mu);

    dns_proxy_tick(proxy, 2000 + DNS_PROXY_ATTEMPT_TIMEOUT_NS, NULL, NULL);
    assert(proxy->tcp_sessions[0].state == DNS_TCP_UPSTREAM_IO);
    assert(proxy->tcp_sessions[0].resolver_index == 1);
    assert(proxy->tcp_sessions[0].upstream_fd >= 0 &&
           proxy->tcp_sessions[0].upstream_fd != fd_retry);
    drive_tcp_upstream_reply(proxy, 0, srv, &nets, 2000 + DNS_PROXY_ATTEMPT_TIMEOUT_NS, r2, r2_len);
    gn = recv_tcp_dns_frame(sp[1], gbuf, sizeof(gbuf));
    assert(gn == 2 + r2_len);
    wait_async_closed(3);

    /* Release stalled fd_retry now that no new fd will be allocated before checking EBADF. */
    pthread_mutex_lock(&g_close_mu);
    g_stalled_fd = -1;
    pthread_cond_broadcast(&g_close_cv);
    pthread_mutex_unlock(&g_close_mu);
    wait_async_closed(4);
    assert(fcntl(fd_retry, F_GETFD) == -1 && errno == EBADF);

    close(silent_conn);
    close(sp[1]);
    dns_proxy_tcp_handle_guest(proxy, 0, 3000, &nets);
    assert(proxy->tcp_sessions[0].state == DNS_TCP_INACTIVE);

    /* 3. Back-to-back closes while a single worker is sleeping and stalls on the first fd:
     *    idle_workers < count must spawn worker #2 so the second fd closes promptly. */
    {
        struct dns_proxy *proxy2 = calloc(1, sizeof(*proxy2));
        assert(proxy2 != NULL);
        dns_proxy_init(proxy2);
        dns_proxy_set_tcp_close_fn(proxy2, gated_tcp_close);

        int warm[2];
        assert(pipe(warm) == 0);
        close(warm[0]);
        proxy2->tcp_sessions[0].state = DNS_TCP_READ_GUEST;
        proxy2->tcp_sessions[0].guest_fd = -1;
        proxy2->tcp_sessions[0].upstream_fd = warm[1];
        proxy2->tcp_sessions[0].idle_since_ns = 1000;
        dns_proxy_tick(proxy2, 1000 + DNS_PROXY_TCP_IDLE_TIMEOUT_NS, NULL, NULL);
        wait_async_closed(5);

        /* Wait until worker #1 is back asleep (idle_workers == 1, worker_count == 1). */
        for (int spin = 0; spin < 500; ++spin) {
            pthread_mutex_lock(&proxy2->close_pool.mu);
            bool ready = (proxy2->close_pool.worker_count == 1 &&
                          proxy2->close_pool.idle_workers == 1);
            pthread_mutex_unlock(&proxy2->close_pool.mu);
            if (ready) break;
            usleep(1000);
        }
        pthread_mutex_lock(&proxy2->close_pool.mu);
        assert(proxy2->close_pool.worker_count == 1 && proxy2->close_pool.idle_workers == 1);
        pthread_mutex_unlock(&proxy2->close_pool.mu);

        int pa[2], pb[2];
        assert(pipe(pa) == 0 && pipe(pb) == 0);
        close(pa[0]);
        close(pb[0]);
        pthread_mutex_lock(&g_close_mu);
        g_stalled_fd = pa[1];
        pthread_mutex_unlock(&g_close_mu);

        proxy2->tcp_sessions[0].state = DNS_TCP_READ_GUEST;
        proxy2->tcp_sessions[0].guest_fd = -1;
        proxy2->tcp_sessions[0].upstream_fd = pa[1];
        proxy2->tcp_sessions[0].idle_since_ns = 2000;
        proxy2->tcp_sessions[1].state = DNS_TCP_READ_GUEST;
        proxy2->tcp_sessions[1].guest_fd = -1;
        proxy2->tcp_sessions[1].upstream_fd = pb[1];
        proxy2->tcp_sessions[1].idle_since_ns = 2000;
        dns_proxy_tick(proxy2, 2000 + DNS_PROXY_TCP_IDLE_TIMEOUT_NS, NULL, NULL);

        wait_async_closed(6);
        assert(fcntl(pb[1], F_GETFD) == -1 && errno == EBADF);
        pthread_mutex_lock(&proxy2->close_pool.mu);
        assert(proxy2->close_pool.worker_count >= 2);
        pthread_mutex_unlock(&proxy2->close_pool.mu);

        pthread_mutex_lock(&g_close_mu);
        g_stalled_fd = -1;
        pthread_cond_broadcast(&g_close_cv);
        pthread_mutex_unlock(&g_close_mu);
        wait_async_closed(7);
        assert(fcntl(pa[1], F_GETFD) == -1 && errno == EBADF);
        dns_proxy_cleanup(proxy2);
        free(proxy2);
    }

    /* 4. Bounded backlog fallback: stalling all workers caps queued fds and falls back synchronously */
    pthread_mutex_lock(&g_close_mu);
    g_stall_all = true;
    pthread_mutex_unlock(&g_close_mu);
    bool saw_sync_fallback = false;
    for (size_t i = 0; i < DNS_PROXY_CLOSE_WORKERS + DNS_PROXY_CLOSE_QUEUE_CAP + 4; ++i) {
        int fds[2];
        assert(pipe(fds) == 0);
        close(fds[0]);
        /* Place fd into an inactive session and trigger cleanup via free_tcp_session path */
        proxy->tcp_sessions[0].state = DNS_TCP_READ_GUEST;
        proxy->tcp_sessions[0].guest_fd = -1;
        proxy->tcp_sessions[0].upstream_fd = fds[1];
        proxy->tcp_sessions[0].idle_since_ns = 1000;
        dns_proxy_tick(proxy, 1000 + DNS_PROXY_TCP_IDLE_TIMEOUT_NS, NULL, NULL);
        if (fcntl(fds[1], F_GETFD) == -1 && errno == EBADF) {
            saw_sync_fallback = true;
            break;
        }
    }
    assert(saw_sync_fallback);

    pthread_mutex_lock(&g_close_mu);
    g_stall_all = false;
    pthread_cond_broadcast(&g_close_cv);
    pthread_mutex_unlock(&g_close_mu);

    dns_proxy_cleanup(proxy);
    assert(!proxy->close_pool.initialized && proxy->close_pool.count == 0);
    free(proxy);
    close(silent_srv);
    close(srv);
}

int main(void) {
    struct rlimit rl;
    if (getrlimit(RLIMIT_NOFILE, &rl) == 0 && rl.rlim_cur < 1024) {
        rl.rlim_cur = rl.rlim_max < 1024 ? rl.rlim_max : 1024;
        (void)setrlimit(RLIMIT_NOFILE, &rl);
    }
    test_query_validation();
    test_response_rebinding_and_scrubbing();
    test_resolver_fallback_and_servfail();
    test_large_tcp_dns_and_tc_upgrade();
    test_async_tcp_close_does_not_block();
    puts("dns_proxy.test: PASS");
    return 0;
}
