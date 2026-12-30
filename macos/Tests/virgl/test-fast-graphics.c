#include <errno.h>
#include <poll.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#include "vrend/vrend_renderer.c"

#define CHECK(cond, msg) do { \
   if (!(cond)) { \
      fprintf(stderr, "FAIL: %s (line %d)\n", (msg), __LINE__); \
      return false; \
   } \
} while (0)

static int g_use_program_calls;
static GLuint g_last_program;
static int g_bind_pipeline_calls;
static GLuint g_last_pipeline;
static int g_frontface_calls;
static GLenum g_last_frontface;
static int g_viewport_calls;
static int g_viewport_indexed_calls;
static int g_depthrange_calls;
static int g_depthrange_indexed_calls;
static GLuint g_last_depthrange_idx;
static GLclampd g_last_near, g_last_far;
static int g_draw_buffers_calls;
static int g_gen_buffers_calls;
static int g_delete_buffers_calls;
static int g_delete_vaos_calls;
static int g_bind_buffer_calls;
static GLuint g_bound_pbo;
static int g_buffer_data_calls;
static int g_map_calls;
static int g_unmap_calls;
static bool g_fail_map;
static bool g_fail_unmap;
static GLenum g_pending_gl_error;
static uint8_t *g_pbo_storage;
static size_t g_pbo_storage_size;
static int g_tex_sub_2d_calls;
static const void *g_last_tex_ptr;
static GLuint g_last_tex_pbo_at_upload;
static uint8_t *g_captured_upload;
static size_t g_captured_upload_size;
static GLuint g_next_buf_id = 100;

static void reset_gl_counters(void)
{
   g_use_program_calls = 0;
   g_last_program = 0;
   g_bind_pipeline_calls = 0;
   g_last_pipeline = 0;
   g_frontface_calls = 0;
   g_last_frontface = 0;
   g_viewport_calls = 0;
   g_viewport_indexed_calls = 0;
   g_depthrange_calls = 0;
   g_depthrange_indexed_calls = 0;
   g_last_depthrange_idx = 99;
   g_last_near = -1.0;
   g_last_far = -1.0;
   g_draw_buffers_calls = 0;
   g_gen_buffers_calls = 0;
   g_delete_buffers_calls = 0;
   g_delete_vaos_calls = 0;
   g_bind_buffer_calls = 0;
   g_bound_pbo = 0;
   g_buffer_data_calls = 0;
   g_map_calls = 0;
   g_unmap_calls = 0;
   g_fail_map = false;
   g_fail_unmap = false;
   g_pending_gl_error = GL_NO_ERROR;
   g_tex_sub_2d_calls = 0;
   g_last_tex_ptr = (const void *)0x1;
   g_last_tex_pbo_at_upload = 0;
   free(g_captured_upload);
   g_captured_upload = NULL;
   g_captured_upload_size = 0;
}

static GLenum GLAPIENTRY stub_get_error(void)
{
   GLenum err = g_pending_gl_error;
   g_pending_gl_error = GL_NO_ERROR;
   return err;
}

static void GLAPIENTRY stub_use_program(GLuint program)
{
   g_use_program_calls++;
   g_last_program = program;
}

static void GLAPIENTRY stub_bind_pipeline(GLuint pipeline)
{
   g_bind_pipeline_calls++;
   g_last_pipeline = pipeline;
}

static void GLAPIENTRY stub_frontface(GLenum mode)
{
   g_frontface_calls++;
   g_last_frontface = mode;
}

static void GLAPIENTRY stub_viewport(UNUSED GLint x, UNUSED GLint y,
                                     UNUSED GLsizei w, UNUSED GLsizei h)
{
   g_viewport_calls++;
}

static void GLAPIENTRY stub_viewport_indexedf(UNUSED GLuint idx, UNUSED GLfloat x,
                                              UNUSED GLfloat y, UNUSED GLfloat w,
                                              UNUSED GLfloat h)
{
   g_viewport_indexed_calls++;
}

static void GLAPIENTRY stub_depthrange(GLclampd n, GLclampd f)
{
   g_depthrange_calls++;
   g_last_near = n;
   g_last_far = f;
}

static void GLAPIENTRY stub_depthrange_indexed(GLuint idx, GLclampd n, GLclampd f)
{
   g_depthrange_indexed_calls++;
   g_last_depthrange_idx = idx;
   g_last_near = n;
   g_last_far = f;
}

static void GLAPIENTRY stub_draw_buffers(UNUSED GLsizei n, UNUSED const GLenum *bufs)
{
   g_draw_buffers_calls++;
}

static void GLAPIENTRY stub_enable(UNUSED GLenum cap) {}
static void GLAPIENTRY stub_disable(UNUSED GLenum cap) {}
static void GLAPIENTRY stub_bind_texture(UNUSED GLenum target, UNUSED GLuint tex) {}
static void GLAPIENTRY stub_pixel_storei(UNUSED GLenum pname, UNUSED GLint param) {}
static void GLAPIENTRY stub_delete_program(UNUSED GLuint p) {}
static void GLAPIENTRY stub_delete_pipelines(UNUSED GLsizei n, UNUSED const GLuint *p) {}
static void GLAPIENTRY stub_delete_vaos(UNUSED GLsizei n, UNUSED const GLuint *a)
{
   g_delete_vaos_calls++;
}

static void GLAPIENTRY stub_gen_buffers(GLsizei n, GLuint *buffers)
{
   g_gen_buffers_calls++;
   for (GLsizei i = 0; i < n; i++)
      buffers[i] = g_next_buf_id++;
}

static void GLAPIENTRY stub_delete_buffers(UNUSED GLsizei n, UNUSED const GLuint *buffers)
{
   g_delete_buffers_calls++;
}

static void GLAPIENTRY stub_bind_buffer(GLenum target, GLuint buffer)
{
   g_bind_buffer_calls++;
   if (target == GL_PIXEL_UNPACK_BUFFER)
      g_bound_pbo = buffer;
}

static void GLAPIENTRY stub_buffer_data(GLenum target, GLsizeiptr size,
                                        const void *data, UNUSED GLenum usage)
{
   g_buffer_data_calls++;
   if (target == GL_PIXEL_UNPACK_BUFFER) {
      free(g_pbo_storage);
      g_pbo_storage = calloc(1, (size_t)size);
      g_pbo_storage_size = (size_t)size;
      if (data && g_pbo_storage)
         memcpy(g_pbo_storage, data, (size_t)size);
   }
}

static void *GLAPIENTRY stub_map_buffer_range(GLenum target, GLintptr offset,
                                              GLsizeiptr length, UNUSED GLbitfield access)
{
   g_map_calls++;
   if (g_fail_map) {
      g_pending_gl_error = GL_OUT_OF_MEMORY;
      return NULL;
   }
   if (target != GL_PIXEL_UNPACK_BUFFER || !g_pbo_storage)
      return NULL;
   if ((size_t)offset + (size_t)length > g_pbo_storage_size)
      return NULL;
   return g_pbo_storage + offset;
}

static GLboolean GLAPIENTRY stub_unmap_buffer(GLenum target)
{
   g_unmap_calls++;
   if (g_fail_unmap) {
      g_pending_gl_error = GL_OUT_OF_MEMORY;
      return GL_FALSE;
   }
   if (target != GL_PIXEL_UNPACK_BUFFER)
      return GL_FALSE;
   return GL_TRUE;
}

static void GLAPIENTRY stub_tex_sub_2d(UNUSED GLenum target, UNUSED GLint level,
                                       UNUSED GLint xoff, UNUSED GLint yoff,
                                       GLsizei width, GLsizei height,
                                       UNUSED GLenum format, UNUSED GLenum type,
                                       const void *pixels)
{
   g_tex_sub_2d_calls++;
   g_last_tex_ptr = pixels;
   g_last_tex_pbo_at_upload = g_bound_pbo;
   size_t bytes = (size_t)width * (size_t)height * 4;
   free(g_captured_upload);
   g_captured_upload = malloc(bytes);
   g_captured_upload_size = bytes;
   if (g_captured_upload) {
      if (g_bound_pbo != 0 && pixels == NULL && g_pbo_storage && g_pbo_storage_size >= bytes) {
         memcpy(g_captured_upload, g_pbo_storage, bytes);
      } else if (pixels != NULL) {
         memcpy(g_captured_upload, pixels, bytes);
      }
   }
}

static void GLAPIENTRY stub_vertex_attrib_pointer(UNUSED GLuint idx, UNUSED GLint size,
                                                  UNUSED GLenum type, UNUSED GLboolean norm,
                                                  UNUSED GLsizei stride, UNUSED const void *ptr) {}
static void GLAPIENTRY stub_enable_vaa(UNUSED GLuint idx) {}
static void GLAPIENTRY stub_disable_vaa(UNUSED GLuint idx) {}

static const GLubyte *GLAPIENTRY stub_get_string(GLenum name)
{
   switch (name) {
   case GL_VERSION: return (const GLubyte *)"4.1 Metal - 90.5";
   case GL_VENDOR: return (const GLubyte *)"Apple";
   case GL_RENDERER: return (const GLubyte *)"Apple GPU";
   default: return (const GLubyte *)"";
   }
}
static GLint g_last_fbo_layer;
static int g_read_pixels_calls;
static void GLAPIENTRY stub_get_integerv(UNUSED GLenum pname, GLint *params) { *params = 0; }
static void GLAPIENTRY stub_gen_framebuffers(GLsizei n, GLuint *ids)
{
   for (GLsizei i = 0; i < n; i++)
      ids[i] = (GLuint)(500 + i);
}
static void GLAPIENTRY stub_bind_framebuffer(UNUSED GLenum target, UNUSED GLuint fb) {}
static void GLAPIENTRY stub_delete_framebuffers(UNUSED GLsizei n, UNUSED const GLuint *ids) {}
static void GLAPIENTRY stub_fb_tex_layer(UNUSED GLenum target, UNUSED GLenum attachment,
                                         UNUSED GLuint texture, UNUSED GLint level, GLint layer)
{
   g_last_fbo_layer = layer;
}
static void GLAPIENTRY stub_read_buffer(UNUSED GLenum src) {}
static void GLAPIENTRY stub_clamp_color(UNUSED GLenum target, UNUSED GLenum clamp) {}
static void GLAPIENTRY stub_read_pixels(UNUSED GLint x, UNUSED GLint y,
                                        GLsizei width, GLsizei height,
                                        UNUSED GLenum format, UNUSED GLenum type, void *data)
{
   g_read_pixels_calls++;
   uint8_t *out = data;
   for (GLsizei row = 0; row < height; row++) {
      for (GLsizei col = 0; col < width * 4; col++) {
         out[(size_t)row * (size_t)width * 4 + (size_t)col] =
            (uint8_t)(((g_last_fbo_layer + 1) * 53 + row * 11 + col) & 0xff);
      }
   }
}

static bool test_multilayer_readpixels(void)
{
   g_read_pixels_calls = 0;
   g_last_fbo_layer = -1;
   struct vrend_context ctx = {0};
   struct vrend_sub_context sub = { .parent = &ctx };
   ctx.sub = &sub;
   vrend_state.current_ctx = &ctx;
   vrend_state.current_hw_ctx = &ctx;
   vrend_state.use_gles = false;
   vrend_state.use_core_profile = true;
   vrend_state.features[0] = 0;
   vrend_state.features[1] = 0;
   tex_conv_table[VIRGL_FORMAT_R8G8B8A8_UNORM].glformat = GL_RGBA;
   tex_conv_table[VIRGL_FORMAT_R8G8B8A8_UNORM].gltype = GL_UNSIGNED_BYTE;

   const uint32_t w = 4, h = 3, depth = 3;
   const uint32_t stride = 32;
   const uint32_t layer_stride = stride * (h + 2);
   const size_t total = (size_t)depth * layer_stride;
   uint8_t *dst = calloc(1, total);
   CHECK(dst != NULL, "alloc multilayer readpixels dst");

   struct iovec iov = { .iov_base = dst, .iov_len = total };
   struct pipe_box box = { .x = 0, .y = 0, .z = 1, .width = (int)w, .height = (int)h, .depth = (int)depth };
   struct vrend_transfer_info info = {
      .level = 0,
      .stride = stride,
      .layer_stride = layer_stride,
      .box = &box,
      .offset = 0,
   };
   struct vrend_resource res = {
      .base = { .format = VIRGL_FORMAT_R8G8B8A8_UNORM, .width0 = w, .height0 = h, .depth0 = 5, .array_size = 5 },
      .target = GL_TEXTURE_2D_ARRAY,
      .gl_id = 42,
      .y_0_top = false,
   };

   CHECK(vrend_transfer_send_readpixels(&ctx, &res, &iov, 1, &info) == 0,
         "multilayer vrend_transfer_send_readpixels succeeds");
   CHECK(g_read_pixels_calls == (int)depth, "readpixels called once per layer");
   for (uint32_t z = 0; z < depth; z++) {
      GLint layer = box.z + (GLint)z;
      for (uint32_t row = 0; row < h; row++) {
         const uint8_t *actual = dst + (size_t)z * layer_stride + (size_t)row * stride;
         for (uint32_t col = 0; col < w * 4; col++) {
            uint8_t expected = (uint8_t)(((layer + 1) * 53 + (GLint)row * 11 + (GLint)col) & 0xff);
            CHECK(actual[col] == expected, "multilayer padded readback matches layer pixels");
         }
      }
   }

   free(dst);
   vrend_state.current_ctx = NULL;
   vrend_state.current_hw_ctx = NULL;
   puts("PASS: multi-layer padded vrend_transfer_send_readpixels reads every slice");
   return true;
}

static bool test_pipe_eventfd(void)
{
   vrend_state.eventfd = -1;
   vrend_state.eventfd_write = -1;

   CHECK(vrend_eventfd_init() == 0, "vrend_eventfd_init succeeds");
   CHECK(vrend_state.eventfd >= 0 && vrend_state.eventfd_write >= 0, "eventfd descriptors valid");
#ifndef HAVE_EVENTFD_H
   CHECK(vrend_state.eventfd != vrend_state.eventfd_write, "pipe uses separate read/write fds");
   CHECK((fcntl(vrend_state.eventfd, F_GETFD) & FD_CLOEXEC) != 0, "read end FD_CLOEXEC");
   CHECK((fcntl(vrend_state.eventfd_write, F_GETFD) & FD_CLOEXEC) != 0, "write end FD_CLOEXEC");
   CHECK((fcntl(vrend_state.eventfd, F_GETFL) & O_NONBLOCK) != 0, "read end O_NONBLOCK");
   CHECK((fcntl(vrend_state.eventfd_write, F_GETFL) & O_NONBLOCK) != 0, "write end O_NONBLOCK");
#endif

   struct pollfd pfd = { .fd = vrend_state.eventfd, .events = POLLIN };
   CHECK(poll(&pfd, 1, 0) == 0, "pipe starts empty");

   CHECK(vrend_eventfd_signal() == 0, "first signal succeeds");
   CHECK(poll(&pfd, 1, 0) == 1 && (pfd.revents & POLLIN), "pipe readable after signal");

   for (int i = 0; i < 100000; i++) {
      CHECK(vrend_eventfd_signal() == 0, "repeated signal handles EAGAIN without blocking");
   }

   vrend_eventfd_flush();
   CHECK(poll(&pfd, 1, 0) == 0, "flush drains full pipe");

   int rfd = vrend_state.eventfd;
   int wfd = vrend_state.eventfd_write;
   vrend_eventfd_close();
   CHECK(vrend_state.eventfd == -1 && vrend_state.eventfd_write == -1, "close resets fds to -1");
   CHECK(fcntl(rfd, F_GETFD) == -1 && errno == EBADF, "read fd closed");
   CHECK(fcntl(wfd, F_GETFD) == -1 && errno == EBADF, "write fd closed");

   puts("PASS: pipe-backed eventfd init, non-blocking overflow, flush, and close");
   return true;
}

static bool test_iov_cursor_transfers(void)
{
   const uint32_t w = 13, h = 7, depth = 3;
   const uint32_t bpp = 4;
   const uint32_t stride = 64;
   /* Intentionally larger than stride * height0 to test explicit padded dst_layer_stride. */
   const uint32_t layer_stride = stride * (h + 5);
   const uint64_t base_off = 37;
   const size_t total_guest = (size_t)base_off + (size_t)depth * layer_stride + 53;

   uint8_t *guest_src = malloc(total_guest);
   uint8_t *guest_dst = calloc(1, total_guest);
   uint8_t *packed = malloc((size_t)w * h * depth * bpp);
   CHECK(guest_src && guest_dst && packed, "alloc transfer buffers");

   for (size_t i = 0; i < total_guest; i++)
      guest_src[i] = (uint8_t)((i * 73 + 19) & 0xff);

   const size_t splits[] = { 11, 29, 7, 131, 3, 257, 17, 509, 64, 19 };
   const unsigned num_iovs = (unsigned)(sizeof(splits) / sizeof(splits[0])) + 1;
   struct iovec iov_src[16], iov_dst[16];
   size_t pos = 0;
   for (unsigned i = 0; i < num_iovs; i++) {
      size_t len = (i + 1 == num_iovs) ? (total_guest - pos) : splits[i];
      iov_src[i].iov_base = guest_src + pos;
      iov_src[i].iov_len = len;
      iov_dst[i].iov_base = guest_dst + pos;
      iov_dst[i].iov_len = len;
      pos += len;
   }
   CHECK(pos == total_guest, "fragmented iov covers guest buffer");

   struct pipe_box box = { .x = 0, .y = 0, .z = 0, .width = (int)w, .height = (int)h, .depth = (int)depth };
   struct pipe_resource pres = {
      .format = VIRGL_FORMAT_R8G8B8A8_UNORM,
      .width0 = w,
      .height0 = h,
      .depth0 = depth,
   };

   for (int inv = 0; inv < 2; inv++) {
      bool invert = inv != 0;
      memset(packed, 0xcc, (size_t)w * h * depth * bpp);
      read_transfer_data(iov_src, num_iovs, (char *)packed, VIRGL_FORMAT_R8G8B8A8_UNORM,
                         base_off, stride, layer_stride, &box, invert);

      for (uint32_t d = 0; d < depth; d++) {
         for (uint32_t y = 0; y < h; y++) {
            uint32_t dst_y = invert ? (h - 1 - y) : y;
            const uint8_t *expected = guest_src + base_off + (size_t)d * layer_stride + (size_t)y * stride;
            const uint8_t *actual = packed + ((size_t)d * h + dst_y) * w * bpp;
            CHECK(memcmp(expected, actual, (size_t)w * bpp) == 0,
                  invert ? "inverted 3D fragmented read matches" : "normal 3D fragmented read matches");
         }
      }

      memset(guest_dst, 0xaa, total_guest);
      write_transfer_data(&pres, iov_dst, num_iovs, (char *)packed, stride, layer_stride, &box, 0, base_off, invert);

      for (uint32_t d = 0; d < depth; d++) {
         for (uint32_t y = 0; y < h; y++) {
            const uint8_t *expected = guest_src + base_off + (size_t)d * layer_stride + (size_t)y * stride;
            const uint8_t *actual = guest_dst + base_off + (size_t)d * layer_stride + (size_t)y * stride;
            CHECK(memcmp(expected, actual, (size_t)w * bpp) == 0,
                  invert ? "inverted padded-layer 3D write roundtrip matches" : "padded-layer 3D write roundtrip matches");
         }
      }
   }

   /* Tightly packed 3D fast path. */
   const uint32_t tight_stride = w * bpp;
   const uint32_t tight_layer = tight_stride * h;
   memset(packed, 0x55, (size_t)w * h * depth * bpp);
   read_transfer_data(iov_src, num_iovs, (char *)packed, VIRGL_FORMAT_R8G8B8A8_UNORM,
                      base_off, tight_stride, tight_layer, &box, false);
   CHECK(memcmp(packed, guest_src + base_off, (size_t)w * h * depth * bpp) == 0,
         "tightly packed 3D fast path matches");

   /* Short iov zero-fills tail (both tightly-packed and strided cursor paths). */
   uint8_t short_buf[16];
   memset(short_buf, 0x77, sizeof(short_buf));
   struct iovec short_iov = { .iov_base = short_buf, .iov_len = sizeof(short_buf) };
   struct pipe_box small_box = { .x = 0, .y = 0, .z = 0, .width = 8, .height = 2, .depth = 1 };
   memset(packed, 0xdd, 64);
   read_transfer_data(&short_iov, 1, (char *)packed, VIRGL_FORMAT_R8G8B8A8_UNORM,
                      0, 32, 64, &small_box, false);
   for (size_t i = 0; i < 16; i++)
      CHECK(packed[i] == 0x77, "tightly packed short iov preserves available prefix");
   for (size_t i = 16; i < 64; i++)
      CHECK(packed[i] == 0, "tightly packed short iov zero-fills unread tail");
   memset(packed, 0xdd, 64);
   read_transfer_data(&short_iov, 1, (char *)packed, VIRGL_FORMAT_R8G8B8A8_UNORM,
                      0, 40, 80, &small_box, false);
   for (size_t i = 0; i < 64; i++)
      CHECK(packed[i] == 0, "strided short iov zero-fills incomplete rows");

   /* check_iov_bounds must reject >4GiB transfer even when iov is larger than its 32-bit truncation (16 KiB). */
   uint8_t *big_iov_buf = calloc(1, 32768);
   CHECK(big_iov_buf != NULL, "alloc 32 KiB iov");
   struct iovec big_iov = { .iov_base = big_iov_buf, .iov_len = 32768 };
   struct vrend_resource huge_res = {
      .base = { .format = VIRGL_FORMAT_R8G8B8A8_UNORM, .width0 = 64, .height0 = 64, .depth0 = 64 },
   };
   struct pipe_box huge_box = { .x = 0, .y = 0, .z = 0, .width = 64, .height = 64, .depth = 5 };
   struct vrend_transfer_info huge_info = {
      .level = 0,
      .stride = 64 * 4,
      /* 4 * 0x40000000 + 16384 = 0x100004000; 32-bit truncation is 16384 <= 32768! */
      .layer_stride = 0x40000000u,
      .box = &huge_box,
      .offset = 0,
   };
   CHECK(!check_iov_bounds(&huge_res, &huge_info, &big_iov, 1),
         "check_iov_bounds rejects >4GiB transfer without 32-bit truncation");

   /* Implicit layer_stride overflowing 32 bits (65536 * 16384 * 4 = 4 GiB) must also be rejected. */
   struct vrend_resource huge_layer_res = {
      .base = { .format = VIRGL_FORMAT_R8G8B8A8_UNORM, .width0 = 65536, .height0 = 16384, .depth0 = 2 },
   };
   struct pipe_box small_layer_box = { .x = 0, .y = 0, .z = 0, .width = 4, .height = 1, .depth = 2 };
   struct vrend_transfer_info implicit_layer_info = {
      .level = 0,
      .stride = 0,
      .layer_stride = 0,
      .box = &small_layer_box,
      .offset = 0,
   };
   CHECK(!check_iov_bounds(&huge_layer_res, &implicit_layer_info, &big_iov, 1),
         "check_iov_bounds rejects implicit >4GiB layer_stride without 32-bit wrap");
   free(big_iov_buf);

   free(guest_src);
   free(guest_dst);
   free(packed);
   puts("PASS: O(H + num_iovs) fragmented 2D/3D, padded-layer, short-iov, and 64-bit bounds checks");
   return true;
}

static bool test_gl_state_caches(void)
{
   reset_gl_counters();
   struct vrend_context ctx = {0};
   struct vrend_sub_context sub = { .parent = &ctx };
   ctx.sub = &sub;
   vrend_state.current_ctx = &ctx;
   vrend_state.current_hw_ctx = &ctx;
   vrend_state.features[0] = 0;
   vrend_state.features[1] = 0;
   vrend_state.use_gles = false;
   vrend_state.use_core_profile = true;
   vrend_state.program_delete_gen = 1;
   vrend_state.buffer_delete_gen = 1;

   struct vrend_linked_shader_program prog_a = { .is_pipeline = false, .id.program = 11 };
   struct vrend_linked_shader_program prog_b = { .is_pipeline = false, .id.program = 22 };
   struct vrend_linked_shader_program pipe_c = { .is_pipeline = true, .id.pipeline = 33 };

   vrend_use_program(&prog_a);
   vrend_use_program(&prog_a);
   CHECK(g_use_program_calls == 1 && g_last_program == 11, "redundant vrend_use_program elided");

   vrend_use_program(&prog_b);
   CHECK(g_use_program_calls == 2 && g_last_program == 22, "switching program calls glUseProgram");

   vrend_use_program(&pipe_c);
   CHECK(g_use_program_calls == 3 && g_last_program == 0, "pipeline clears active program");
   CHECK(g_bind_pipeline_calls == 1 && g_last_pipeline == 33, "pipeline bound");
   vrend_use_program(&pipe_c);
   CHECK(g_bind_pipeline_calls == 1, "redundant pipeline bind elided");

   vrend_state.program_delete_gen++;
   vrend_use_program(&pipe_c);
   CHECK(g_bind_pipeline_calls == 2, "program_delete_gen invalidates cached program/pipeline");

   sub.fbo_origin_upper_left = true;
   sub.rs_state.front_ccw = 1;
   vrend_update_frontface_state(&sub);
   vrend_update_frontface_state(&sub);
   CHECK(g_frontface_calls == 1 && g_last_frontface == GL_CCW, "redundant glFrontFace elided");
   sub.fbo_origin_upper_left = false;
   vrend_update_frontface_state(&sub);
   CHECK(g_frontface_calls == 2 && g_last_frontface == GL_CW, "origin flip updates glFrontFace");

   /* Single-viewport DepthRange cache (!feat_viewport_array). */
   sub.vps[0].width = 100;
   sub.vps[0].height = 100;
   sub.vps[0].near_val = 0.0;
   sub.vps[0].far_val = 1.0;
   sub.viewport_state_dirty = 1;
   vrend_update_viewport_state(&sub);
   sub.vps[0].width = 200;
   sub.viewport_state_dirty = 1;
   vrend_update_viewport_state(&sub);
   CHECK(g_viewport_calls == 2 && g_depthrange_calls == 1, "unchanged glDepthRange elided");
   sub.vps[0].near_val = 0.25;
   sub.viewport_state_dirty = 1;
   vrend_update_viewport_state(&sub);
   CHECK(g_depthrange_calls == 2 && g_last_near == 0.25, "changed glDepthRange emitted");

   /* Multi-viewport DepthRangeIndexed preserves viewport 1 when viewport 0 changes. */
   set_feature(feat_viewport_array);
   sub.vps[0].depth_range_valid = false;
   sub.vps[1].depth_range_valid = false;
   sub.vps[0].near_val = 0.0;
   sub.vps[0].far_val = 1.0;
   sub.vps[1].near_val = 0.5;
   sub.vps[1].far_val = 0.9;
   sub.viewport_state_dirty = 0x3;
   int non_indexed_before = g_depthrange_calls;
   vrend_update_viewport_state(&sub);
   CHECK(g_depthrange_calls == non_indexed_before && g_depthrange_indexed_calls == 2,
         "multi-viewport uses glDepthRangeIndexed for viewport 0 and 1");
   sub.vps[0].near_val = 0.1;
   sub.viewport_state_dirty = 0x1;
   vrend_update_viewport_state(&sub);
   CHECK(g_depthrange_calls == non_indexed_before && g_depthrange_indexed_calls == 3 &&
         g_last_depthrange_idx == 0 && sub.vps[1].depth_range_valid,
         "updating viewport 0 uses glDepthRangeIndexed(0) without invalidating viewport 1");
   vrend_state.features[0] = 0;
   vrend_state.features[1] = 0;

   struct vrend_vertex_element_array *ve = CALLOC_STRUCT(vrend_vertex_element_array);
   CHECK(ve != NULL, "alloc ve");
   ve->owning_sub = &sub;
   ve->count = 0;
   sub.ve = ve;
   sub.vbo_dirty = true;
   vrend_draw_bind_vertex_legacy(&ctx, ve);
   CHECK(!sub.vbo_dirty, "vrend_draw_bind_vertex_legacy clears vbo_dirty");

   vrend_bind_vertex_elements_state(&ctx, 0);
   CHECK(sub.ve == NULL && sub.vbo_dirty, "unbinding ve sets vbo_dirty");

   sub.ve = ve;
   sub.vbo_dirty = false;
   sub.gl_ebo_valid = true;
   vrend_destroy_vertex_elements_object(ve);
   CHECK(sub.ve == NULL && sub.vbo_dirty, "destroying bound ve clears pointer and marks vbo_dirty");

   struct vrend_resource tex_rgba = { .base.format = VIRGL_FORMAT_R8G8B8A8_UNORM, .target = GL_TEXTURE_2D };
   struct vrend_resource tex_srgb = {
      .base.format = VIRGL_FORMAT_B8G8R8A8_UNORM,
      .target = GL_TEXTURE_2D,
      .storage_bits = VREND_STORAGE_EGL_IMAGE,
   };
   struct vrend_surface surf_rgba = { .format = VIRGL_FORMAT_R8G8B8A8_UNORM, .texture = &tex_rgba };
   struct vrend_surface surf_srgb = { .format = VIRGL_FORMAT_R8G8B8A8_SRGB, .texture = &tex_srgb };
   sub.nr_cbufs = 1;
   sub.surf[0] = &surf_rgba;
   sub.shader_dirty = false;
   vrend_hw_emit_framebuffer_state(&sub);
   CHECK(!sub.shader_dirty, "unchanged framebuffer swizzle/srgb keeps shader_dirty clear");
   sub.surf[0] = &surf_srgb;
   vrend_hw_emit_framebuffer_state(&sub);
   CHECK(sub.swizzle_output_rgb_to_bgr != 0 && sub.needs_manual_srgb_encode_bitmask != 0 && sub.shader_dirty,
         "RGB/BGR swizzle and manual sRGB delta marks shader_dirty");
   sub.shader_dirty = false;
   vrend_hw_emit_framebuffer_state(&sub);
   CHECK(!sub.shader_dirty, "steady RGB/BGR swizzle does not re-dirty shader");
   sub.surf[0] = &surf_rgba;
   vrend_hw_emit_framebuffer_state(&sub);
   CHECK(sub.swizzle_output_rgb_to_bgr == 0 && sub.shader_dirty, "clearing swizzle marks shader_dirty");

   sub.gl_ebo_valid = true;
   sub.gl_indirect_buf_valid = true;
   vrend_note_buffer_target_unbound(GL_ELEMENT_ARRAY_BUFFER);
   CHECK(!sub.gl_ebo_valid && sub.gl_indirect_buf_valid, "EBO unbind invalidates gl_ebo_valid only");
   vrend_note_buffer_target_unbound(GL_DRAW_INDIRECT_BUFFER);
   CHECK(!sub.gl_indirect_buf_valid, "indirect unbind invalidates gl_indirect_buf_valid");

   vrend_state.current_ctx = NULL;
   vrend_state.current_hw_ctx = NULL;
   puts("PASS: GL state caches, multi-viewport indexed depth range, and invalidation barriers");
   return true;
}

static bool test_pbo_upload_paths(void)
{
   reset_gl_counters();
   struct vrend_context ctx = {0};
   struct vrend_sub_context sub = { .parent = &ctx };
   ctx.sub = &sub;
   vrend_state.current_ctx = &ctx;
   vrend_state.current_hw_ctx = &ctx;
   vrend_state.use_gles = false;
   vrend_state.use_core_profile = true;
   tex_conv_table[VIRGL_FORMAT_R8G8B8A8_UNORM].glformat = GL_RGBA;
   tex_conv_table[VIRGL_FORMAT_R8G8B8A8_UNORM].gltype = GL_UNSIGNED_BYTE;
   tex_conv_table[VIRGL_FORMAT_Z24X8_UNORM].glformat = GL_DEPTH_COMPONENT;
   tex_conv_table[VIRGL_FORMAT_Z24X8_UNORM].gltype = GL_UNSIGNED_INT;

   const uint32_t w = 256, h = 64;
   const size_t bytes = (size_t)w * h * 4;
   uint8_t *src = malloc(bytes);
   CHECK(src != NULL, "alloc upload buffer");
   for (uint32_t y = 0; y < h; y++) {
      for (uint32_t x = 0; x < w * 4; x++) {
         src[(size_t)y * w * 4 + x] = (uint8_t)((y * 37 + x * 13 + 7) & 0xff);
      }
   }

   struct iovec iov = { .iov_base = src, .iov_len = bytes };
   struct pipe_box box = { .x = 0, .y = 0, .z = 0, .width = (int)w, .height = (int)h, .depth = 1 };
   struct vrend_transfer_info info = { .level = 0, .stride = w * 4, .layer_stride = (uint32_t)bytes, .box = &box, .offset = 0 };
   struct vrend_resource res = {
      .base = { .format = VIRGL_FORMAT_R8G8B8A8_UNORM, .width0 = w, .height0 = h, .depth0 = 1 },
      .target = GL_TEXTURE_2D,
      .gl_id = 7,
      .y_0_top = true,
   };

   CHECK(vrend_renderer_transfer_write_iov(&ctx, &res, &iov, 1, &info) == 0, "PBO upload succeeds");
#ifdef __APPLE__
   CHECK(g_gen_buffers_calls == 1 && sub.upload_pbo != 0, "PBO allocated once");
   CHECK(g_tex_sub_2d_calls == 1 && g_last_tex_ptr == NULL && g_last_tex_pbo_at_upload == sub.upload_pbo,
         "glTexSubImage2D used bound PBO with NULL offset");
   CHECK(g_bound_pbo == 0, "PBO unbound after upload");
   for (uint32_t y = 0; y < h; y++) {
      CHECK(memcmp(g_captured_upload + (size_t)(h - 1 - y) * w * 4, src + (size_t)y * w * 4, w * 4) == 0,
            "PBO upload preserved y_0_top row inversion");
   }

   res.y_0_top = false;
   CHECK(vrend_renderer_transfer_write_iov(&ctx, &res, &iov, 1, &info) == 0, "second PBO upload succeeds");
   CHECK(g_gen_buffers_calls == 1, "PBO reused across uploads");
   CHECK(memcmp(g_captured_upload, src, bytes) == 0, "non-inverted PBO upload matches");

   struct pipe_box small_box = { .x = 0, .y = 0, .z = 0, .width = 64, .height = 64, .depth = 1 };
   struct vrend_transfer_info small_info = { .level = 0, .stride = 64 * 4, .layer_stride = 64 * 64 * 4, .box = &small_box, .offset = 0 };
   int maps_before = g_map_calls;
   CHECK(vrend_renderer_transfer_write_iov(&ctx, &res, &iov, 1, &small_info) == 0, "small upload succeeds");
   CHECK(g_map_calls == maps_before && g_last_tex_ptr != NULL && g_last_tex_pbo_at_upload == 0,
         "small upload bypasses PBO");

   /* Map failure sets GL_OUT_OF_MEMORY; fallback must drain error, delete PBO, and upload from client memory. */
   g_fail_map = true;
   CHECK(vrend_renderer_transfer_write_iov(&ctx, &res, &iov, 1, &info) == 0, "map failure falls back");
   CHECK(g_bound_pbo == 0 && g_last_tex_pbo_at_upload == 0 && g_last_tex_ptr != NULL,
         "map failure unbound PBO and uploaded from client memory");
   CHECK(g_pending_gl_error == GL_NO_ERROR && sub.upload_pbo == 0,
         "map failure drained GL error and released upload_pbo");
   CHECK(memcmp(g_captured_upload, src, bytes) == 0, "map failure fallback uploaded exact bytes");
   g_fail_map = false;

   /* Unmap failure sets GL_OUT_OF_MEMORY; fallback must drain error and release PBO. */
   g_fail_unmap = true;
   CHECK(vrend_renderer_transfer_write_iov(&ctx, &res, &iov, 1, &info) == 0, "unmap failure falls back");
   CHECK(g_bound_pbo == 0 && g_last_tex_pbo_at_upload == 0 && g_last_tex_ptr != NULL,
         "unmap failure unbound PBO and uploaded from client memory");
   CHECK(g_pending_gl_error == GL_NO_ERROR && sub.upload_pbo == 0,
         "unmap failure drained GL error and released upload_pbo");
   g_fail_unmap = false;

   struct vrend_resource zres = res;
   zres.base.format = VIRGL_FORMAT_Z24X8_UNORM;
   maps_before = g_map_calls;
   CHECK(vrend_renderer_transfer_write_iov(&ctx, &zres, &iov, 1, &info) == 0, "Z24X8 upload succeeds");
   CHECK(g_map_calls == maps_before && g_last_tex_pbo_at_upload == 0, "Z24X8 bypasses PBO");
#endif

   free(src);
   free(g_pbo_storage);
   g_pbo_storage = NULL;
   free(g_captured_upload);
   g_captured_upload = NULL;
   vrend_state.current_ctx = NULL;
   vrend_state.current_hw_ctx = NULL;
   puts("PASS: Apple core-profile PBO upload, threshold, reuse, and GL-error-safe fallback paths");
   return true;
}

static virgl_gl_context stub_create_ctx_fail(UNUSED int handle, UNUSED struct virgl_gl_ctx_param *param)
{
   return NULL;
}

static virgl_gl_context stub_create_ctx_ok(UNUSED int handle, UNUSED struct virgl_gl_ctx_param *param)
{
   static int dummy_ctx;
   return (virgl_gl_context)&dummy_ctx;
}

static void stub_destroy_ctx(UNUSED virgl_gl_context ctx) {}
static int stub_make_current(UNUSED virgl_gl_context ctx) { return 0; }

static atomic_int g_wait_sync_timeouts_remaining;
static atomic_bool g_wait_sync_forever;
static atomic_int g_wait_sync_calls;

static GLenum GLAPIENTRY stub_client_wait_sync(UNUSED GLsync sync, UNUSED GLbitfield flags,
                                               UNUSED GLuint64 timeout)
{
   atomic_fetch_add(&g_wait_sync_calls, 1);
   if (atomic_load(&g_wait_sync_forever))
      return GL_TIMEOUT_EXPIRED;
   int rem = atomic_load(&g_wait_sync_timeouts_remaining);
   while (rem > 0) {
      if (atomic_compare_exchange_weak(&g_wait_sync_timeouts_remaining, &rem, rem - 1))
         return GL_TIMEOUT_EXPIRED;
   }
   return GL_ALREADY_SIGNALED;
}

static void GLAPIENTRY stub_delete_sync(UNUSED GLsync sync) {}

static mtx_t g_retire_test_mtx;
static cnd_t g_retire_entered_cond;
static cnd_t g_retire_release_cond;
static bool g_retire_entered;
static bool g_retire_allow_exit;
static atomic_bool g_free_fences_finished;
static atomic_int g_ctx_b_retired;
static atomic_int g_ctx_a_retired;

static void blocking_fence_retire_a(UNUSED uint64_t fence_id, UNUSED void *data)
{
   atomic_fetch_add(&g_ctx_a_retired, 1);
   mtx_lock(&g_retire_test_mtx);
   g_retire_entered = true;
   cnd_signal(&g_retire_entered_cond);
   while (!g_retire_allow_exit)
      cnd_wait(&g_retire_release_cond, &g_retire_test_mtx);
   mtx_unlock(&g_retire_test_mtx);
}

static void counting_fence_retire_b(UNUSED uint64_t fence_id, UNUSED void *data)
{
   atomic_fetch_add(&g_ctx_b_retired, 1);
}

static int free_fences_caller(void *arg)
{
   vrend_free_fences_for_context((struct vrend_context *)arg);
   atomic_store(&g_free_fences_finished, true);
   return 0;
}

static bool test_sync_thread_lifecycle_and_races(void)
{
   struct vrend_if_cbs cbs_fail = {
      .create_gl_context_surfaceless = stub_create_ctx_fail,
      .destroy_gl_context_surfaceless = stub_destroy_ctx,
      .make_current_surfaceless = stub_make_current,
   };
   struct vrend_if_cbs cbs_ok = {
      .create_gl_context_surfaceless = stub_create_ctx_ok,
      .destroy_gl_context_surfaceless = stub_destroy_ctx,
      .make_current_surfaceless = stub_make_current,
   };

   list_inithead(&vrend_state.fence_list);
   list_inithead(&vrend_state.fence_wait_list);
   vrend_state.eventfd = -1;
   vrend_state.eventfd_write = -1;
   vrend_state.sync_thread = 0;
   vrend_state.use_gles = false;
   vrend_state.use_egl_fence = false;
   vrend_state.use_async_fence_cb = true;
   atomic_store(&g_wait_sync_forever, false);
   atomic_store(&g_wait_sync_timeouts_remaining, 0);
   atomic_store(&g_wait_sync_calls, 0);

   /* 1. Initial context creation failure leaves threaded sync disabled and poll_fd == -1. */
   vrend_clicbs = &cbs_fail;
   vrend_renderer_use_threaded_sync();
   CHECK(vrend_state.sync_thread == 0 && vrend_state.eventfd == -1 && vrend_renderer_get_poll_fd() == -1,
         "failed initial sync context creation leaves poll_fd == -1");

   /* 2. Start sync thread, stop it (keeping pipe open like prepare_reset), then fail restart. */
   vrend_clicbs = &cbs_ok;
   vrend_renderer_use_threaded_sync();
   CHECK(vrend_state.sync_thread != 0 && vrend_renderer_get_poll_fd() >= 0,
         "threaded sync starts with valid poll_fd");
   int old_rfd = vrend_state.eventfd;
   vrend_free_sync_thread();
   CHECK(vrend_renderer_get_poll_fd() == -1, "poll_fd is -1 while sync thread is stopped");
   vrend_clicbs = &cbs_fail;
   vrend_renderer_use_threaded_sync();
   CHECK(vrend_state.sync_thread == 0 && vrend_state.eventfd == -1 && vrend_renderer_get_poll_fd() == -1,
         "failed restart after reset closes stale pipe and returns poll_fd == -1");
   CHECK(fcntl(old_rfd, F_GETFD) == -1 && errno == EBADF, "stale pipe descriptor was closed");

   /* 3. Multi-fence queued context teardown while wait_sync is unlocked + do_wait timeout retries. */
   vrend_clicbs = &cbs_ok;
   vrend_renderer_use_threaded_sync();
   CHECK(vrend_state.sync_thread != 0 && vrend_renderer_get_poll_fd() >= 0,
         "threaded sync restarted cleanly");

   mtx_init(&g_retire_test_mtx, mtx_plain);
   cnd_init(&g_retire_entered_cond);
   cnd_init(&g_retire_release_cond);
   g_retire_entered = false;
   g_retire_allow_exit = false;
   atomic_store(&g_free_fences_finished, false);
   atomic_store(&g_ctx_a_retired, 0);
   atomic_store(&g_ctx_b_retired, 0);
   atomic_store(&g_wait_sync_timeouts_remaining, 3);
   atomic_store(&g_wait_sync_calls, 0);

   struct vrend_context ctx_a = { .fence_retire = blocking_fence_retire_a };
   struct vrend_context ctx_b = { .fence_retire = counting_fence_retire_b };

   /* Queue 3 fences for ctx_a followed by 1 fence for ctx_b. */
   mtx_lock(&vrend_state.fence_mutex);
   for (int i = 0; i < 4; i++) {
      struct vrend_fence *f = CALLOC_STRUCT(vrend_fence);
      CHECK(f != NULL, "alloc fence");
      f->ctx = (i < 3) ? &ctx_a : &ctx_b;
      f->fence_id = (uint64_t)(100 + i);
      f->glsyncobj = (GLsync)(uintptr_t)(0x1000 + i);
      list_addtail(&f->fences, &vrend_state.fence_wait_list);
   }
   cnd_signal(&vrend_state.fence_cond);
   mtx_unlock(&vrend_state.fence_mutex);

   mtx_lock(&g_retire_test_mtx);
   while (!g_retire_entered)
      cnd_wait(&g_retire_entered_cond, &g_retire_test_mtx);
   mtx_unlock(&g_retire_test_mtx);
   CHECK(atomic_load(&g_wait_sync_calls) >= 4, "do_wait retried GL_TIMEOUT_EXPIRED before signaling");

   /* Destroy ctx_a while thread_sync is inside fence_retire for fence 0 and fences 1,2 are still queued. */
   thrd_t waiter;
   CHECK(thrd_create(&waiter, free_fences_caller, &ctx_a) == thrd_success, "spawn context teardown thread");
   /* Synchronize deterministically: wait until vrend_free_fences_for_context has removed ctx_a's
    * remaining queued fences (leaving only ctx_b's single fence) before entering fence_retire_cond. */
   struct timespec poll_pause = { 0, 1000000L };
   bool queued_removed = false;
   for (int i = 0; i < 1000; i++) {
      mtx_lock(&vrend_state.fence_mutex);
      int count = 0;
      list_for_each_entry(struct vrend_fence, f, &vrend_state.fence_wait_list, fences)
         count++;
      mtx_unlock(&vrend_state.fence_mutex);
      if (count == 1) {
         queued_removed = true;
         break;
      }
      nanosleep(&poll_pause, NULL);
   }
   CHECK(queued_removed, "vrend_free_fences_for_context removed ctx_a queued fences while retiring");
   CHECK(!atomic_load(&g_free_fences_finished),
         "vrend_free_fences_for_context blocks while fence_retire is executing");

   mtx_lock(&g_retire_test_mtx);
   g_retire_allow_exit = true;
   cnd_signal(&g_retire_release_cond);
   mtx_unlock(&g_retire_test_mtx);

   thrd_join(waiter, NULL);
   CHECK(atomic_load(&g_free_fences_finished), "vrend_free_fences_for_context unblocks after retire");

   struct timespec brief = { 0, 10 * 1000 * 1000 };

   /* Wait for ctx_b's fence to retire (proving queue head reacquisition survived removal of ctx_a's queued fences). */
   for (int i = 0; i < 100 && atomic_load(&g_ctx_b_retired) == 0; i++)
      nanosleep(&brief, NULL);
   CHECK(atomic_load(&g_ctx_a_retired) == 1 && atomic_load(&g_ctx_b_retired) == 1,
         "removed ctx_a queued fences skipped safely and ctx_b fence retired");

   /* 4. Spurious poll_cond wake and video upload-incomplete retry before fence retirement. */
   atomic_store(&g_ctx_b_retired, 0);
   struct vrend_fence *vf = CALLOC_STRUCT(vrend_fence);
   CHECK(vf != NULL, "alloc video fence");
   vf->ctx = &ctx_b;
   vf->fence_id = 200;
   vf->glsyncobj = (GLsync)(uintptr_t)0x2000;
   vf->video_dec_seq = 1;

   mtx_lock(&vrend_state.fence_mutex);
   list_addtail(&vf->fences, &vrend_state.fence_wait_list);
   cnd_signal(&vrend_state.fence_cond);
   mtx_unlock(&vrend_state.fence_mutex);

   struct pollfd pfd = { .fd = vrend_state.eventfd, .events = POLLIN };
   CHECK(poll(&pfd, 1, 1000) == 1, "video fence signaled poll eventfd");

   /* First: spurious poll_cond signal while polling is still true must NOT retire fence. */
   mtx_lock(&vrend_state.poll_mutex);
   cnd_signal(&vrend_state.poll_cond);
   mtx_unlock(&vrend_state.poll_mutex);
   nanosleep(&brief, NULL);
   CHECK(atomic_load(&g_ctx_b_retired) == 0, "spurious poll_cond wake does not retire video fence");

   /* Second: incomplete upload wake (polling=false, poll_video_ready=false) must re-signal instead of retiring. */
   vrend_eventfd_flush();
   mtx_lock(&vrend_state.poll_mutex);
   vrend_state.poll_video_ready = false;
   vrend_state.polling = false;
   cnd_signal(&vrend_state.poll_cond);
   mtx_unlock(&vrend_state.poll_mutex);
   CHECK(poll(&pfd, 1, 1000) == 1, "incomplete video upload re-signaled poll eventfd");
   CHECK(atomic_load(&g_ctx_b_retired) == 0, "incomplete video upload did not retire fence");

   /* Third: real completion allows video fence to retire cleanly. */
   vrend_eventfd_flush();
   mtx_lock(&vrend_state.poll_mutex);
   vrend_state.poll_video_ready = true;
   vrend_state.polling = false;
   cnd_signal(&vrend_state.poll_cond);
   mtx_unlock(&vrend_state.poll_mutex);
   for (int i = 0; i < 100 && atomic_load(&g_ctx_b_retired) == 0; i++)
      nanosleep(&brief, NULL);
   CHECK(atomic_load(&g_ctx_b_retired) == 1, "completed video upload retired fence");

   /* 5. Query queued during an active GL fence wait AND standalone query with no fences both wake eventfd. */
   atomic_store(&g_ctx_b_retired, 0);
   atomic_store(&vrend_state.has_waiting_queries, false);
   atomic_store(&g_wait_sync_forever, true);
   struct vrend_fence *qf = CALLOC_STRUCT(vrend_fence);
   CHECK(qf != NULL, "alloc query fence");
   qf->ctx = &ctx_b;
   qf->fence_id = 250;
   qf->glsyncobj = (GLsync)(uintptr_t)0x2500;
   atomic_store(&g_wait_sync_calls, 0);
   mtx_lock(&vrend_state.fence_mutex);
   list_addtail(&qf->fences, &vrend_state.fence_wait_list);
   cnd_signal(&vrend_state.fence_cond);
   mtx_unlock(&vrend_state.fence_mutex);
   /* Wait until do_wait() has actually started before setting has_waiting_queries. */
   for (int i = 0; i < 1000 && atomic_load(&g_wait_sync_calls) == 0; i++)
      nanosleep(&poll_pause, NULL);
   CHECK(atomic_load(&g_wait_sync_calls) > 0, "do_wait entered before query arrived");
   atomic_store(&vrend_state.has_waiting_queries, true);
   atomic_store(&g_wait_sync_forever, false);
   CHECK(poll(&pfd, 1, 1000) == 1, "query queued mid-fence-wait signaled poll eventfd");
   CHECK(atomic_load(&g_ctx_b_retired) == 0, "fence waits for query poll before retiring");
   vrend_eventfd_flush();
   mtx_lock(&vrend_state.poll_mutex);
   atomic_store(&vrend_state.has_waiting_queries, false);
   vrend_state.polling = false;
   cnd_signal(&vrend_state.poll_cond);
   mtx_unlock(&vrend_state.poll_mutex);
   for (int i = 0; i < 100 && atomic_load(&g_ctx_b_retired) == 0; i++)
      nanosleep(&brief, NULL);
   CHECK(atomic_load(&g_ctx_b_retired) == 1, "fence retired after query poll completed");

   /* Standalone waiting query with empty fence_wait_list wakes worker and signals eventfd. */
   vrend_eventfd_flush();
   atomic_store(&vrend_state.has_waiting_queries, true);
   mtx_lock(&vrend_state.fence_mutex);
   cnd_signal(&vrend_state.fence_cond);
   mtx_unlock(&vrend_state.fence_mutex);
   CHECK(poll(&pfd, 1, 1000) == 1, "standalone waiting query signaled poll eventfd without any fence");
   atomic_store(&vrend_state.has_waiting_queries, false);
   vrend_eventfd_flush();

   /* 6. Shutdown while do_wait is perpetually unsignaled exits promptly via stop_sync_thread_flag. */
   atomic_store(&g_ctx_b_retired, 0);
   atomic_store(&g_wait_sync_forever, true);
   struct vrend_fence *hung = CALLOC_STRUCT(vrend_fence);
   CHECK(hung != NULL, "alloc hung fence");
   hung->ctx = &ctx_b;
   hung->fence_id = 300;
   hung->glsyncobj = (GLsync)(uintptr_t)0x3000;
   mtx_lock(&vrend_state.fence_mutex);
   list_addtail(&hung->fences, &vrend_state.fence_wait_list);
   cnd_signal(&vrend_state.fence_cond);
   mtx_unlock(&vrend_state.fence_mutex);
   nanosleep(&brief, NULL);

   struct timespec t0, t1;
   clock_gettime(CLOCK_MONOTONIC, &t0);
   vrend_free_sync_thread();
   clock_gettime(CLOCK_MONOTONIC, &t1);
   double elapsed_ms = (t1.tv_sec - t0.tv_sec) * 1000.0 + (t1.tv_nsec - t0.tv_nsec) / 1e6;
   CHECK(elapsed_ms < 1000.0, "vrend_free_sync_thread stops unsignaled do_wait promptly");
   CHECK(atomic_load(&g_ctx_b_retired) == 0, "stopped fence was not retired during shutdown");

   vrend_eventfd_close();
   atomic_store(&g_wait_sync_forever, false);
   atomic_store(&vrend_state.has_waiting_queries, false);
   cnd_destroy(&g_retire_release_cond);
   cnd_destroy(&g_retire_entered_cond);
   mtx_destroy(&g_retire_test_mtx);
   vrend_clicbs = NULL;
   puts("PASS: async sync thread restart fallback, multi-fence teardown, video retry, and prompt shutdown");
   return true;
}

int main(void)
{
   epoxy_glGetError = stub_get_error;
   epoxy_glUseProgram = stub_use_program;
   epoxy_glBindProgramPipeline = stub_bind_pipeline;
   epoxy_glFrontFace = stub_frontface;
   epoxy_glViewport = stub_viewport;
   epoxy_glViewportIndexedf = stub_viewport_indexedf;
   epoxy_glDepthRange = stub_depthrange;
   epoxy_glDepthRangeIndexed = stub_depthrange_indexed;
   epoxy_glDrawBuffers = stub_draw_buffers;
   epoxy_glEnable = stub_enable;
   epoxy_glDisable = stub_disable;
   epoxy_glBindTexture = stub_bind_texture;
   epoxy_glPixelStorei = stub_pixel_storei;
   epoxy_glDeleteProgram = stub_delete_program;
   epoxy_glDeleteProgramPipelines = stub_delete_pipelines;
   epoxy_glDeleteVertexArrays = stub_delete_vaos;
   epoxy_glGenBuffers = stub_gen_buffers;
   epoxy_glDeleteBuffers = stub_delete_buffers;
   epoxy_glBindBuffer = stub_bind_buffer;
   epoxy_glBufferData = stub_buffer_data;
   epoxy_glMapBufferRange = stub_map_buffer_range;
   epoxy_glUnmapBuffer = stub_unmap_buffer;
   epoxy_glTexSubImage2D = stub_tex_sub_2d;
   epoxy_glVertexAttribPointer = stub_vertex_attrib_pointer;
   epoxy_glEnableVertexAttribArray = stub_enable_vaa;
   epoxy_glDisableVertexAttribArray = stub_disable_vaa;
   epoxy_glClientWaitSync = stub_client_wait_sync;
   epoxy_glDeleteSync = stub_delete_sync;
   epoxy_glGetString = stub_get_string;
   epoxy_glGetIntegerv = stub_get_integerv;
   epoxy_glGenFramebuffers = stub_gen_framebuffers;
   epoxy_glBindFramebuffer = stub_bind_framebuffer;
   epoxy_glDeleteFramebuffers = stub_delete_framebuffers;
   epoxy_glFramebufferTextureLayer = stub_fb_tex_layer;
   epoxy_glReadBuffer = stub_read_buffer;
   epoxy_glClampColor = stub_clamp_color;
   epoxy_glReadPixels = stub_read_pixels;

   bool passed = true;
   passed &= test_pipe_eventfd();
   passed &= test_iov_cursor_transfers();
   passed &= test_multilayer_readpixels();
   passed &= test_gl_state_caches();
   passed &= test_pbo_upload_paths();
   passed &= test_sync_thread_lifecycle_and_races();
   return passed ? 0 : 1;
}
