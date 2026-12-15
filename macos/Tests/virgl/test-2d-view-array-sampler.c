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
   for (int i = 0; i < output.num_strings; i++)
      strncat(out, output.strings[i].buf, out_size - strlen(out) - 1);
   strarray_free(&output, true);
   return true;
}

static const char *compositor_yuv_tgsi =
   "FRAG\n"
   "DCL IN[0], GENERIC[1], LINEAR\n"
   "DCL OUT[0], COLOR\n"
   "DCL SAMP[0]\n"
   "DCL SAMP[1]\n"
   "DCL SAMP[2]\n"
   "DCL SVIEW[0], 2D_ARRAY, FLOAT\n"
   "DCL SVIEW[1], 2D_ARRAY, FLOAT\n"
   "DCL SVIEW[2], 2D_ARRAY, FLOAT\n"
   "DCL TEMP[0], LOCAL\n"
   "TEX TEMP[0].x, IN[0], SAMP[0], 2D_ARRAY\n"
   "TEX TEMP[0].y, IN[0], SAMP[1], 2D_ARRAY\n"
   "TEX TEMP[0].z, IN[0], SAMP[2], 2D_ARRAY\n"
   "MOV OUT[0], TEMP[0]\n"
   "END\n";

static bool test_2d_views_use_2d_samplers(void)
{
   struct vrend_shader_key key = {0};
   char glsl[32768];

   for (int i = 0; i < 3; i++)
      vrend_shader_sampler_views_mask_set(key.sampler_views_2d_mask, i);

   if (!translate_shader(compositor_yuv_tgsi, &key, glsl, sizeof(glsl)))
      return false;

   bool ok = strstr(glsl, " sampler2D fssamp0;") != NULL &&
             strstr(glsl, " sampler2D fssamp2;") != NULL &&
             strstr(glsl, "sampler2DArray") == NULL &&
             strstr(glsl, "texture(fssamp0, (vso_g1).xy)") != NULL &&
             strstr(glsl, "texture(fssamp2, (vso_g1).xy)") != NULL;
   if (!ok) {
      fprintf(stderr, "FAIL: 2D views behind 2D_ARRAY TEX\n%s\n", glsl);
      return false;
   }
   puts("PASS: 2D views behind 2D_ARRAY TEX are declared sampler2D and sampled with .xy");
   return true;
}

static bool test_array_views_keep_array_samplers(void)
{
   struct vrend_shader_key key = {0};
   char glsl[32768];

   if (!translate_shader(compositor_yuv_tgsi, &key, glsl, sizeof(glsl)))
      return false;

   bool ok = strstr(glsl, " sampler2DArray fssamp0;") != NULL &&
             strstr(glsl, " sampler2D fssamp0;") == NULL &&
             strstr(glsl, "texture(fssamp0, (vso_g1).xyz)") != NULL;
   if (!ok) {
      fprintf(stderr, "FAIL: array views behind 2D_ARRAY TEX\n%s\n", glsl);
      return false;
   }
   puts("PASS: array views keep sampler2DArray and the layer coordinate");
   return true;
}

static bool test_only_marked_views_are_retargeted(void)
{
   struct vrend_shader_key key = {0};
   char glsl[32768];

   vrend_shader_sampler_views_mask_set(key.sampler_views_2d_mask, 1);

   if (!translate_shader(compositor_yuv_tgsi, &key, glsl, sizeof(glsl)))
      return false;

   bool ok = strstr(glsl, " sampler2DArray fssamp0;") != NULL &&
             strstr(glsl, " sampler2D fssamp1;") != NULL &&
             strstr(glsl, " sampler2DArray fssamp2;") != NULL;
   if (!ok) {
      fprintf(stderr, "FAIL: mixed 2D and array views\n%s\n", glsl);
      return false;
   }
   puts("PASS: only slots bound to 2D views are retargeted");
   return true;
}

static bool test_texel_fetch_drops_layer(void)
{
   const char *tgsi =
      "FRAG\n"
      "DCL IN[0], GENERIC[1], LINEAR\n"
      "DCL OUT[0], COLOR\n"
      "DCL SAMP[0]\n"
      "DCL SVIEW[0], 2D_ARRAY, FLOAT\n"
      "DCL TEMP[0..1], LOCAL\n"
      "F2I TEMP[1], IN[0]\n"
      "TXF TEMP[0], TEMP[1], SAMP[0], 2D_ARRAY\n"
      "MOV OUT[0], TEMP[0]\n"
      "END\n";
   struct vrend_shader_key key = {0};
   char glsl[32768];

   vrend_shader_sampler_views_mask_set(key.sampler_views_2d_mask, 0);

   if (!translate_shader(tgsi, &key, glsl, sizeof(glsl)))
      return false;

   bool ok = strstr(glsl, " sampler2D fssamp0;") != NULL &&
             strstr(glsl, "texelFetch(fssamp0, ivec2(") != NULL &&
             strstr(glsl, "int(floatBitsToUint(vec4(temp1)).w)") != NULL;
   if (!ok) {
      fprintf(stderr, "FAIL: TXF on a 2D view\n%s\n", glsl);
      return false;
   }
   puts("PASS: TXF on a 2D view fetches with ivec2 from sampler2D and keeps the LOD");
   return true;
}

static const char *txq_tgsi =
   "FRAG\n"
   "DCL IN[0], GENERIC[1], LINEAR\n"
   "DCL OUT[0], COLOR\n"
   "DCL SAMP[0]\n"
   "DCL SVIEW[0], 2D_ARRAY, FLOAT\n"
   "DCL TEMP[0..1], LOCAL\n"
   "F2I TEMP[1], IN[0]\n"
   "TXQ TEMP[0].xyz, TEMP[1], SAMP[0], 2D_ARRAY\n"
   "TEX TEMP[0].w, IN[0], SAMP[0], 2D_ARRAY\n"
   "MOV OUT[0], TEMP[0]\n"
   "END\n";

static bool test_size_query_reports_one_layer(void)
{
   struct vrend_shader_key key = {0};
   char glsl[32768];

   vrend_shader_sampler_views_mask_set(key.sampler_views_2d_mask, 0);

   if (!translate_shader(txq_tgsi, &key, glsl, sizeof(glsl)))
      return false;

   bool ok = strstr(glsl, " sampler2D fssamp0;") != NULL &&
             strstr(glsl, "sampler2DArray") == NULL &&
             strstr(glsl, "ivec3(textureSize(fssamp0, ") != NULL &&
             strstr(glsl, "), 1)).xyz") != NULL;
   if (!ok) {
      fprintf(stderr, "FAIL: TXQ on a 2D view\n%s\n", glsl);
      return false;
   }
   puts("PASS: TXQ on a 2D view returns width, height and one layer");
   return true;
}

static bool test_size_query_on_array_view_is_unchanged(void)
{
   struct vrend_shader_key key = {0};
   char glsl[32768];

   if (!translate_shader(txq_tgsi, &key, glsl, sizeof(glsl)))
      return false;

   bool ok = strstr(glsl, " sampler2DArray fssamp0;") != NULL &&
             strstr(glsl, "ivec3(") == NULL &&
             strstr(glsl, "(textureSize(fssamp0, ") != NULL;
   if (!ok) {
      fprintf(stderr, "FAIL: TXQ on an array view\n%s\n", glsl);
      return false;
   }
   puts("PASS: TXQ on an array view still queries the array size");
   return true;
}

static bool test_projective_tex_stays_non_projective(void)
{
   const char *tgsi =
      "FRAG\n"
      "DCL IN[0], GENERIC[1], LINEAR\n"
      "DCL OUT[0], COLOR\n"
      "DCL SAMP[0]\n"
      "DCL SVIEW[0], 2D_ARRAY, FLOAT\n"
      "DCL TEMP[0], LOCAL\n"
      "TXP TEMP[0], IN[0], SAMP[0], 2D_ARRAY\n"
      "MOV OUT[0], TEMP[0]\n"
      "END\n";
   struct vrend_shader_key key = {0};
   char glsl[32768];

   vrend_shader_sampler_views_mask_set(key.sampler_views_2d_mask, 0);

   if (!translate_shader(tgsi, &key, glsl, sizeof(glsl)))
      return false;

   bool ok = strstr(glsl, " sampler2D fssamp0;") != NULL &&
             strstr(glsl, "textureProj") == NULL &&
             strstr(glsl, "texture(fssamp0, (vso_g1).xy)") != NULL;
   if (!ok) {
      fprintf(stderr, "FAIL: TXP on a 2D view\n%s\n", glsl);
      return false;
   }
   puts("PASS: TXP on a 2D view samples like 2D_ARRAY TXP, without projection");
   return true;
}

int main(void)
{
   bool ok = true;
   ok &= test_2d_views_use_2d_samplers();
   ok &= test_array_views_keep_array_samplers();
   ok &= test_only_marked_views_are_retargeted();
   ok &= test_texel_fetch_drops_layer();
   ok &= test_size_query_reports_one_layer();
   ok &= test_size_query_on_array_view_is_unchanged();
   ok &= test_projective_tex_stays_non_projective();
   return ok ? 0 : 1;
}
