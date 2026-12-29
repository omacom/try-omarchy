#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>

#define CHECK(condition) do { if (!(condition)) { \
    fprintf(stderr, "%s:%d: %s failed\n", __FILE__, __LINE__, #condition); exit(1); \
} } while (0)

enum { frame_count = 120 };

uint64_t elapsed_ns(void);
const char *setup_graphics(int upload);
uint64_t render(uint64_t *frames);
