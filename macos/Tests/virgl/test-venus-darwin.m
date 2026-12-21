#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

#include "virgl_util.h"
#include "vrend/vrend_metal.h"

#define CHECK(cond, msg) do { \
   if (!(cond)) { \
      fprintf(stderr, "FAIL: %s (line %d)\n", (msg), __LINE__); \
      return false; \
   } \
} while (0)

static bool test_darwin_eventfd(void)
{
   CHECK(has_eventfd(), "Darwin exposes eventfd emulation for Venus proxy sync");

   int fd = create_eventfd(0);
   CHECK(fd >= 0, "create_eventfd(0) returns a valid descriptor");
   int fl = fcntl(fd, F_GETFL);
   int fdl = fcntl(fd, F_GETFD);
   CHECK(fl >= 0 && (fl & O_NONBLOCK), "eventfd descriptor is non-blocking");
   CHECK(fdl >= 0 && (fdl & FD_CLOEXEC), "eventfd descriptor sets FD_CLOEXEC");

   struct pollfd pfd = { .fd = fd, .events = POLLIN };
   CHECK(poll(&pfd, 1, 0) == 0, "unsignaled eventfd(0) does not report POLLIN");

   CHECK(write_eventfd(fd, 1) == 0, "write_eventfd signals the descriptor");
   pfd.revents = 0;
   CHECK(poll(&pfd, 1, 0) == 1 && (pfd.revents & POLLIN), "signaled eventfd reports POLLIN");

   flush_eventfd(fd);
   pfd.revents = 0;
   CHECK(poll(&pfd, 1, 0) == 0, "flush_eventfd drains readiness");
   close(fd);

   fd = create_eventfd(1);
   CHECK(fd >= 0, "create_eventfd(1) returns a valid descriptor");
   pfd.fd = fd;
   pfd.revents = 0;
   CHECK(poll(&pfd, 1, 0) == 1 && (pfd.revents & POLLIN), "create_eventfd(1) starts signaled");
   flush_eventfd(fd);
   pfd.revents = 0;
   CHECK(poll(&pfd, 1, 0) == 0, "create_eventfd(1) drains cleanly");
   close(fd);

   puts("PASS: Darwin eventfd emulation supports nonblocking signal, poll, and flush");
   return true;
}

static bool test_metal_heap_reader(void)
{
   const char *why = NULL;
   CHECK(virgl_metal_heap_reader_create(NULL, 0, 16, &why) == NULL && why != NULL,
         "NULL Metal heap is rejected");
   CHECK(virgl_metal_heap_reader_read(NULL) == NULL, "NULL reader read returns NULL");
   CHECK(!virgl_metal_heap_reader_copies(NULL), "NULL reader does not report copy mode");
   virgl_metal_heap_reader_destroy(NULL);

   @autoreleasepool {
      id<MTLDevice> device = MTLCreateSystemDefaultDevice();
      if (!device) {
         puts("SKIP: no Metal device on this host; verified NULL heap reader guards");
         return true;
      }

      MTLHeapDescriptor *auto_desc = [[MTLHeapDescriptor alloc] init];
      auto_desc.size = 64 * 1024;
      auto_desc.type = MTLHeapTypeAutomatic;
      auto_desc.storageMode = MTLStorageModeShared;
      id<MTLHeap> auto_heap = [device newHeapWithDescriptor:auto_desc];
      [auto_desc release];
      CHECK(auto_heap != nil, "allocated automatic Metal heap for negative test");
      why = NULL;
      CHECK(virgl_metal_heap_reader_create((MTLHeap_id)auto_heap, 0, 16, &why) == NULL && why != NULL,
            "automatic Metal heap is rejected");
      [auto_heap release];

      const NSUInteger heap_size = 64 * 1024;
      MTLHeapDescriptor *shared_desc = [[MTLHeapDescriptor alloc] init];
      shared_desc.size = heap_size;
      shared_desc.type = MTLHeapTypePlacement;
      shared_desc.storageMode = MTLStorageModeShared;
      id<MTLHeap> shared_heap = [device newHeapWithDescriptor:shared_desc];
      [shared_desc release];
      CHECK(shared_heap != nil, "allocated shared placement Metal heap");

      why = NULL;
      CHECK(virgl_metal_heap_reader_create((MTLHeap_id)shared_heap, 0, 0, &why) == NULL && why != NULL,
            "zero-length Metal heap read is rejected");
      why = NULL;
      CHECK(virgl_metal_heap_reader_create((MTLHeap_id)shared_heap, heap_size + 1, 16, &why) == NULL && why != NULL,
            "offset past Metal heap end is rejected");
      why = NULL;
      CHECK(virgl_metal_heap_reader_create((MTLHeap_id)shared_heap, heap_size - 8, 16, &why) == NULL && why != NULL,
            "range past Metal heap end is rejected");
      why = NULL;
      CHECK(virgl_metal_heap_reader_create((MTLHeap_id)shared_heap, UINT64_MAX - 8, 16, &why) == NULL && why != NULL,
            "overflowing Metal heap range is rejected");

      id<MTLBuffer> shared_buf = [shared_heap newBufferWithLength:4096
                                                          options:shared_heap.resourceOptions
                                                           offset:0];
      CHECK(shared_buf != nil && shared_buf.contents != NULL, "created shared placement buffer");
      uint8_t *dst = (uint8_t *)shared_buf.contents;
      for (size_t i = 0; i < 4096; i++)
         dst[i] = (uint8_t)((i * 37u + 11u) & 0xffu);

      why = NULL;
      struct virgl_metal_heap_reader *reader =
         virgl_metal_heap_reader_create((MTLHeap_id)shared_heap, 13, 256, &why);
      CHECK(reader != NULL, "created shared Metal heap reader with unaligned sub-offset");
      CHECK(!virgl_metal_heap_reader_copies(reader), "shared placement heap reads without staging copy");
      const uint8_t *got = (const uint8_t *)virgl_metal_heap_reader_read(reader);
      CHECK(got != NULL, "shared Metal heap reader returns mapped contents");
      for (size_t i = 0; i < 256; i++)
         CHECK(got[i] == dst[13 + i], "shared Metal heap reader returns exact bytes");
      virgl_metal_heap_reader_destroy(reader);
      [shared_buf release];
      [shared_heap release];

      MTLHeapDescriptor *priv_desc = [[MTLHeapDescriptor alloc] init];
      priv_desc.size = heap_size;
      priv_desc.type = MTLHeapTypePlacement;
      priv_desc.storageMode = MTLStorageModePrivate;
      id<MTLHeap> priv_heap = [device newHeapWithDescriptor:priv_desc];
      [priv_desc release];
      CHECK(priv_heap != nil, "allocated private placement Metal heap");

      id<MTLBuffer> priv_buf = [priv_heap newBufferWithLength:4096
                                                      options:priv_heap.resourceOptions
                                                       offset:0];
      id<MTLBuffer> src_buf = [device newBufferWithLength:4096
                                                  options:MTLResourceStorageModeShared];
      id<MTLCommandQueue> queue = [device newCommandQueue];
      CHECK(priv_buf != nil && src_buf != nil && queue != nil,
            "created private placement buffer and upload queue");
      uint8_t *src = (uint8_t *)src_buf.contents;
      for (size_t i = 0; i < 4096; i++)
         src[i] = (uint8_t)((i * 53u + 7u) & 0xffu);

      id<MTLCommandBuffer> cmd = [queue commandBuffer];
      id<MTLBlitCommandEncoder> blit = [cmd blitCommandEncoder];
      [blit copyFromBuffer:src_buf sourceOffset:0 toBuffer:priv_buf destinationOffset:0 size:4096];
      [blit endEncoding];
      [cmd commit];
      [cmd waitUntilCompleted];
      CHECK(cmd.status == MTLCommandBufferStatusCompleted, "uploaded pattern to private Metal heap");

      why = NULL;
      reader = virgl_metal_heap_reader_create((MTLHeap_id)priv_heap, 29, 256, &why);
      CHECK(reader != NULL, "created private Metal heap reader");
      CHECK(virgl_metal_heap_reader_copies(reader), "private placement heap uses staging blit");
      got = (const uint8_t *)virgl_metal_heap_reader_read(reader);
      CHECK(got != NULL, "private Metal heap reader returns copied bytes");
      for (size_t i = 0; i < 256; i++)
         CHECK(got[i] == src[29 + i], "private Metal heap reader returns exact bytes");
      virgl_metal_heap_reader_destroy(reader);
      [queue release];
      [src_buf release];
      [priv_buf release];
      [priv_heap release];

      if (device.recommendedMaxWorkingSetSize >= (512ULL << 20)) {
         MTLHeapDescriptor *big_desc = [[MTLHeapDescriptor alloc] init];
         big_desc.size = 130ULL << 20;
         big_desc.type = MTLHeapTypePlacement;
         big_desc.storageMode = MTLStorageModePrivate;
         id<MTLHeap> big_heap = [device newHeapWithDescriptor:big_desc];
         [big_desc release];
         if (big_heap != nil) {
            why = NULL;
            CHECK(virgl_metal_heap_reader_create((MTLHeap_id)big_heap, 0, 129ULL << 20, &why) == NULL &&
                  why != NULL && strstr(why, "safety limit") != NULL,
                  "private Metal heap staging buffer refuses oversized readback");
            [big_heap release];
         }
      }

      [device release];
   }

   puts("PASS: Metal placement heap reader validates bounds and reads shared and private heaps");
   return true;
}

int main(void)
{
   if (!test_darwin_eventfd())
      return 1;
   if (!test_metal_heap_reader())
      return 1;
   return 0;
}
