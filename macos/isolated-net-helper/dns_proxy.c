#include "dns_proxy.h"

#include <arpa/inet.h>
#include <ctype.h>
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#define DNS_MAX_POINTER_HOPS 16
#define DNS_MAX_RECORDS 256

static uint16_t read_be16(const uint8_t *p) {
    return (uint16_t)(((uint16_t)p[0] << 8) | p[1]);
}

static void write_be16(uint8_t *p, uint16_t v) {
    p[0] = (uint8_t)(v >> 8);
    p[1] = (uint8_t)(v & 0xffU);
}

static bool ascii_ends_with_label(const char *name, const char *suffix) {
    size_t nlen = strlen(name);
    size_t slen = strlen(suffix);
    if (nlen < slen) {
        return false;
    }
    if (nlen == slen) {
        return strcmp(name, suffix) == 0;
    }
    return name[nlen - slen - 1] == '.' && strcmp(name + nlen - slen, suffix) == 0;
}

static bool parse_uncompressed_name(const uint8_t *packet, size_t len, size_t *offset,
                                    char out[256]) {
    size_t pos = *offset;
    size_t out_len = 0;
    while (pos < len) {
        uint8_t label_len = packet[pos++];
        if (label_len == 0) {
            if (out) {
                out[out_len] = '\0';
            }
            *offset = pos;
            return true;
        }
        if ((label_len & 0xc0U) != 0 || label_len > 63 || pos + label_len > len) {
            return false;
        }
        if (out_len > 0) {
            if (out_len + 1 >= 255) {
                return false;
            }
            if (out) {
                out[out_len] = '.';
            }
            out_len++;
        }
        if (out_len + label_len >= 255) {
            return false;
        }
        for (size_t i = 0; i < label_len; ++i) {
            uint8_t c = packet[pos++];
            if (c == 0) {
                return false;
            }
            if (out) {
                out[out_len] = (char)tolower((unsigned char)c);
            }
            out_len++;
        }
    }
    return false;
}

static bool skip_dns_name(const uint8_t *packet, size_t len, size_t *offset) {
    size_t pos = *offset;
    size_t end_pos = 0;
    bool jumped = false;
    unsigned hops = 0;
    size_t walked = 0;

    while (pos < len) {
        if (++walked > 256) {
            return false;
        }
        uint8_t b = packet[pos];
        if (b == 0) {
            pos++;
            *offset = jumped ? end_pos : pos;
            return true;
        }
        if ((b & 0xc0U) == 0xc0U) {
            if (pos + 1 >= len || ++hops > DNS_MAX_POINTER_HOPS) {
                return false;
            }
            size_t target = (size_t)(((b & 0x3fU) << 8) | packet[pos + 1]);
            if (target >= len) {
                return false;
            }
            if (!jumped) {
                end_pos = pos + 2;
                jumped = true;
            }
            pos = target;
            continue;
        }
        if ((b & 0xc0U) != 0 || b > 63 || pos + 1 + b > len) {
            return false;
        }
        pos += 1 + b;
    }
    return false;
}

static bool reverse_arpa_is_non_public(const char *qname, const struct egress_host_nets *host_nets) {
    if (ascii_ends_with_label(qname, "in-addr.arpa")) {
        size_t prefix_len = strlen(qname) - strlen("in-addr.arpa");
        if (prefix_len == 0) {
            return true;
        }
        char copy[256];
        if (prefix_len >= sizeof(copy)) {
            return true;
        }
        memcpy(copy, qname, prefix_len - 1);
        copy[prefix_len - 1] = '\0';

        unsigned octets[4] = {0, 0, 0, 0};
        size_t count = 0;
        char *cursor = copy;
        while (*cursor) {
            if (count >= 4) {
                return true;
            }
            char *dot = strchr(cursor, '.');
            if (dot) {
                *dot = '\0';
            }
            if (*cursor == '\0') {
                return true;
            }
            char *end = NULL;
            unsigned long v = strtoul(cursor, &end, 10);
            if (!end || *end != '\0' || v > 255) {
                return true;
            }
            octets[count++] = (unsigned)v;
            if (!dot) {
                break;
            }
            cursor = dot + 1;
        }
        if (count != 4) {
            return true;
        }
        uint32_t ip_host = ((uint32_t)octets[3] << 24) | ((uint32_t)octets[2] << 16) |
                           ((uint32_t)octets[1] << 8) | (uint32_t)octets[0];
        return !egress_ipv4_is_public_unicast(htonl(ip_host), host_nets);
    }

    if (ascii_ends_with_label(qname, "ip6.arpa")) {
        size_t prefix_len = strlen(qname) - strlen("ip6.arpa");
        if (prefix_len == 0 || prefix_len >= 256) {
            return true;
        }
        uint8_t nibbles[32];
        size_t count = 0;
        size_t pos = 0;
        while (pos + 1 <= prefix_len - 1) {
            if (count >= 32) {
                return true;
            }
            char c = qname[pos++];
            uint8_t v;
            if (c >= '0' && c <= '9') v = (uint8_t)(c - '0');
            else if (c >= 'a' && c <= 'f') v = (uint8_t)(10 + c - 'a');
            else return true;
            nibbles[count++] = v;
            if (pos < prefix_len - 1) {
                if (qname[pos++] != '.') {
                    return true;
                }
            }
        }
        if (count != 32) {
            return true;
        }
        uint8_t ip6[16];
        memset(ip6, 0, sizeof(ip6));
        for (size_t i = 0; i < count; ++i) {
            uint8_t n = nibbles[count - 1 - i];
            if ((i & 1U) == 0) {
                ip6[i / 2] |= (uint8_t)(n << 4);
            } else {
                ip6[i / 2] |= n;
            }
        }
        return !egress_ipv6_is_public_unicast(ip6, 0, host_nets);
    }

    return false;
}

static bool qname_is_blocked_local(const char *qname, const struct egress_host_nets *host_nets) {
    if (!qname || qname[0] == '\0') {
        return true;
    }
    if (strchr(qname, '.') == NULL) {
        return true;
    }
    static const char *const local_suffixes[] = {
        "local",
        "localhost",
        "lan",
        "home.arpa",
        "localdomain",
        "internal",
    };
    for (size_t i = 0; i < sizeof(local_suffixes) / sizeof(local_suffixes[0]); ++i) {
        if (ascii_ends_with_label(qname, local_suffixes[i])) {
            return true;
        }
    }
    return reverse_arpa_is_non_public(qname, host_nets);
}

enum dns_query_verdict dns_validate_query(const uint8_t *packet, size_t len,
                                          const struct egress_host_nets *host_nets,
                                          struct dns_parsed_query *out) {
    if (!packet || len < 12 || len > DNS_PROXY_MAX_UDP_PAYLOAD) {
        return DNS_QUERY_DROP;
    }
    uint16_t txid = read_be16(packet);
    uint16_t flags = read_be16(packet + 2);
    uint16_t qdcount = read_be16(packet + 4);
    uint16_t ancount = read_be16(packet + 6);
    uint16_t nscount = read_be16(packet + 8);
    uint16_t arcount = read_be16(packet + 10);

    /* Must be a standard query (QR=0, OPCODE=0) with exactly 1 question. */
    if ((flags & 0x8000U) != 0 || ((flags >> 11) & 0x0fU) != 0) {
        return DNS_QUERY_DROP;
    }
    if (qdcount != 1 || ancount != 0 || nscount != 0 || arcount > 1) {
        return DNS_QUERY_DROP;
    }

    size_t offset = 12;
    char qname[256];
    if (!parse_uncompressed_name(packet, len, &offset, qname)) {
        return DNS_QUERY_DROP;
    }
    if (offset + 4 > len) {
        return DNS_QUERY_DROP;
    }
    uint16_t qtype = read_be16(packet + offset);
    uint16_t qclass = read_be16(packet + offset + 2);
    offset += 4;
    size_t question_end = offset;

    uint16_t edns_udp_size = 512;
    if (arcount == 1) {
        /* Only a single well-formed EDNS0 OPT record (root name + type 41) is allowed. */
        if (offset + 11 > len || packet[offset] != 0) {
            return DNS_QUERY_DROP;
        }
        uint16_t rtype = read_be16(packet + offset + 1);
        uint16_t advertised = read_be16(packet + offset + 3);
        uint16_t rdlen = read_be16(packet + offset + 9);
        if (rtype != 41 || offset + 11 + rdlen != len) {
            return DNS_QUERY_DROP;
        }
        if (advertised > edns_udp_size) {
            edns_udp_size = advertised > DNS_PROXY_MAX_UDP_PAYLOAD
                ? DNS_PROXY_MAX_UDP_PAYLOAD
                : advertised;
        }
    } else if (offset != len) {
        return DNS_QUERY_DROP;
    }

    if (out) {
        out->txid = txid;
        out->flags = flags;
        out->question_end = question_end;
        out->qtype = qtype;
        out->qclass = qclass;
        out->edns_udp_size = edns_udp_size;
        strlcpy(out->qname, qname, sizeof(out->qname));
    }

    if (qclass != 1 || qtype == 251 || qtype == 252 || qtype == 255) {
        return DNS_QUERY_REFUSED;
    }
    if (qname_is_blocked_local(qname, host_nets)) {
        return DNS_QUERY_NXDOMAIN;
    }
    return DNS_QUERY_FORWARD;
}

static bool svcb_rdata_is_allowed(const uint8_t *rdata, size_t rdlen,
                                  const struct egress_host_nets *host_nets) {
    if (rdlen < 3) {
        return false;
    }
    size_t offset = 2;
    if (!parse_uncompressed_name(rdata, rdlen, &offset, NULL)) {
        return false;
    }
    while (offset < rdlen) {
        if (offset + 4 > rdlen) {
            return false;
        }
        uint16_t key = read_be16(rdata + offset);
        uint16_t vlen = read_be16(rdata + offset + 2);
        offset += 4;
        if (offset + vlen > rdlen) {
            return false;
        }
        if (key == 4) { /* ipv4hint */
            if (vlen == 0 || (vlen % 4) != 0) {
                return false;
            }
            for (size_t i = 0; i < vlen; i += 4) {
                uint32_t ip_be;
                memcpy(&ip_be, rdata + offset + i, 4);
                if (!egress_ipv4_is_public_unicast(ip_be, host_nets)) {
                    return false;
                }
            }
        } else if (key == 6) { /* ipv6hint */
            if (vlen == 0 || (vlen % 16) != 0) {
                return false;
            }
            for (size_t i = 0; i < vlen; i += 16) {
                if (!egress_ipv6_is_public_unicast(rdata + offset + i, 0, host_nets)) {
                    return false;
                }
            }
        }
        offset += vlen;
    }
    return true;
}

bool dns_response_is_allowed(const uint8_t *packet, size_t len,
                             const uint8_t *expected_query, size_t expected_question_end,
                             const struct egress_host_nets *host_nets) {
    if (!packet || len < 12 || len > DNS_PROXY_MAX_TCP_PAYLOAD) {
        return false;
    }
    uint16_t flags = read_be16(packet + 2);
    if ((flags & 0x8000U) == 0) {
        return false;
    }
    uint16_t qdcount = read_be16(packet + 4);
    uint16_t ancount = read_be16(packet + 6);
    uint16_t nscount = read_be16(packet + 8);
    uint16_t arcount = read_be16(packet + 10);

    size_t offset = 12;
    if (qdcount > 1) {
        return false;
    }
    if (qdcount == 1) {
        if (expected_query && expected_question_end > 12) {
            size_t qlen = expected_question_end - 12;
            if (offset + qlen > len || memcmp(packet + 12, expected_query + 12, qlen) != 0) {
                /* Fallback: compare parsed name/type/class in case upstream changed case. */
                size_t check_off = 12;
                char resp_name[256];
                char exp_name[256];
                size_t exp_off = 12;
                if (!parse_uncompressed_name(packet, len, &check_off, resp_name) ||
                    check_off + 4 > len ||
                    !parse_uncompressed_name(expected_query, expected_question_end, &exp_off, exp_name) ||
                    exp_off + 4 != expected_question_end ||
                    strcmp(resp_name, exp_name) != 0 ||
                    memcmp(packet + check_off, expected_query + exp_off, 4) != 0) {
                    return false;
                }
                offset = check_off + 4;
            } else {
                offset += qlen;
            }
        } else {
            if (!skip_dns_name(packet, len, &offset) || offset + 4 > len) {
                return false;
            }
            offset += 4;
        }
    }

    uint32_t total_rr = (uint32_t)ancount + (uint32_t)nscount + (uint32_t)arcount;
    if (total_rr > DNS_MAX_RECORDS) {
        return false;
    }

    for (uint32_t i = 0; i < total_rr; ++i) {
        if (!skip_dns_name(packet, len, &offset)) {
            return false;
        }
        if (offset + 10 > len) {
            return false;
        }
        uint16_t rtype = read_be16(packet + offset);
        uint16_t rclass = read_be16(packet + offset + 2);
        uint16_t rdlen = read_be16(packet + offset + 8);
        offset += 10;
        if (offset + rdlen > len) {
            return false;
        }
        const uint8_t *rdata = packet + offset;

        if (rclass == 1 && rtype == 1) { /* A */
            if (rdlen != 4) {
                return false;
            }
            uint32_t ip_be;
            memcpy(&ip_be, rdata, 4);
            if (!egress_ipv4_is_public_unicast(ip_be, host_nets)) {
                return false;
            }
        } else if (rclass == 1 && rtype == 28) { /* AAAA */
            if (rdlen != 16) {
                return false;
            }
            if (!egress_ipv6_is_public_unicast(rdata, 0, host_nets)) {
                return false;
            }
        } else if (rclass == 1 && (rtype == 64 || rtype == 65)) { /* SVCB / HTTPS */
            if (!svcb_rdata_is_allowed(rdata, rdlen, host_nets)) {
                return false;
            }
        }
        offset += rdlen;
    }

    return true;
}

size_t dns_build_error_reply(const uint8_t *query, size_t question_end,
                             uint16_t txid, uint8_t rcode,
                             uint8_t *out, size_t out_cap) {
    if (!query || question_end < 12 || question_end > out_cap) {
        return 0;
    }
    memcpy(out, query, question_end);
    write_be16(out, txid);
    uint16_t req_flags = read_be16(query + 2);
    /* QR=1, preserve RD (0x0100), set RA (0x0080), set RCODE. */
    uint16_t resp_flags = (uint16_t)(0x8080U | (req_flags & 0x0100U) | (rcode & 0x0fU));
    write_be16(out + 2, resp_flags);
    write_be16(out + 4, 1);
    write_be16(out + 6, 0);
    write_be16(out + 8, 0);
    write_be16(out + 10, 0);
    return question_end;
}

static uint16_t checksum_finish(uint32_t sum) {
    while (sum >> 16) {
        sum = (sum & 0xffffU) + (sum >> 16);
    }
    return (uint16_t)(~sum & 0xffffU);
}

static uint32_t checksum_add(uint32_t sum, const uint8_t *data, size_t len) {
    size_t i = 0;
    while (i + 1 < len) {
        sum += ((uint32_t)data[i] << 8) | data[i + 1];
        i += 2;
    }
    if (i < len) {
        sum += (uint32_t)data[i] << 8;
    }
    return sum;
}

size_t dns_wrap_udp_reply_frame(int ip_family,
                                const uint8_t guest_mac[6], const uint8_t server_mac[6],
                                const uint8_t guest_ip[16], const uint8_t server_ip[16],
                                uint16_t guest_port,
                                const uint8_t *dns_payload, size_t dns_len,
                                uint8_t *out, size_t out_cap) {
    if (!dns_payload || dns_len > DNS_PROXY_MAX_UDP_PAYLOAD) {
        return 0;
    }
    if (ip_family == AF_INET) {
        size_t udp_len = 8 + dns_len;
        size_t ip_len = 20 + udp_len;
        size_t total = 14 + ip_len;
        if (total > out_cap) {
            return 0;
        }
        memcpy(out, guest_mac, 6);
        memcpy(out + 6, server_mac, 6);
        write_be16(out + 12, 0x0800U);

        uint8_t *ip = out + 14;
        memset(ip, 0, 20);
        ip[0] = 0x45;
        write_be16(ip + 2, (uint16_t)ip_len);
        write_be16(ip + 4, (uint16_t)(arc4random() & 0xffffU));
        ip[8] = 64;
        ip[9] = IPPROTO_UDP;
        memcpy(ip + 12, server_ip, 4);
        memcpy(ip + 16, guest_ip, 4);
        write_be16(ip + 10, checksum_finish(checksum_add(0, ip, 20)));

        uint8_t *udp = ip + 20;
        write_be16(udp, 53);
        write_be16(udp + 2, guest_port);
        write_be16(udp + 4, (uint16_t)udp_len);
        write_be16(udp + 6, 0);
        memcpy(udp + 8, dns_payload, dns_len);

        uint32_t sum = 0;
        sum = checksum_add(sum, server_ip, 4);
        sum = checksum_add(sum, guest_ip, 4);
        sum += IPPROTO_UDP;
        sum += (uint32_t)udp_len;
        sum = checksum_add(sum, udp, udp_len);
        uint16_t csum = checksum_finish(sum);
        write_be16(udp + 6, csum == 0 ? 0xffffU : csum);
        return total;
    }

    if (ip_family == AF_INET6) {
        size_t udp_len = 8 + dns_len;
        size_t total = 14 + 40 + udp_len;
        if (total > out_cap) {
            return 0;
        }
        memcpy(out, guest_mac, 6);
        memcpy(out + 6, server_mac, 6);
        write_be16(out + 12, 0x86ddU);

        uint8_t *ip6 = out + 14;
        memset(ip6, 0, 40);
        ip6[0] = 0x60;
        write_be16(ip6 + 4, (uint16_t)udp_len);
        ip6[6] = IPPROTO_UDP;
        ip6[7] = 64;
        memcpy(ip6 + 8, server_ip, 16);
        memcpy(ip6 + 24, guest_ip, 16);

        uint8_t *udp = ip6 + 40;
        write_be16(udp, 53);
        write_be16(udp + 2, guest_port);
        write_be16(udp + 4, (uint16_t)udp_len);
        write_be16(udp + 6, 0);
        memcpy(udp + 8, dns_payload, dns_len);

        uint32_t sum = 0;
        sum = checksum_add(sum, server_ip, 16);
        sum = checksum_add(sum, guest_ip, 16);
        sum += (uint32_t)udp_len;
        sum += IPPROTO_UDP;
        sum = checksum_add(sum, udp, udp_len);
        uint16_t csum = checksum_finish(sum);
        write_be16(udp + 6, csum == 0 ? 0xffffU : csum);
        return total;
    }

    return 0;
}

static void add_resolver_v4(struct dns_proxy *proxy, struct in_addr addr) {
    if (proxy->resolver_count >= DNS_PROXY_MAX_RESOLVERS) {
        return;
    }
    uint32_t host = ntohl(addr.s_addr);
    /* Never talk to loopback/unspecified/link-local/multicast DNS servers. */
    if ((host & 0xff000000U) == 0x7f000000U || (host & 0xff000000U) == 0x00000000U ||
        (host & 0xffff0000U) == 0xa9fe0000U || host >= 0xe0000000U) {
        return;
    }
    struct sockaddr_in sin;
    memset(&sin, 0, sizeof(sin));
    sin.sin_family = AF_INET;
    sin.sin_port = htons(53);
    sin.sin_addr = addr;
    for (size_t i = 0; i < proxy->resolver_count; ++i) {
        if (proxy->resolvers[i].addr.ss_family == AF_INET &&
            ((struct sockaddr_in *)&proxy->resolvers[i].addr)->sin_addr.s_addr == addr.s_addr) {
            return;
        }
    }
    memcpy(&proxy->resolvers[proxy->resolver_count].addr, &sin, sizeof(sin));
    proxy->resolvers[proxy->resolver_count].addrlen = sizeof(sin);
    proxy->resolver_count++;
}

static void add_resolver_v6(struct dns_proxy *proxy, struct in6_addr addr) {
    if (proxy->resolver_count >= DNS_PROXY_MAX_RESOLVERS) {
        return;
    }
    if (IN6_IS_ADDR_UNSPECIFIED(&addr) || IN6_IS_ADDR_LOOPBACK(&addr) ||
        IN6_IS_ADDR_MULTICAST(&addr) || IN6_IS_ADDR_LINKLOCAL(&addr)) {
        return;
    }
    struct sockaddr_in6 sin6;
    memset(&sin6, 0, sizeof(sin6));
    sin6.sin6_family = AF_INET6;
    sin6.sin6_port = htons(53);
    sin6.sin6_addr = addr;
    for (size_t i = 0; i < proxy->resolver_count; ++i) {
        if (proxy->resolvers[i].addr.ss_family == AF_INET6 &&
            memcmp(&((struct sockaddr_in6 *)&proxy->resolvers[i].addr)->sin6_addr, &addr, 16) == 0) {
            return;
        }
    }
    memcpy(&proxy->resolvers[proxy->resolver_count].addr, &sin6, sizeof(sin6));
    proxy->resolvers[proxy->resolver_count].addrlen = sizeof(sin6);
    proxy->resolver_count++;
}

void dns_proxy_load_resolvers_from_file(struct dns_proxy *proxy, const char *path) {
    proxy->resolver_count = 0;
    if (path) {
        FILE *fp = fopen(path, "r");
        if (fp) {
            char line[256];
            while (fgets(line, sizeof(line), fp) && proxy->resolver_count < DNS_PROXY_MAX_RESOLVERS) {
                char *p = line;
                while (*p == ' ' || *p == '\t') p++;
                if (strncmp(p, "nameserver", 10) != 0 || (p[10] != ' ' && p[10] != '\t')) {
                    continue;
                }
                p += 10;
                while (*p == ' ' || *p == '\t') p++;
                char *end = p;
                while (*end && *end != ' ' && *end != '\t' && *end != '\r' && *end != '\n' && *end != '%') {
                    end++;
                }
                *end = '\0';
                struct in_addr v4;
                struct in6_addr v6;
                if (inet_pton(AF_INET, p, &v4) == 1) {
                    add_resolver_v4(proxy, v4);
                } else if (inet_pton(AF_INET6, p, &v6) == 1) {
                    add_resolver_v6(proxy, v6);
                }
            }
            fclose(fp);
        }
    }
    if (proxy->resolver_count == 0) {
        struct in_addr fallback;
        if (inet_pton(AF_INET, "1.1.1.1", &fallback) == 1) {
            add_resolver_v4(proxy, fallback);
        }
        if (inet_pton(AF_INET, "9.9.9.9", &fallback) == 1) {
            add_resolver_v4(proxy, fallback);
        }
    }
}

static void *close_worker_main(void *arg) {
    struct dns_tcp_close_pool *pool = arg;
    for (;;) {
        pthread_mutex_lock(&pool->mu);
        while (pool->count == 0 && !pool->stopping) {
            pool->idle_workers++;
            pthread_cond_wait(&pool->cv, &pool->mu);
            pool->idle_workers--;
        }
        if (pool->count == 0 && pool->stopping) {
            pthread_mutex_unlock(&pool->mu);
            return NULL;
        }
        int fd = pool->queue[pool->head];
        pool->head = (pool->head + 1) % DNS_PROXY_CLOSE_QUEUE_CAP;
        pool->count--;
        dns_close_fn fn = pool->close_fn ? pool->close_fn : close;
        pthread_mutex_unlock(&pool->mu);

        (void)fn(fd);
    }
}

static bool close_pool_ensure_init(struct dns_tcp_close_pool *pool) {
    if (pool->initialized) {
        return true;
    }
    if (pthread_mutex_init(&pool->mu, NULL) != 0) {
        return false;
    }
    if (pthread_cond_init(&pool->cv, NULL) != 0) {
        pthread_mutex_destroy(&pool->mu);
        return false;
    }
    pool->stopping = false;
    pool->worker_count = 0;
    pool->idle_workers = 0;
    pool->head = 0;
    pool->count = 0;
    if (!pool->close_fn) {
        pool->close_fn = close;
    }
    pool->initialized = true;
    return true;
}

static void tcp_close_upstream_fd(struct dns_proxy *proxy, int fd) {
    if (fd < 0) {
        return;
    }
    int saved_errno = errno;
    if (!proxy || !close_pool_ensure_init(&proxy->close_pool)) {
        (void)close(fd);
        errno = saved_errno;
        return;
    }
    struct dns_tcp_close_pool *pool = &proxy->close_pool;
    pthread_mutex_lock(&pool->mu);
    if (pool->stopping || pool->count >= DNS_PROXY_CLOSE_QUEUE_CAP) {
        pthread_mutex_unlock(&pool->mu);
        (void)close(fd);
        errno = saved_errno;
        return;
    }
    size_t tail = (pool->head + pool->count) % DNS_PROXY_CLOSE_QUEUE_CAP;
    pool->queue[tail] = fd;
    pool->count++;
    if (pool->idle_workers < pool->count && pool->worker_count < DNS_PROXY_CLOSE_WORKERS) {
        pthread_t tid;
        if (pthread_create(&tid, NULL, close_worker_main, pool) == 0) {
            pool->workers[pool->worker_count++] = tid;
        } else if (pool->worker_count == 0) {
            pool->count--;
            pthread_mutex_unlock(&pool->mu);
            (void)close(fd);
            errno = saved_errno;
            return;
        }
    }
    pthread_cond_signal(&pool->cv);
    pthread_mutex_unlock(&pool->mu);
    errno = saved_errno;
}

void dns_proxy_set_tcp_close_fn(struct dns_proxy *proxy, dns_close_fn fn) {
    if (!proxy) {
        return;
    }
    dns_close_fn target = fn ? fn : close;
    if (proxy->close_pool.initialized) {
        pthread_mutex_lock(&proxy->close_pool.mu);
        proxy->close_pool.close_fn = target;
        pthread_mutex_unlock(&proxy->close_pool.mu);
    } else {
        proxy->close_pool.close_fn = target;
    }
}

void dns_proxy_init(struct dns_proxy *proxy) {
    memset(proxy, 0, sizeof(*proxy));
    for (size_t i = 0; i < DNS_PROXY_MAX_PENDING; ++i) {
        proxy->pending[i].fd = -1;
    }
    for (size_t i = 0; i < DNS_PROXY_MAX_TCP_SESSIONS; ++i) {
        proxy->tcp_sessions[i].guest_fd = -1;
        proxy->tcp_sessions[i].upstream_fd = -1;
    }
    (void)close_pool_ensure_init(&proxy->close_pool);
    dns_proxy_load_resolvers_from_file(proxy, "/private/var/run/resolv.conf");
}

static void free_tcp_session(struct dns_proxy *proxy, struct dns_tcp_session *s) {
    if (s->guest_fd >= 0) {
        close(s->guest_fd);
        s->guest_fd = -1;
    }
    if (s->upstream_fd >= 0) {
        tcp_close_upstream_fd(proxy, s->upstream_fd);
        s->upstream_fd = -1;
    }
    s->state = DNS_TCP_INACTIVE;
    s->udp_upgrade = false;
}

void dns_proxy_cleanup(struct dns_proxy *proxy) {
    for (size_t i = 0; i < DNS_PROXY_MAX_PENDING; ++i) {
        if (proxy->pending[i].active && proxy->pending[i].fd >= 0) {
            close(proxy->pending[i].fd);
        }
        proxy->pending[i].active = false;
        proxy->pending[i].fd = -1;
    }
    for (size_t i = 0; i < DNS_PROXY_MAX_TCP_SESSIONS; ++i) {
        free_tcp_session(proxy, &proxy->tcp_sessions[i]);
    }
    if (proxy->close_pool.initialized) {
        struct dns_tcp_close_pool *pool = &proxy->close_pool;
        pthread_mutex_lock(&pool->mu);
        pool->stopping = true;
        pthread_cond_broadcast(&pool->cv);
        size_t nworkers = pool->worker_count;
        pthread_mutex_unlock(&pool->mu);

        for (size_t i = 0; i < nworkers; ++i) {
            (void)pthread_join(pool->workers[i], NULL);
        }
        while (pool->count > 0) {
            int fd = pool->queue[pool->head];
            pool->head = (pool->head + 1) % DNS_PROXY_CLOSE_QUEUE_CAP;
            pool->count--;
            (void)close(fd);
        }
        pthread_cond_destroy(&pool->cv);
        pthread_mutex_destroy(&pool->mu);
        pool->initialized = false;
        pool->stopping = false;
        pool->worker_count = 0;
        pool->idle_workers = 0;
        pool->head = 0;
        pool->count = 0;
    }
}

void dns_proxy_maybe_reload_resolvers(struct dns_proxy *proxy, uint64_t now_ns) {
    const uint64_t interval = 10ULL * 1000000000ULL;
    if (proxy->resolvers_loaded_ns == 0 || now_ns < proxy->resolvers_loaded_ns ||
        now_ns - proxy->resolvers_loaded_ns >= interval) {
        dns_proxy_load_resolvers_from_file(proxy, "/private/var/run/resolv.conf");
        proxy->resolvers_loaded_ns = now_ns ? now_ns : 1;
    }
}

static void free_pending(struct dns_pending *p) {
    if (p->fd >= 0) {
        close(p->fd);
        p->fd = -1;
    }
    p->active = false;
}

static void send_pending_error(const struct dns_pending *entry, uint8_t rcode,
                               dns_send_frame_cb send_cb, void *opaque) {
    if (!send_cb) {
        return;
    }
    uint8_t reply_dns[DNS_PROXY_MAX_UDP_PAYLOAD];
    uint8_t reply_frame[1600];
    size_t rlen = dns_build_error_reply(entry->query_copy, entry->question_end,
                                        entry->guest_txid, rcode,
                                        reply_dns, sizeof(reply_dns));
    if (rlen == 0) {
        return;
    }
    size_t flen = dns_wrap_udp_reply_frame(entry->ip_family,
                                           entry->guest_mac, entry->server_mac,
                                           entry->guest_ip, entry->server_ip,
                                           entry->guest_port,
                                           reply_dns, rlen,
                                           reply_frame, sizeof(reply_frame));
    if (flen > 0) {
        send_cb(reply_frame, flen, opaque);
    }
}

static int set_sock_nonblock_cloexec(int fd) {
    int flags = fcntl(fd, F_GETFL, 0);
    if (flags < 0 || fcntl(fd, F_SETFL, flags | O_NONBLOCK) < 0) {
        return -1;
    }
    if (fcntl(fd, F_SETFD, FD_CLOEXEC) < 0) {
        return -1;
    }
    int one = 1;
    (void)setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
    return 0;
}

static bool tcp_connect_resolver(struct dns_proxy *proxy, struct dns_tcp_session *s,
                                 size_t start_index, uint64_t now_ns) {
    if (s->upstream_fd >= 0) {
        tcp_close_upstream_fd(proxy, s->upstream_fd);
        s->upstream_fd = -1;
    }
    if (s->query_need < 14 || s->query_need > sizeof(s->query_buf)) {
        return false;
    }
    uint16_t upstream_txid = (uint16_t)(arc4random() & 0xffffU);
    write_be16(s->query_buf + 2, upstream_txid);

    for (size_t r = start_index; r < proxy->resolver_count; ++r) {
        struct dns_resolver resolver = proxy->resolvers[r];
        int fd = socket(resolver.addr.ss_family, SOCK_STREAM, 0);
        if (fd < 0) {
            continue;
        }
        if (set_sock_nonblock_cloexec(fd) < 0) {
            tcp_close_upstream_fd(proxy, fd);
            continue;
        }
        int rc = connect(fd, (const struct sockaddr *)&resolver.addr, resolver.addrlen);
        if (rc == 0 || (rc < 0 && errno == EINPROGRESS)) {
            s->upstream_fd = fd;
            s->resolver_index = r;
            s->attempt_ns = now_ns;
            s->upstream_txid = upstream_txid;
            s->query_sent = 0;
            s->resp_got = 0;
            s->resp_need = 0;
            s->state = DNS_TCP_UPSTREAM_IO;
            return true;
        }
        tcp_close_upstream_fd(proxy, fd);
    }
    return false;
}

static void tcp_flush_guest(struct dns_proxy *proxy, struct dns_tcp_session *s, uint64_t now_ns) {
    while (s->guest_fd >= 0 && s->resp_sent < s->resp_need) {
        ssize_t n = send(s->guest_fd, s->resp_buf + s->resp_sent,
                         s->resp_need - s->resp_sent, MSG_DONTWAIT);
        if (n < 0 && errno == EINTR) {
            continue;
        }
        if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) {
            return;
        }
        if (n <= 0) {
            free_tcp_session(proxy, s);
            return;
        }
        s->resp_sent += (size_t)n;
    }
    if (s->resp_sent >= s->resp_need) {
        if (s->queries_served >= DNS_PROXY_TCP_MAX_QUERIES ||
            (s->guest_eof && s->guest_rx_len == 0)) {
            free_tcp_session(proxy, s);
            return;
        }
        s->state = DNS_TCP_READ_GUEST;
        s->idle_since_ns = now_ns;
        s->query_need = 0;
        s->query_sent = 0;
        s->question_end = 0;
        s->resp_got = 0;
        s->resp_need = 0;
        s->resp_sent = 0;
    }
}

static void tcp_deliver_reply(struct dns_proxy *proxy, struct dns_tcp_session *s,
                              const uint8_t *dns_payload, size_t dns_len,
                              bool allow_tc_fallback, uint64_t now_ns,
                              dns_send_frame_cb send_cb, void *opaque) {
    if (s->udp_upgrade) {
        if (send_cb) {
            const uint8_t *out_dns = NULL;
            size_t out_len = 0;
            if (dns_len > 0 && dns_len <= s->guest_udp_cap) {
                out_dns = dns_payload;
                out_len = dns_len;
            } else if (allow_tc_fallback && s->fallback_tc_len > 0) {
                out_dns = s->fallback_tc_reply;
                out_len = s->fallback_tc_len;
            }
            if (out_dns && out_len > 0) {
                uint8_t frame[1600];
                size_t flen = dns_wrap_udp_reply_frame(s->ip_family,
                                                       s->guest_mac, s->server_mac,
                                                       s->guest_ip, s->server_ip,
                                                       s->guest_port,
                                                       out_dns, out_len,
                                                       frame, sizeof(frame));
                if (flen > 0) {
                    send_cb(frame, flen, opaque);
                }
            }
        }
        free_tcp_session(proxy, s);
        return;
    }

    if (s->upstream_fd >= 0) {
        tcp_close_upstream_fd(proxy, s->upstream_fd);
        s->upstream_fd = -1;
    }
    if (!dns_payload || dns_len == 0 || dns_len > DNS_PROXY_MAX_TCP_PAYLOAD) {
        free_tcp_session(proxy, s);
        return;
    }
    write_be16(s->resp_buf, (uint16_t)dns_len);
    if (dns_payload != s->resp_buf + 2) {
        memmove(s->resp_buf + 2, dns_payload, dns_len);
    }
    s->resp_need = 2 + dns_len;
    s->resp_sent = 0;
    s->attempt_ns = now_ns;
    s->state = DNS_TCP_WRITE_GUEST;
    tcp_flush_guest(proxy, s, now_ns);
}

static void tcp_deliver_error(struct dns_proxy *proxy, struct dns_tcp_session *s, uint8_t rcode,
                              uint64_t now_ns,
                              dns_send_frame_cb send_cb, void *opaque) {
    uint8_t err_dns[DNS_PROXY_MAX_UDP_PAYLOAD];
    size_t elen = dns_build_error_reply(s->query_buf + 2, s->question_end,
                                        s->guest_txid, rcode,
                                        err_dns, sizeof(err_dns));
    tcp_deliver_reply(proxy, s, err_dns, elen, false, now_ns, send_cb, opaque);
}

static void tcp_fail_or_retry_upstream(struct dns_proxy *proxy, struct dns_tcp_session *s,
                                       uint64_t now_ns,
                                       dns_send_frame_cb send_cb, void *opaque) {
    bool total_expired = now_ns >= s->created_ns &&
                         now_ns - s->created_ns >= DNS_PROXY_TIMEOUT_NS;
    if (!total_expired && s->resolver_index + 1 < proxy->resolver_count &&
        tcp_connect_resolver(proxy, s, s->resolver_index + 1, now_ns)) {
        return;
    }
    tcp_deliver_error(proxy, s, 2 /* SERVFAIL */, now_ns, send_cb, opaque);
}

static bool start_udp_tc_upgrade(struct dns_proxy *proxy, const struct dns_pending *entry,
                                 const uint8_t *tc_reply, size_t tc_len, uint64_t now_ns) {
    size_t slot = DNS_PROXY_MAX_TCP_SESSIONS;
    for (size_t i = 0; i < DNS_PROXY_MAX_TCP_SESSIONS; ++i) {
        if (proxy->tcp_sessions[i].state == DNS_TCP_INACTIVE) {
            slot = i;
            break;
        }
    }
    if (slot == DNS_PROXY_MAX_TCP_SESSIONS || entry->query_len == 0 ||
        entry->query_len > DNS_PROXY_MAX_UDP_PAYLOAD || tc_len > DNS_PROXY_MAX_UDP_PAYLOAD) {
        return false;
    }

    struct dns_tcp_session *s = &proxy->tcp_sessions[slot];
    memset(s, 0, sizeof(*s));
    s->guest_fd = -1;
    s->upstream_fd = -1;
    s->udp_upgrade = true;
    s->created_ns = now_ns;
    s->attempt_ns = now_ns;
    s->guest_txid = entry->guest_txid;
    s->question_end = entry->question_end;
    write_be16(s->query_buf, (uint16_t)entry->query_len);
    memcpy(s->query_buf + 2, entry->query_copy, entry->query_len);
    s->query_need = 2 + entry->query_len;
    memcpy(s->guest_mac, entry->guest_mac, 6);
    memcpy(s->server_mac, entry->server_mac, 6);
    s->ip_family = entry->ip_family;
    memcpy(s->guest_ip, entry->guest_ip, 16);
    memcpy(s->server_ip, entry->server_ip, 16);
    s->guest_port = entry->guest_port;
    s->guest_udp_cap = entry->guest_udp_cap ? entry->guest_udp_cap : 512;
    memcpy(s->fallback_tc_reply, tc_reply, tc_len);
    s->fallback_tc_len = tc_len;

    if (!tcp_connect_resolver(proxy, s, entry->resolver_index, now_ns)) {
        free_tcp_session(proxy, s);
        return false;
    }
    return true;
}

bool dns_proxy_accept_tcp(struct dns_proxy *proxy, int guest_fd, uint64_t now_ns) {
    if (!proxy || guest_fd < 0) {
        return false;
    }
    if (set_sock_nonblock_cloexec(guest_fd) < 0) {
        return false;
    }
    for (size_t i = 0; i < DNS_PROXY_MAX_TCP_SESSIONS; ++i) {
        if (proxy->tcp_sessions[i].state == DNS_TCP_INACTIVE) {
            struct dns_tcp_session *s = &proxy->tcp_sessions[i];
            memset(s, 0, sizeof(*s));
            s->state = DNS_TCP_READ_GUEST;
            s->udp_upgrade = false;
            s->guest_fd = guest_fd;
            s->upstream_fd = -1;
            s->created_ns = now_ns;
            s->attempt_ns = now_ns;
            s->idle_since_ns = now_ns;
            return true;
        }
    }
    return false;
}

static void tcp_drive_buffered(struct dns_proxy *proxy, struct dns_tcp_session *s,
                               uint64_t now_ns, const struct egress_host_nets *host_nets) {
    while (s->state == DNS_TCP_READ_GUEST) {
        if (s->guest_rx_len < 2) {
            if (s->guest_eof) {
                free_tcp_session(proxy, s);
            }
            return;
        }
        uint16_t msg_len = read_be16(s->guest_rx_buf);
        if (msg_len < 12 || msg_len > DNS_PROXY_MAX_UDP_PAYLOAD) {
            free_tcp_session(proxy, s);
            return;
        }
        size_t frame_len = 2 + (size_t)msg_len;
        if (s->guest_rx_len < frame_len) {
            if (s->guest_eof) {
                free_tcp_session(proxy, s);
            }
            return;
        }
        if (s->queries_served >= DNS_PROXY_TCP_MAX_QUERIES) {
            free_tcp_session(proxy, s);
            return;
        }

        memcpy(s->query_buf, s->guest_rx_buf, frame_len);
        size_t rem = s->guest_rx_len - frame_len;
        if (rem > 0) {
            memmove(s->guest_rx_buf, s->guest_rx_buf + frame_len, rem);
        }
        s->guest_rx_len = rem;
        s->query_need = frame_len;
        s->query_sent = 0;
        s->queries_served++;
        s->created_ns = now_ns;
        s->attempt_ns = now_ns;

        struct dns_parsed_query parsed;
        enum dns_query_verdict verdict =
            dns_validate_query(s->query_buf + 2, msg_len, host_nets, &parsed);
        if (verdict == DNS_QUERY_DROP) {
            free_tcp_session(proxy, s);
            return;
        }
        s->guest_txid = parsed.txid;
        s->question_end = parsed.question_end;

        if (verdict == DNS_QUERY_NXDOMAIN || verdict == DNS_QUERY_REFUSED) {
            uint8_t rcode = (verdict == DNS_QUERY_NXDOMAIN) ? 3 : 5;
            tcp_deliver_error(proxy, s, rcode, now_ns, NULL, NULL);
            continue;
        }

        dns_proxy_maybe_reload_resolvers(proxy, now_ns);
        if (proxy->resolver_count == 0 || !tcp_connect_resolver(proxy, s, 0, now_ns)) {
            tcp_deliver_error(proxy, s, 2 /* SERVFAIL */, now_ns, NULL, NULL);
            continue;
        }
        return;
    }
}

void dns_proxy_tcp_handle_guest(struct dns_proxy *proxy, size_t slot,
                                uint64_t now_ns,
                                const struct egress_host_nets *host_nets) {
    if (!proxy || slot >= DNS_PROXY_MAX_TCP_SESSIONS) {
        return;
    }
    struct dns_tcp_session *s = &proxy->tcp_sessions[slot];
    if (s->state == DNS_TCP_WRITE_GUEST) {
        tcp_flush_guest(proxy, s, now_ns);
        if (s->state != DNS_TCP_READ_GUEST) {
            return;
        }
    }
    if (s->state != DNS_TCP_READ_GUEST || s->guest_fd < 0) {
        return;
    }

    while (!s->guest_eof && s->guest_rx_len < sizeof(s->guest_rx_buf)) {
        ssize_t n = recv(s->guest_fd, s->guest_rx_buf + s->guest_rx_len,
                         sizeof(s->guest_rx_buf) - s->guest_rx_len, MSG_DONTWAIT);
        if (n < 0 && errno == EINTR) {
            continue;
        }
        if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) {
            break;
        }
        if (n == 0) {
            s->guest_eof = true;
            break;
        }
        if (n < 0) {
            free_tcp_session(proxy, s);
            return;
        }
        s->guest_rx_len += (size_t)n;
        s->idle_since_ns = now_ns;
    }

    tcp_drive_buffered(proxy, s, now_ns, host_nets);
}

void dns_proxy_tcp_handle_upstream(struct dns_proxy *proxy, size_t slot,
                                   uint64_t now_ns,
                                   const struct egress_host_nets *host_nets,
                                   dns_send_frame_cb send_cb, void *opaque) {
    if (!proxy || slot >= DNS_PROXY_MAX_TCP_SESSIONS) {
        return;
    }
    struct dns_tcp_session *s = &proxy->tcp_sessions[slot];
    if (s->state != DNS_TCP_UPSTREAM_IO || s->upstream_fd < 0) {
        return;
    }

    if (s->query_sent == 0) {
        int so_err = 0;
        socklen_t err_len = sizeof(so_err);
        if (getsockopt(s->upstream_fd, SOL_SOCKET, SO_ERROR, &so_err, &err_len) < 0 || so_err != 0) {
            tcp_fail_or_retry_upstream(proxy, s, now_ns, send_cb, opaque);
            if (!s->udp_upgrade && s->state == DNS_TCP_READ_GUEST) {
                tcp_drive_buffered(proxy, s, now_ns, host_nets);
            }
            return;
        }
    }

    while (s->query_sent < s->query_need) {
        ssize_t n = send(s->upstream_fd, s->query_buf + s->query_sent,
                         s->query_need - s->query_sent, MSG_DONTWAIT);
        if (n < 0 && errno == EINTR) {
            continue;
        }
        if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) {
            return;
        }
        if (n <= 0) {
            tcp_fail_or_retry_upstream(proxy, s, now_ns, send_cb, opaque);
            if (!s->udp_upgrade && s->state == DNS_TCP_READ_GUEST) {
                tcp_drive_buffered(proxy, s, now_ns, host_nets);
            }
            return;
        }
        s->query_sent += (size_t)n;
    }

    for (;;) {
        size_t want = (s->resp_got < 2) ? (2 - s->resp_got) : (s->resp_need - s->resp_got);
        if (want == 0) {
            break;
        }
        ssize_t n = recv(s->upstream_fd, s->resp_buf + s->resp_got, want, MSG_DONTWAIT);
        if (n < 0 && errno == EINTR) {
            continue;
        }
        if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) {
            return;
        }
        if (n <= 0) {
            tcp_fail_or_retry_upstream(proxy, s, now_ns, send_cb, opaque);
            if (!s->udp_upgrade && s->state == DNS_TCP_READ_GUEST) {
                tcp_drive_buffered(proxy, s, now_ns, host_nets);
            }
            return;
        }
        s->resp_got += (size_t)n;
        if (s->resp_got == 2 && s->resp_need == 0) {
            uint16_t resp_len = read_be16(s->resp_buf);
            if (resp_len < 12 || resp_len > DNS_PROXY_MAX_TCP_PAYLOAD) {
                tcp_deliver_error(proxy, s, 5 /* REFUSED */, now_ns, send_cb, opaque);
                if (!s->udp_upgrade && s->state == DNS_TCP_READ_GUEST) {
                    tcp_drive_buffered(proxy, s, now_ns, host_nets);
                }
                return;
            }
            s->resp_need = 2 + (size_t)resp_len;
        }
        if (s->resp_need > 0 && s->resp_got >= s->resp_need) {
            break;
        }
    }

    if (s->resp_need == 0 || s->resp_got < s->resp_need) {
        return;
    }

    uint8_t *dns = s->resp_buf + 2;
    size_t dns_len = s->resp_need - 2;
    if (read_be16(dns) != s->upstream_txid) {
        tcp_fail_or_retry_upstream(proxy, s, now_ns, send_cb, opaque);
        if (!s->udp_upgrade && s->state == DNS_TCP_READ_GUEST) {
            tcp_drive_buffered(proxy, s, now_ns, host_nets);
        }
        return;
    }
    write_be16(dns, s->guest_txid);
    if (!dns_response_is_allowed(dns, dns_len, s->query_buf + 2, s->question_end, host_nets)) {
        tcp_deliver_error(proxy, s, 5 /* REFUSED */, now_ns, send_cb, opaque);
        if (!s->udp_upgrade && s->state == DNS_TCP_READ_GUEST) {
            tcp_drive_buffered(proxy, s, now_ns, host_nets);
        }
        return;
    }
    tcp_deliver_reply(proxy, s, dns, dns_len, true, now_ns, send_cb, opaque);
    if (!s->udp_upgrade && s->state == DNS_TCP_READ_GUEST) {
        tcp_drive_buffered(proxy, s, now_ns, host_nets);
    }
}

static bool send_pending_to_resolver(struct dns_proxy *proxy, struct dns_pending *entry,
                                     size_t start_index, uint64_t now_ns) {
    if (entry->fd >= 0) {
        close(entry->fd);
        entry->fd = -1;
    }
    uint8_t forward_buf[DNS_PROXY_MAX_UDP_PAYLOAD];
    if (entry->query_len == 0 || entry->query_len > sizeof(forward_buf)) {
        return false;
    }
    memcpy(forward_buf, entry->query_copy, entry->query_len);
    uint16_t upstream_txid = (uint16_t)(arc4random() & 0xffffU);
    write_be16(forward_buf, upstream_txid);
    if (read_be16(forward_buf + 10) == 1 && entry->question_end + 5 <= entry->query_len) {
        uint16_t edns_size = read_be16(forward_buf + entry->question_end + 3);
        if (edns_size > 1232) {
            write_be16(forward_buf + entry->question_end + 3, 1232);
        }
    }

    for (size_t r = start_index; r < proxy->resolver_count; ++r) {
        struct dns_resolver resolver = proxy->resolvers[r];
        int fd = socket(resolver.addr.ss_family, SOCK_DGRAM, 0);
        if (fd < 0) {
            continue;
        }
        int flags = fcntl(fd, F_GETFL, 0);
        if (flags < 0 || fcntl(fd, F_SETFL, flags | O_NONBLOCK) < 0 ||
            fcntl(fd, F_SETFD, FD_CLOEXEC) < 0) {
            close(fd);
            continue;
        }
        ssize_t sent = sendto(fd, forward_buf, entry->query_len, 0,
                              (const struct sockaddr *)&resolver.addr, resolver.addrlen);
        if (sent == (ssize_t)entry->query_len) {
            entry->fd = fd;
            entry->attempt_ns = now_ns;
            entry->resolver_index = r;
            entry->upstream_txid = upstream_txid;
            entry->upstream = resolver;
            return true;
        }
        close(fd);
    }
    return false;
}

static uint64_t resolver_attempt_timeout_ns(uint64_t created_ns, uint64_t attempt_ns,
                                            uint64_t now_ns, size_t resolver_index,
                                            size_t resolver_count) {
    uint64_t timeout = DNS_PROXY_ATTEMPT_TIMEOUT_NS;
    if (resolver_index < resolver_count && attempt_ns >= created_ns && attempt_ns <= now_ns &&
        attempt_ns - created_ns < DNS_PROXY_TIMEOUT_NS) {
        uint64_t remaining = DNS_PROXY_TIMEOUT_NS - (attempt_ns - created_ns);
        uint64_t share = remaining / (resolver_count - resolver_index);
        if (share < timeout) {
            timeout = share;
        }
    }
    return timeout;
}

void dns_proxy_tick(struct dns_proxy *proxy, uint64_t now_ns,
                    dns_send_frame_cb send_cb, void *opaque) {
    if (!proxy) {
        return;
    }
    for (size_t i = 0; i < DNS_PROXY_MAX_PENDING; ++i) {
        struct dns_pending *entry = &proxy->pending[i];
        if (!entry->active) {
            continue;
        }
        bool total_expired = now_ns >= entry->created_ns &&
                             now_ns - entry->created_ns >= DNS_PROXY_TIMEOUT_NS;
        uint64_t timeout = resolver_attempt_timeout_ns(entry->created_ns, entry->attempt_ns,
                                                       now_ns, entry->resolver_index,
                                                       proxy->resolver_count);
        bool attempt_expired = now_ns >= entry->attempt_ns &&
                               now_ns - entry->attempt_ns >= timeout;
        if (!total_expired && !attempt_expired) {
            continue;
        }
        if (!total_expired && entry->resolver_index + 1 < proxy->resolver_count &&
            send_pending_to_resolver(proxy, entry, entry->resolver_index + 1, now_ns)) {
            continue;
        }
        send_pending_error(entry, 2 /* SERVFAIL */, send_cb, opaque);
        free_pending(entry);
    }
    for (size_t i = 0; i < DNS_PROXY_MAX_TCP_SESSIONS; ++i) {
        struct dns_tcp_session *s = &proxy->tcp_sessions[i];
        if (s->state == DNS_TCP_INACTIVE) {
            continue;
        }
        if (s->state == DNS_TCP_UPSTREAM_IO) {
            bool total_expired = now_ns >= s->created_ns &&
                                 now_ns - s->created_ns >= DNS_PROXY_TIMEOUT_NS;
            uint64_t timeout = resolver_attempt_timeout_ns(s->created_ns, s->attempt_ns,
                                                           now_ns, s->resolver_index,
                                                           proxy->resolver_count);
            bool attempt_expired = now_ns >= s->attempt_ns &&
                                   now_ns - s->attempt_ns >= timeout;
            if (total_expired || attempt_expired) {
                tcp_fail_or_retry_upstream(proxy, s, now_ns, send_cb, opaque);
            }
        } else if (s->state == DNS_TCP_READ_GUEST) {
            if (now_ns >= s->idle_since_ns &&
                now_ns - s->idle_since_ns >= DNS_PROXY_TCP_IDLE_TIMEOUT_NS) {
                free_tcp_session(proxy, s);
            }
        } else if (s->state == DNS_TCP_WRITE_GUEST) {
            if (now_ns >= s->attempt_ns &&
                now_ns - s->attempt_ns >= DNS_PROXY_TIMEOUT_NS) {
                free_tcp_session(proxy, s);
            }
        }
    }
}

void dns_proxy_expire(struct dns_proxy *proxy, uint64_t now_ns) {
    dns_proxy_tick(proxy, now_ns, NULL, NULL);
}

void dns_proxy_handle_guest_frame(struct dns_proxy *proxy,
                                  const uint8_t *frame, size_t len,
                                  uint64_t now_ns,
                                  const struct egress_host_nets *host_nets,
                                  dns_send_frame_cb send_cb, void *opaque) {
    if (!proxy || !frame || len < 42 || !send_cb) {
        return;
    }

    uint16_t ethertype = read_be16(frame + 12);
    int ip_family = 0;
    uint8_t guest_ip[16];
    uint8_t server_ip[16];
    uint16_t guest_port = 0;
    const uint8_t *dns_payload = NULL;
    size_t dns_len = 0;

    memset(guest_ip, 0, sizeof(guest_ip));
    memset(server_ip, 0, sizeof(server_ip));

    if (ethertype == 0x0800U) {
        if (len < 42) return;
        const uint8_t *ip = frame + 14;
        uint16_t tot_len = read_be16(ip + 2);
        if (tot_len < 28 || (size_t)14 + tot_len > len) return;
        const uint8_t *udp = ip + 20;
        uint16_t udp_len = read_be16(udp + 4);
        if (udp_len < 8 || (size_t)20 + udp_len > tot_len) return;
        ip_family = AF_INET;
        memcpy(guest_ip, ip + 12, 4);
        memcpy(server_ip, ip + 16, 4);
        guest_port = read_be16(udp);
        if (guest_port == 0) return;
        dns_payload = udp + 8;
        dns_len = (size_t)udp_len - 8;
    } else if (ethertype == 0x86ddU) {
        if (len < 62) return;
        const uint8_t *ip6 = frame + 14;
        uint16_t payload_len = read_be16(ip6 + 4);
        if (payload_len < 8 || (size_t)54 + payload_len > len) return;
        const uint8_t *udp = ip6 + 40;
        uint16_t udp_len = read_be16(udp + 4);
        if (udp_len < 8 || udp_len > payload_len) return;
        ip_family = AF_INET6;
        memcpy(guest_ip, ip6 + 8, 16);
        memcpy(server_ip, ip6 + 24, 16);
        guest_port = read_be16(udp);
        if (guest_port == 0) return;
        dns_payload = udp + 8;
        dns_len = (size_t)udp_len - 8;
    } else {
        return;
    }

    struct dns_parsed_query parsed;
    enum dns_query_verdict verdict = dns_validate_query(dns_payload, dns_len, host_nets, &parsed);
    if (verdict == DNS_QUERY_DROP) {
        return;
    }
    if (verdict == DNS_QUERY_NXDOMAIN || verdict == DNS_QUERY_REFUSED) {
        uint8_t reply_dns[DNS_PROXY_MAX_UDP_PAYLOAD];
        uint8_t reply_frame[1600];
        uint8_t rcode = (verdict == DNS_QUERY_NXDOMAIN) ? 3 : 5;
        size_t rlen = dns_build_error_reply(dns_payload, parsed.question_end,
                                            parsed.txid, rcode,
                                            reply_dns, sizeof(reply_dns));
        if (rlen > 0) {
            size_t flen = dns_wrap_udp_reply_frame(ip_family, frame + 6, frame,
                                                   guest_ip, server_ip, guest_port,
                                                   reply_dns, rlen,
                                                   reply_frame, sizeof(reply_frame));
            if (flen > 0) {
                send_cb(reply_frame, flen, opaque);
            }
        }
        return;
    }

    dns_proxy_maybe_reload_resolvers(proxy, now_ns);
    dns_proxy_tick(proxy, now_ns, send_cb, opaque);
    if (proxy->resolver_count == 0) {
        return;
    }

    size_t slot = DNS_PROXY_MAX_PENDING;
    for (size_t i = 0; i < DNS_PROXY_MAX_PENDING; ++i) {
        if (!proxy->pending[i].active) {
            slot = i;
            break;
        }
    }
    if (slot == DNS_PROXY_MAX_PENDING) {
        return;
    }

    struct dns_pending *entry = &proxy->pending[slot];
    memset(entry, 0, sizeof(*entry));
    entry->fd = -1;
    entry->created_ns = now_ns;
    entry->attempt_ns = now_ns;
    entry->guest_txid = parsed.txid;
    entry->guest_udp_cap = parsed.edns_udp_size;
    memcpy(entry->guest_mac, frame + 6, 6);
    memcpy(entry->server_mac, frame, 6);
    entry->ip_family = ip_family;
    memcpy(entry->guest_ip, guest_ip, 16);
    memcpy(entry->server_ip, server_ip, 16);
    entry->guest_port = guest_port;
    memcpy(entry->query_copy, dns_payload, dns_len);
    entry->query_len = dns_len;
    entry->question_end = parsed.question_end;

    if (!send_pending_to_resolver(proxy, entry, 0, now_ns)) {
        send_pending_error(entry, 2 /* SERVFAIL */, send_cb, opaque);
        free_pending(entry);
        return;
    }
    entry->active = true;
}

static bool sockaddr_peer_matches(const struct sockaddr_storage *a, const struct sockaddr_storage *b) {
    if (a->ss_family != b->ss_family) {
        return false;
    }
    if (a->ss_family == AF_INET) {
        const struct sockaddr_in *sa = (const struct sockaddr_in *)a;
        const struct sockaddr_in *sb = (const struct sockaddr_in *)b;
        return sa->sin_port == sb->sin_port && sa->sin_addr.s_addr == sb->sin_addr.s_addr;
    }
    if (a->ss_family == AF_INET6) {
        const struct sockaddr_in6 *sa = (const struct sockaddr_in6 *)a;
        const struct sockaddr_in6 *sb = (const struct sockaddr_in6 *)b;
        return sa->sin6_port == sb->sin6_port &&
               memcmp(&sa->sin6_addr, &sb->sin6_addr, 16) == 0;
    }
    return false;
}

void dns_proxy_handle_readable(struct dns_proxy *proxy, size_t slot,
                               uint64_t now_ns,
                               const struct egress_host_nets *host_nets,
                               dns_send_frame_cb send_cb, void *opaque) {
    if (!proxy || slot >= DNS_PROXY_MAX_PENDING || !proxy->pending[slot].active || !send_cb) {
        return;
    }
    struct dns_pending *entry = &proxy->pending[slot];
    uint8_t buf[DNS_PROXY_MAX_UDP_PAYLOAD];
    struct sockaddr_storage peer;
    socklen_t peer_len = sizeof(peer);
    ssize_t n = recvfrom(entry->fd, buf, sizeof(buf), 0, (struct sockaddr *)&peer, &peer_len);
    if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR)) {
        return;
    }
    if (n <= 0) {
        if (entry->resolver_index + 1 < proxy->resolver_count &&
            send_pending_to_resolver(proxy, entry, entry->resolver_index + 1, now_ns)) {
            return;
        }
        send_pending_error(entry, 2 /* SERVFAIL */, send_cb, opaque);
        free_pending(entry);
        return;
    }
    if (n < 12 || !sockaddr_peer_matches(&peer, &entry->upstream.addr) ||
        read_be16(buf) != entry->upstream_txid) {
        return;
    }

    write_be16(buf, entry->guest_txid);
    size_t dns_len = (size_t)n;
    uint8_t filtered[DNS_PROXY_MAX_UDP_PAYLOAD];
    const uint8_t *final_dns = buf;

    if (!dns_response_is_allowed(buf, dns_len, entry->query_copy, entry->question_end, host_nets)) {
        dns_len = dns_build_error_reply(entry->query_copy, entry->question_end,
                                        entry->guest_txid, 5 /* REFUSED */,
                                        filtered, sizeof(filtered));
        final_dns = filtered;
    } else if ((read_be16(buf + 2) & 0x0200U) != 0) {
        /* Truncated (TC=1): transparently upgrade upstream over TCP and scrub the full reply. */
        if (start_udp_tc_upgrade(proxy, entry, buf, dns_len, now_ns)) {
            free_pending(entry);
            return;
        }
    }

    if (dns_len > 0) {
        uint8_t frame[1600];
        size_t flen = dns_wrap_udp_reply_frame(entry->ip_family,
                                               entry->guest_mac, entry->server_mac,
                                               entry->guest_ip, entry->server_ip,
                                               entry->guest_port,
                                               final_dns, dns_len,
                                               frame, sizeof(frame));
        if (flen > 0) {
            send_cb(frame, flen, opaque);
        }
    }

    free_pending(entry);
}
