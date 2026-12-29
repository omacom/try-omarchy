#include "workload.h"
#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <netinet/tcp.h>
#include <pthread.h>
#include <sqlite3.h>
#include <string.h>
#include <sys/socket.h>
#include <time.h>
#include <unistd.h>
#include <zlib.h>

enum { mib = 1024 * 1024, buffer_size = 128 * mib, file_size = 64 * mib };
static unsigned char *data, *copy;
static int connection;
static uint64_t frames[frame_count];

static uint64_t now(clockid_t clock) {
    struct timespec t;
    CHECK(clock_gettime(clock, &t) == 0);
    return (uint64_t)t.tv_sec * 1000000000 + t.tv_nsec;
}

uint64_t elapsed_ns(void) {
    return now(CLOCK_MONOTONIC);
}

static void *compute(void *arg) {
    uint64_t value = *(uint64_t *)arg;
    uint64_t n = 200000000;
    const uint64_t multiplier = 6364136223846793005ULL;
    __asm__ volatile(
        "1: madd %0, %0, %2, %2\n"
        "eor %0, %0, %0, lsr #23\n"
        "ror %0, %0, #17\n"
        "subs %1, %1, #1\n"
        "b.ne 1b"
        : "+&r"(value), "+&r"(n) : "r"(multiplier) : "cc");
    *(uint64_t *)arg = value;
    return NULL;
}

static uint64_t cpu(void) {
    uint64_t value = 1;
    compute(&value);
    return value;
}

static uint64_t parallel(void) {
    pthread_t workers[4];
    uint64_t values[] = {1, 2, 3, 4};
    for (int i = 0; i < 4; i++)
        CHECK(pthread_create(&workers[i], NULL, compute, &values[i]) == 0);
    for (int i = 0; i < 4; i++)
        CHECK(pthread_join(workers[i], NULL) == 0);
    return values[0] ^ values[1] ^ values[2] ^ values[3];
}

static void prepare_data(size_t bytes) {
    data = malloc(bytes);
    CHECK(data);
    uint32_t *words = (uint32_t *)data, state = 17;
    for (size_t i = 0; i < bytes / sizeof(*words); i++) {
        state = state * 1664525u + 1013904223u;
        words[i] = state;
    }
}

static uint64_t memory_copy(void) {
    for (int i = 0; i < 32; i++) {
        memcpy(copy, data, buffer_size);
        __asm__ volatile("" ::: "memory");
    }
    return *(uint32_t *)(copy + buffer_size - 4);
}

static void make_cycle(void) {
    uint32_t *links = (uint32_t *)data;
    uint32_t state = 17;
    links[0] = 0;
    for (uint32_t i = 1; i < buffer_size / sizeof(*links); i++) {
        state = state * 1664525u + 1013904223u;
        uint32_t j = (uint32_t)(((uint64_t)state * i) >> 32);
        links[i] = links[j];
        links[j] = i;
    }
}

static uint64_t chase(void) {
    const uint32_t *links = (const uint32_t *)data;
    uint32_t index = 0;
    for (int i = 0; i < 4000000; i++)
        index = links[index];
    return index;
}

enum { archive_size = 16 * mib };

static void prepare_archive(void) {
    data = malloc(archive_size * 2);
    copy = malloc(compressBound(archive_size));
    CHECK(data && copy);
    for (int i = 0; i < archive_size; i += 64) {
        int length = snprintf((char *)data + i, 64, "item %08d category %04d value %08x", i, i % 997, i * 31u);
        CHECK(length > 0 && length < 64);
        memset(data + i + length, ' ', 63 - length);
        data[i + 63] = '\n';
    }
}

static uint64_t archive(void) {
    uLongf compressed = compressBound(archive_size), expanded = archive_size;
    CHECK(compress2(copy, &compressed, data, archive_size, 6) == Z_OK);
    CHECK(uncompress(data + archive_size, &expanded, copy, compressed) == Z_OK);
    CHECK(expanded == archive_size && !memcmp(data, data + archive_size, archive_size));
    return expanded;
}

static uint64_t write_file(void) {
    int fd = open("stream", O_RDWR | O_CREAT | O_TRUNC, 0600);
    CHECK(fd >= 0);
    for (int i = 0; i < file_size; i += mib)
        CHECK(write(fd, data + i, mib) == mib);
    CHECK(fsync(fd) == 0);
    CHECK(lseek(fd, 0, SEEK_END) == file_size);
    CHECK(close(fd) == 0);
    return file_size;
}

static uint64_t read_file(void) {
    int fd = open("stream", O_RDONLY);
    CHECK(fd >= 0);
    uint64_t total = 0;
    for (int pass = 0; pass < 16; pass++) {
        CHECK(lseek(fd, 0, SEEK_SET) == 0);
        for (int i = 0; i < file_size; i += mib) {
            CHECK(read(fd, data + file_size + i, mib) == mib);
            total += data[file_size + i + pass];
        }
    }
    CHECK(close(fd) == 0);
    return total;
}

static uint64_t files(void) {
    unsigned char buf[4096];
    uint64_t total = 0;
    for (int i = 0; i < 256; i++) {
        char path[32];
        snprintf(path, sizeof(path), "entry-%d", i);
        int fd = open("staging", O_WRONLY | O_CREAT | O_EXCL, 0600);
        CHECK(fd >= 0 && write(fd, data + i * 4096, sizeof(buf)) == sizeof(buf));
        CHECK(close(fd) == 0 && rename("staging", path) == 0);
        fd = open(path, O_RDONLY);
        CHECK(fd >= 0 && read(fd, buf, sizeof(buf)) == sizeof(buf));
        CHECK(close(fd) == 0 && unlink(path) == 0);
        CHECK(memcmp(buf, data + i * 4096, sizeof(buf)) == 0);
        total += buf[i];
    }
    return total;
}

static uint64_t database(void) {
    sqlite3 *db;
    sqlite3_stmt *insert, *query;
    CHECK(sqlite3_open("work.db", &db) == SQLITE_OK);
    CHECK(sqlite3_exec(db, "PRAGMA journal_mode=WAL; PRAGMA synchronous=FULL;"
                      "CREATE TABLE items(id INTEGER PRIMARY KEY, category INT, value INT);"
                      "CREATE INDEX categories ON items(category)", NULL, NULL, NULL) == SQLITE_OK);
    CHECK(sqlite3_prepare_v2(db, "SELECT journal_mode, synchronous FROM pragma_journal_mode, pragma_synchronous",
                            -1, &query, NULL) == SQLITE_OK);
    CHECK(sqlite3_step(query) == SQLITE_ROW && !strcmp((const char *)sqlite3_column_text(query, 0), "wal") &&
          sqlite3_column_int(query, 1) == 2 && sqlite3_finalize(query) == SQLITE_OK);
    CHECK(sqlite3_prepare_v2(db, "INSERT INTO items VALUES (?1, ?1 % 257, ?1 * 13)",
                            -1, &insert, NULL) == SQLITE_OK);
    for (int batch = 0; batch < 100; batch++) {
        CHECK(sqlite3_exec(db, "BEGIN", NULL, NULL, NULL) == SQLITE_OK);
        for (int i = 1; i <= 500; i++) {
            CHECK(sqlite3_bind_int(insert, 1, batch * 500 + i) == SQLITE_OK);
            CHECK(sqlite3_step(insert) == SQLITE_DONE && sqlite3_reset(insert) == SQLITE_OK);
        }
        CHECK(sqlite3_exec(db, "COMMIT", NULL, NULL, NULL) == SQLITE_OK);
    }
    CHECK(sqlite3_finalize(insert) == SQLITE_OK);
    CHECK(sqlite3_prepare_v2(db, "SELECT sum(value) FROM items GROUP BY category",
                            -1, &query, NULL) == SQLITE_OK);
    uint64_t sum = 0;
    while (sqlite3_step(query) == SQLITE_ROW)
        sum += sqlite3_column_int64(query, 0);
    CHECK(sum == 50000ULL * 50001 / 2 * 13 && sqlite3_finalize(query) == SQLITE_OK);
    CHECK(sqlite3_close(db) == SQLITE_OK && unlink("work.db") == 0);
    return sum;
}

static void open_connection(const char *address, int port) {
    struct sockaddr_in addr = {.sin_family = AF_INET, .sin_port = htons(port)};
    CHECK(inet_pton(AF_INET, address, &addr.sin_addr) == 1);
    connection = socket(AF_INET, SOCK_STREAM, 0);
    int one = 1;
    CHECK(connection >= 0 && setsockopt(connection, IPPROTO_TCP, TCP_NODELAY, &one, sizeof(one)) == 0);
    CHECK(connect(connection, (struct sockaddr *)&addr, sizeof(addr)) == 0);
}

static uint64_t echo(size_t size, int count) {
    uint64_t request[8192] = {0}, reply[8192];
    for (int i = 0; i < count; i++) {
        request[0] = i;
        size_t sent = 0;
        while (sent < size) {
            ssize_t n = send(connection, (char *)request + sent, size - sent, 0);
            CHECK(n > 0);
            sent += n;
        }
        CHECK(recv(connection, reply, size, MSG_WAITALL) == (ssize_t)size);
        CHECK(!memcmp(request, reply, size));
    }
    return size * count;
}

static uint64_t tcp(void) {
    return echo(8, 2000);
}

static uint64_t bulk(void) {
    return echo(65536, 512);
}

static uint64_t graphics(void) {
    return render(frames);
}

int main(int argc, char **argv) {
    CHECK(argc == 2 || argc == 4);
    static const struct { const char *name; uint64_t (*run)(void); } cases[] = {
        {"cpu", cpu}, {"parallel", parallel}, {"copy", memory_copy}, {"chase", chase},
        {"write", write_file}, {"read", read_file}, {"files", files}, {"sqlite", database},
        {"archive", archive}, {"tcp", tcp}, {"bulk", bulk}, {"draw", graphics}, {"upload", graphics}
    };
    uint64_t (*run)(void) = NULL;
    for (size_t i = 0; i < sizeof(cases) / sizeof(*cases); i++)
        if (!strcmp(cases[i].name, argv[1])) run = cases[i].run;
    CHECK(run);
    const char *detail = "-";
    char scratch[] = "benchmark-XXXXXX";
    int uses_disk = run == write_file || run == read_file || run == files || run == database;
    if (uses_disk) CHECK(mkdtemp(scratch) && chdir(scratch) == 0);
    if (run == memory_copy || run == chase || run == write_file || run == read_file)
        prepare_data(buffer_size);
    if (run == files) prepare_data(mib);
    if (run == memory_copy) {
        copy = malloc(buffer_size);
        CHECK(copy);
    }
    if (run == chase) make_cycle();
    if (run == archive) {
        prepare_archive();
        detail = zlibVersion();
    }
    if (run == read_file) write_file();
    if (run == database) detail = sqlite3_libversion();
    if (run == tcp || run == bulk) {
        CHECK(argc == 4);
        open_connection(argv[2], atoi(argv[3]));
    }
    if (run == graphics) detail = setup_graphics(!strcmp(argv[1], "upload"));

    printf("ready %s\n", detail);
    fflush(stdout);
    while (getchar() == '\n') {
        uint64_t start_cpu = now(CLOCK_PROCESS_CPUTIME_ID);
        uint64_t start = elapsed_ns();
        uint64_t result = run();
        uint64_t duration = elapsed_ns() - start;
        uint64_t cpu_ns = now(CLOCK_PROCESS_CPUTIME_ID) - start_cpu;
        if (run == graphics) {
            duration = 0;
            for (int i = 0; i < frame_count; i++) duration += frames[i];
        }
        printf("%llu %llu %llu", (unsigned long long)duration, (unsigned long long)cpu_ns,
               (unsigned long long)result);
        if (run == graphics)
            for (int i = 0; i < frame_count; i++) printf(" %llu", (unsigned long long)frames[i]);
        putchar('\n');
        fflush(stdout);
    }
    if (run == memory_copy) CHECK(!memcmp(copy, data, buffer_size));
    if (run == write_file) read_file();
    if (run == write_file || run == read_file) {
        CHECK(!memcmp(data, data + file_size, file_size));
        CHECK(unlink("stream") == 0);
    }
    if (run == database) {
        CHECK(unlink("work.db-shm") == 0 || errno == ENOENT);
        CHECK(unlink("work.db-wal") == 0 || errno == ENOENT);
    }
    if (uses_disk) CHECK(chdir("..") == 0 && rmdir(scratch) == 0);
    return 0;
}
