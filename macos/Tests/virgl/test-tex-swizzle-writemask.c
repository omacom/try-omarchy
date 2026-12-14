#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include "util/u_formats.h"
#include "tgsi/tgsi_text.h"
#include "vrend/vrend_shader.h"
#include "vrend/vrend_strbuf.h"

static bool translate_shader(const char *tgsi,
                             const struct vrend_shader_key *key,
                             char *out,
                             size_t out_size)
{
   struct tgsi_token tokens[512];
   struct vrend_shader_cfg cfg = {
      .glsl_version = 410,
      .max_draw_buffers = 8,
      .use_core_profile = true,
   };
   struct vrend_shader_info info = {0};
   struct vrend_variable_shader_info variable_info = {0};
   struct vrend_strarray output = {0};

   if (!tgsi_text_translate(tgsi, tokens, 512)) {
      fprintf(stderr, "FAIL: TGSI parse error\n");
      return false;
   }
   if (!strarray_alloc(&output, 3) ||
       !vrend_convert_shader(NULL, &cfg, tokens, 0, key, &info,
                             &variable_info, &output)) {
      fprintf(stderr, "FAIL: vrend_convert_shader failed\n");
      strarray_free(&output, true);
      return false;
   }

   out[0] = '\0';
   for (int i = 0; i < output.num_strings; i++) {
      strncat(out, output.strings[i].buf, out_size - strlen(out) - 1);
   }
   strarray_free(&output, true);
   return true;
}

static bool find_line_containing(const char *glsl,
                                 const char *needle,
                                 char *line_out,
                                 size_t line_size)
{
   const char *pos = strstr(glsl, needle);
   if (!pos)
      return false;

   const char *start = pos;
   while (start > glsl && start[-1] != '\n')
      start--;
   const char *end = strchr(pos, '\n');
   size_t len = end ? (size_t)(end - start) : strlen(start);
   if (len >= line_size)
      len = line_size - 1;
   memcpy(line_out, start, len);
   line_out[len] = '\0';
   return true;
}

static bool test_non_swizzled_scalar_writemask(void)
{
   const char *tgsi =
      "FRAG\n"
      "DCL IN[0], GENERIC[0], LINEAR\n"
      "DCL OUT[0], COLOR\n"
      "DCL SAMP[0]\n"
      "DCL SVIEW[0], 2D_ARRAY, FLOAT\n"
      "DCL TEMP[1..2], LOCAL\n"
      "MOV TEMP[1], IN[0]\n"
      "TEX TEMP[2].x, TEMP[1].xyww, SAMP[0], 2D_ARRAY\n"
      "MOV OUT[0], TEMP[2].xxxx\n"
      "END\n";
   struct vrend_shader_key key = {0};
   char glsl[32768];
   char line[512];

   if (!translate_shader(tgsi, &key, glsl, sizeof(glsl)))
      return false;

   bool ok = !strstr(glsl, "vec4 val =") &&
             find_line_containing(glsl, "texture(fssamp0,", line, sizeof(line)) &&
             strstr(line, ").x)") != NULL;
   if (!ok) {
      fprintf(stderr, "FAIL: non-swizzled scalar writemask\n%s\n", glsl);
      return false;
   }
   puts("PASS: non-swizzled TEX with scalar writemask emits direct texture(...).x");
   return true;
}

static bool test_swizzled_scalar_writemask(void)
{
   const char *tgsi =
      "FRAG\n"
      "DCL IN[0], GENERIC[0], LINEAR\n"
      "DCL OUT[0], COLOR\n"
      "DCL SAMP[0]\n"
      "DCL SVIEW[0], 2D_ARRAY, FLOAT\n"
      "DCL TEMP[1..2], LOCAL\n"
      "MOV TEMP[1], IN[0]\n"
      "TEX TEMP[2].x, TEMP[1].xyww, SAMP[0], 2D_ARRAY\n"
      "MOV OUT[0], TEMP[2].xxxx\n"
      "END\n";
   struct vrend_shader_key key = {0};
   vrend_shader_sampler_views_mask_set(key.sampler_views_lower_swizzle_mask, 0);
   key.tex_swizzle[0] = (uint16_t)(PIPE_SWIZZLE_0 |
                                   (PIPE_SWIZZLE_0 << 3) |
                                   (PIPE_SWIZZLE_0 << 6) |
                                   (PIPE_SWIZZLE_X << 9));
   char glsl[32768];
   char val_line[512];

   if (!translate_shader(tgsi, &key, glsl, sizeof(glsl)))
      return false;

   bool ok = find_line_containing(glsl, "vec4 val =", val_line, sizeof(val_line)) &&
             strstr(val_line, "vec4 val = (texture(fssamp0,") != NULL &&
             strstr(val_line, "));") != NULL &&
             strstr(val_line, ").x;") == NULL &&
             strstr(glsl, "val = vec4(0.0, 0.0, 0.0, val.x);") != NULL &&
             strstr(glsl, "temp2.x = float(val.x);") != NULL;
   if (!ok) {
      fprintf(stderr, "FAIL: swizzled scalar writemask\n%s\n", glsl);
      return false;
   }
   puts("PASS: swizzle-lowered TEX keeps vec4 val full-width and applies writemask on assignment");
   return true;
}

static bool test_swizzled_sint_sampler(void)
{
   const char *tgsi =
      "FRAG\n"
      "DCL IN[0], GENERIC[0], LINEAR\n"
      "DCL OUT[0], COLOR\n"
      "DCL SAMP[0]\n"
      "DCL SVIEW[0], 2D, SINT\n"
      "DCL TEMP[0..1], LOCAL\n"
      "MOV TEMP[1], IN[0]\n"
      "TEX TEMP[0].xy, TEMP[1], SAMP[0], 2D\n"
      "MOV OUT[0], TEMP[0]\n"
      "END\n";
   struct vrend_shader_key key = {0};
   vrend_shader_sampler_views_mask_set(key.sampler_views_lower_swizzle_mask, 0);
   key.tex_swizzle[0] = (uint16_t)(PIPE_SWIZZLE_X |
                                   (PIPE_SWIZZLE_Y << 3) |
                                   (PIPE_SWIZZLE_0 << 6) |
                                   (PIPE_SWIZZLE_1 << 9));
   char glsl[32768];
   char val_line[512];

   if (!translate_shader(tgsi, &key, glsl, sizeof(glsl)))
      return false;

   bool ok = find_line_containing(glsl, "vec4 val =", val_line, sizeof(val_line)) &&
             strstr(val_line, "intBitsToFloat(texture(") != NULL &&
             strstr(glsl, "intBitsToFloat(val") == NULL;
   if (!ok) {
      fprintf(stderr, "FAIL: swizzled SINT sampler\n%s\n", glsl);
      return false;
   }
   puts("PASS: swizzle-lowered SINT TEX applies intBitsToFloat to texture() rather than val");
   return true;
}

int main(void)
{
   bool ok = true;
   ok &= test_non_swizzled_scalar_writemask();
   ok &= test_swizzled_scalar_writemask();
   ok &= test_swizzled_sint_sampler();
   return ok ? 0 : 1;
}
