#!/usr/bin/env python3
"""Pins, cross-layer contracts, and syntax/bounds verification for VirGL VideoToolbox."""

from __future__ import annotations

import hashlib
import os
from pathlib import Path
import re
import shlex
import shutil
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[2]
PATCHES = ROOT / "macos/patches"
QEMU_VIDEO_PATCH = PATCHES / "qemu-virgl-video.patch"
VIRGL_VT_PATCH = PATCHES / "virgl-videotoolbox.patch"
VIRGL_VT_ASYNC_PATCH = PATCHES / "virgl-videotoolbox-async-decode.patch"
VIRGL_TEX_SWIZZLE_PATCH = PATCHES / "virgl-tex-swizzle-writemask.patch"
VIRGL_2D_VIEW_PATCH = PATCHES / "virgl-2d-view-array-sampler.patch"
BUILDER = ROOT / "macos/build-qemu-gpu-runtime.sh"
PREPARER = ROOT / "macos/prepare-qemu-gpu-runtime.sh"
REGRESSIONS = ROOT / "macos/Tests/virgl/run-regressions.py"
VT_C_TEST = ROOT / "macos/Tests/virgl/test-videotoolbox-video.c"
TEX_SWIZZLE_C_TEST = ROOT / "macos/Tests/virgl/test-tex-swizzle-writemask.c"
TWO_D_VIEW_C_TEST = ROOT / "macos/Tests/virgl/test-2d-view-array-sampler.c"

FRAMEWORKS = ("VideoToolbox", "CoreMedia", "CoreVideo", "IOSurface", "OpenGL")

BASELINE_P_VIDEO_ENUMS = """#ifndef PIPE_VIDEO_ENUMS_H
#define PIPE_VIDEO_ENUMS_H

#ifdef __cplusplus
extern "C" {
#endif

enum pipe_video_profile
{
   PIPE_VIDEO_PROFILE_UNKNOWN,
   PIPE_VIDEO_PROFILE_MPEG1,
   PIPE_VIDEO_PROFILE_MPEG2_SIMPLE,
   PIPE_VIDEO_PROFILE_MPEG2_MAIN,
   PIPE_VIDEO_PROFILE_MPEG4_SIMPLE,
   PIPE_VIDEO_PROFILE_MPEG4_ADVANCED_SIMPLE,
   PIPE_VIDEO_PROFILE_VC1_SIMPLE,
   PIPE_VIDEO_PROFILE_VC1_MAIN,
   PIPE_VIDEO_PROFILE_VC1_ADVANCED,
   PIPE_VIDEO_PROFILE_MPEG4_AVC_BASELINE,
   PIPE_VIDEO_PROFILE_MPEG4_AVC_CONSTRAINED_BASELINE,
   PIPE_VIDEO_PROFILE_MPEG4_AVC_MAIN,
   PIPE_VIDEO_PROFILE_MPEG4_AVC_EXTENDED,
   PIPE_VIDEO_PROFILE_MPEG4_AVC_HIGH,
   PIPE_VIDEO_PROFILE_MPEG4_AVC_HIGH10,
   PIPE_VIDEO_PROFILE_MPEG4_AVC_HIGH422,
   PIPE_VIDEO_PROFILE_MPEG4_AVC_HIGH444,
   PIPE_VIDEO_PROFILE_HEVC_MAIN,
   PIPE_VIDEO_PROFILE_HEVC_MAIN_10,
   PIPE_VIDEO_PROFILE_HEVC_MAIN_STILL,
   PIPE_VIDEO_PROFILE_HEVC_MAIN_12,
   PIPE_VIDEO_PROFILE_HEVC_MAIN_444,
   PIPE_VIDEO_PROFILE_JPEG_BASELINE,
   PIPE_VIDEO_PROFILE_VP9_PROFILE0,
   PIPE_VIDEO_PROFILE_VP9_PROFILE2,
   PIPE_VIDEO_PROFILE_AV1_MAIN,
   PIPE_VIDEO_PROFILE_MAX
};

enum pipe_video_entrypoint
{
   PIPE_VIDEO_ENTRYPOINT_UNKNOWN,
   PIPE_VIDEO_ENTRYPOINT_BITSTREAM,
   PIPE_VIDEO_ENTRYPOINT_IDCT,
   PIPE_VIDEO_ENTRYPOINT_MC,
   PIPE_VIDEO_ENTRYPOINT_ENCODE
};

#if defined(__cplusplus)
}
#endif

#endif
"""

VIRGL_VIDEO_HW_STUB = """#ifndef VIRGL_VIDEO_HW_H
#define VIRGL_VIDEO_HW_H

#include <stdint.h>

struct virgl_base_picture_desc {
    uint16_t profile;
    uint8_t entry_point;
    uint8_t protected_playback;
    uint8_t decrypt_key[256];
    uint32_t key_size;
};

struct virgl_h264_sps {
    uint8_t  level_idc;
    uint8_t  chroma_format_idc;
    uint8_t  separate_colour_plane_flag;
    uint8_t  bit_depth_luma_minus8;
    uint8_t  bit_depth_chroma_minus8;
    uint8_t  seq_scaling_matrix_present_flag;
    uint8_t  ScalingList4x4[6][16];
    uint8_t  ScalingList8x8[6][64];
    uint8_t  log2_max_frame_num_minus4;
    uint8_t  pic_order_cnt_type;
    uint8_t  log2_max_pic_order_cnt_lsb_minus4;
    uint8_t  delta_pic_order_always_zero_flag;
    int32_t  offset_for_non_ref_pic;
    int32_t  offset_for_top_to_bottom_field;
    int32_t  offset_for_ref_frame[256];
    uint8_t  num_ref_frames_in_pic_order_cnt_cycle;
    uint8_t  max_num_ref_frames;
    uint8_t  frame_mbs_only_flag;
    uint8_t  mb_adaptive_frame_field_flag;
    uint8_t  direct_8x8_inference_flag;
    uint8_t  MinLumaBiPredSize8x8;
    uint8_t  reserved[2];
};

struct virgl_h264_pps {
    struct virgl_h264_sps sps;
    uint8_t  entropy_coding_mode_flag;
    uint8_t  bottom_field_pic_order_in_frame_present_flag;
    uint8_t  num_slice_groups_minus1;
    uint8_t  slice_group_map_type;
    uint8_t  slice_group_change_rate_minus1;
    uint8_t  num_ref_idx_l0_default_active_minus1;
    uint8_t  num_ref_idx_l1_default_active_minus1;
    uint8_t  weighted_pred_flag;
    uint8_t  weighted_bipred_idc;
    int8_t   pic_init_qp_minus26;
    int8_t   pic_init_qs_minus26;
    int8_t   chroma_qp_index_offset;
    uint8_t  deblocking_filter_control_present_flag;
    uint8_t  constrained_intra_pred_flag;
    uint8_t  redundant_pic_cnt_present_flag;
    uint8_t  transform_8x8_mode_flag;
    uint8_t  ScalingList4x4[6][16];
    uint8_t  ScalingList8x8[6][64];
    int8_t   second_chroma_qp_index_offset;
    uint8_t  reserved[3];
};

struct virgl_h264_picture_desc {
    struct virgl_base_picture_desc base;
    struct virgl_h264_pps pps;
    uint32_t frame_num;
    uint8_t  field_pic_flag;
    uint8_t  bottom_field_flag;
    uint8_t  num_ref_idx_l0_active_minus1;
    uint8_t  num_ref_idx_l1_active_minus1;
    uint32_t slice_count;
    int32_t  field_order_cnt[2];
    uint8_t  is_long_term[16];
    uint8_t  top_is_reference[16];
    uint8_t  bottom_is_reference[16];
    uint32_t field_order_cnt_list[16][2];
    uint32_t frame_num_list[16];
    uint32_t buffer_id[16];
    uint8_t  is_reference;
    uint8_t  num_ref_frames;
    uint8_t  reserved[2];
};

struct virgl_h265_sps {
    uint32_t pic_width_in_luma_samples;
    uint32_t pic_height_in_luma_samples;
    uint8_t  chroma_format_idc;
    uint8_t  separate_colour_plane_flag;
    uint8_t  bit_depth_luma_minus8;
    uint8_t  bit_depth_chroma_minus8;
    uint8_t  log2_max_pic_order_cnt_lsb_minus4;
    uint8_t  sps_max_dec_pic_buffering_minus1;
    uint8_t  log2_min_luma_coding_block_size_minus3;
    uint8_t  log2_diff_max_min_luma_coding_block_size;
    uint8_t  log2_min_transform_block_size_minus2;
    uint8_t  log2_diff_max_min_transform_block_size;
    uint8_t  max_transform_hierarchy_depth_inter;
    uint8_t  max_transform_hierarchy_depth_intra;
    uint8_t  ScalingList4x4[6][16];
    uint8_t  ScalingList8x8[6][64];
    uint8_t  ScalingList16x16[6][64];
    uint8_t  ScalingList32x32[2][64];
    uint8_t  ScalingListDCCoeff16x16[6];
    uint8_t  ScalingListDCCoeff32x32[2];
    uint8_t  scaling_list_enabled_flag;
    uint8_t  amp_enabled_flag;
    uint8_t  sample_adaptive_offset_enabled_flag;
    uint8_t  pcm_enabled_flag;
    uint8_t  pcm_sample_bit_depth_luma_minus1;
    uint8_t  pcm_sample_bit_depth_chroma_minus1;
    uint8_t  log2_min_pcm_luma_coding_block_size_minus3;
    uint8_t  log2_diff_max_min_pcm_luma_coding_block_size;
    uint8_t  pcm_loop_filter_disabled_flag;
    uint8_t  num_short_term_ref_pic_sets;
    uint8_t  long_term_ref_pics_present_flag;
    uint8_t  num_long_term_ref_pics_sps;
    uint8_t  sps_temporal_mvp_enabled_flag;
    uint8_t  strong_intra_smoothing_enabled_flag;
    uint8_t  reserved[2];
};

struct virgl_h265_pps {
    struct virgl_h265_sps sps;
    uint8_t  dependent_slice_segments_enabled_flag;
    uint8_t  output_flag_present_flag;
    uint8_t  num_extra_slice_header_bits;
    uint8_t  sign_data_hiding_enabled_flag;
    uint8_t  cabac_init_present_flag;
    uint8_t  num_ref_idx_l0_default_active_minus1;
    uint8_t  num_ref_idx_l1_default_active_minus1;
    int8_t   init_qp_minus26;
    uint8_t  constrained_intra_pred_flag;
    uint8_t  transform_skip_enabled_flag;
    uint8_t  cu_qp_delta_enabled_flag;
    uint8_t  diff_cu_qp_delta_depth;
    int8_t   pps_cb_qp_offset;
    int8_t   pps_cr_qp_offset;
    uint8_t  pps_slice_chroma_qp_offsets_present_flag;
    uint8_t  weighted_pred_flag;
    uint8_t  weighted_bipred_flag;
    uint8_t  transquant_bypass_enabled_flag;
    uint8_t  tiles_enabled_flag;
    uint8_t  entropy_coding_sync_enabled_flag;
    uint16_t column_width_minus1[20];
    uint16_t row_height_minus1[22];
    uint8_t  num_tile_columns_minus1;
    uint8_t  num_tile_rows_minus1;
    uint8_t  uniform_spacing_flag;
    uint8_t  loop_filter_across_tiles_enabled_flag;
    uint8_t  pps_loop_filter_across_slices_enabled_flag;
    uint8_t  deblocking_filter_control_present_flag;
    uint8_t  deblocking_filter_override_enabled_flag;
    uint8_t  pps_deblocking_filter_disabled_flag;
    int8_t   pps_beta_offset_div2;
    int8_t   pps_tc_offset_div2;
    uint8_t  lists_modification_present_flag;
    uint8_t  log2_parallel_merge_level_minus2;
    uint16_t st_rps_bits;
    uint8_t  slice_segment_header_extension_present_flag;
    uint8_t  reserved;
};

struct virgl_h265_picture_desc {
    struct virgl_base_picture_desc base;
    struct virgl_h265_pps pps;
    int32_t  CurrPicOrderCntVal;
    uint32_t ref[16];
    int32_t  PicOrderCntVal[16];
    uint32_t NumPocTotalCurr;
    uint32_t NumDeltaPocsOfRefRpsIdx;
    uint32_t NumShortTermPictureSliceHeaderBits;
    uint32_t NumLongTermPictureSliceHeaderBits;
    uint8_t  IsLongTerm[16];
    uint8_t  IDRPicFlag;
    uint8_t  RAPPicFlag;
    uint8_t  CurrRpsIdx;
    uint8_t  NumPocStCurrBefore;
    uint8_t  NumPocStCurrAfter;
    uint8_t  NumPocLtCurr;
    uint8_t  UseRefPicList;
    uint8_t  UseStRpsBits;
    uint8_t  RefPicSetStCurrBefore[8];
    uint8_t  RefPicSetStCurrAfter[8];
    uint8_t  RefPicSetLtCurr[8];
    uint8_t  RefPicList[2][15];
    uint8_t  reserved[2];
};

struct virgl_av1_picture_desc {
    struct virgl_base_picture_desc base;
    uint32_t ref[16];
    uint32_t film_grain_target;
    struct {
        uint8_t profile;
        uint8_t order_hint_bits_minus_1;
        uint8_t bit_depth_idx;
        struct {
            uint32_t use_128x128_superblock:1;
            uint32_t enable_filter_intra:1;
            uint32_t enable_intra_edge_filter:1;
            uint32_t enable_interintra_compound:1;
            uint32_t enable_masked_compound:1;
            uint32_t enable_dual_filter:1;
            uint32_t enable_order_hint:1;
            uint32_t enable_jnt_comp:1;
            uint32_t enable_cdef:1;
            uint32_t mono_chrome:1;
            uint32_t ref_frame_mvs:1;
            uint32_t film_grain_params_present:1;
        } seq_info_fields;
        uint32_t current_frame_id;
        uint16_t frame_width;
        uint16_t frame_height;
        uint16_t max_width;
        uint16_t max_height;
        uint8_t ref_frame_idx[7];
        uint8_t primary_ref_frame;
        uint8_t order_hint;
        struct {
            struct {
                uint32_t enabled:1;
                uint32_t update_map:1;
                uint32_t update_data:1;
                uint32_t temporal_update:1;
            } segment_info_fields;
            int16_t feature_data[8][8];
            uint8_t feature_mask[8];
        } seg_info;
        struct {
            struct {
                uint32_t apply_grain:1;
                uint32_t chroma_scaling_from_luma:1;
                uint32_t grain_scaling_minus_8:2;
                uint32_t ar_coeff_lag:2;
                uint32_t ar_coeff_shift_minus_6:2;
                uint32_t grain_scale_shift:2;
                uint32_t overlap_flag:1;
                uint32_t clip_to_restricted_range:1;
            } film_grain_info_fields;
            uint16_t grain_seed;
            uint8_t num_y_points;
            uint8_t point_y_value[14];
            uint8_t point_y_scaling[14];
            uint8_t num_cb_points;
            uint8_t point_cb_value[10];
            uint8_t point_cb_scaling[10];
            uint8_t num_cr_points;
            uint8_t point_cr_value[10];
            uint8_t point_cr_scaling[10];
            int8_t ar_coeffs_y[24];
            int8_t ar_coeffs_cb[25];
            int8_t ar_coeffs_cr[25];
            uint8_t cb_mult;
            uint8_t cb_luma_mult;
            uint16_t cb_offset;
            uint8_t cr_mult;
            uint8_t cr_luma_mult;
            uint16_t cr_offset;
        } film_grain_info;
        uint8_t tile_cols;
        uint8_t tile_rows;
        uint32_t tile_col_start_sb[65];
        uint32_t tile_row_start_sb[65];
        uint16_t width_in_sbs[64];
        uint16_t height_in_sbs[64];
        uint16_t context_update_tile_id;
        struct {
            uint32_t frame_type:2;
            uint32_t show_frame:1;
            uint32_t showable_frame:1;
            uint32_t error_resilient_mode:1;
            uint32_t disable_cdf_update:1;
            uint32_t allow_screen_content_tools:1;
            uint32_t force_integer_mv:1;
            uint32_t allow_intrabc:1;
            uint32_t use_superres:1;
            uint32_t allow_high_precision_mv:1;
            uint32_t is_motion_mode_switchable:1;
            uint32_t use_ref_frame_mvs:1;
            uint32_t disable_frame_end_update_cdf:1;
            uint32_t uniform_tile_spacing_flag:1;
            uint32_t allow_warped_motion:1;
            uint32_t large_scale_tile:1;
        } pic_info_fields;
        uint8_t superres_scale_denominator;
        uint8_t interp_filter;
        uint8_t filter_level[2];
        uint8_t filter_level_u;
        uint8_t filter_level_v;
        struct {
            uint8_t sharpness_level:3;
            uint8_t mode_ref_delta_enabled:1;
            uint8_t mode_ref_delta_update:1;
        } loop_filter_info_fields;
        int8_t ref_deltas[8];
        int8_t mode_deltas[2];
        uint8_t base_qindex;
        int8_t y_dc_delta_q;
        int8_t u_dc_delta_q;
        int8_t u_ac_delta_q;
        int8_t v_dc_delta_q;
        int8_t v_ac_delta_q;
        struct {
            uint16_t using_qmatrix:1;
            uint16_t qm_y:4;
            uint16_t qm_u:4;
            uint16_t qm_v:4;
        } qmatrix_fields;
        struct {
            uint32_t delta_q_present_flag:1;
            uint32_t log2_delta_q_res:2;
            uint32_t delta_lf_present_flag:1;
            uint32_t log2_delta_lf_res:2;
            uint32_t delta_lf_multi:1;
            uint32_t tx_mode:2;
            uint32_t reference_select:1;
            uint32_t reduced_tx_set_used:1;
            uint32_t skip_mode_present:1;
        } mode_control_fields;
        uint8_t cdef_damping_minus_3;
        uint8_t cdef_bits;
        uint8_t cdef_y_strengths[8];
        uint8_t cdef_uv_strengths[8];
        struct {
            uint16_t yframe_restoration_type:2;
            uint16_t cbframe_restoration_type:2;
            uint16_t crframe_restoration_type:2;
            uint16_t lr_unit_shift:2;
            uint16_t lr_uv_shift:1;
        } loop_restoration_fields;
        uint16_t lr_unit_size[3];
        struct {
            uint32_t wmtype;
            uint8_t invalid;
            int32_t wmmat[8];
        } wm[7];
        uint32_t refresh_frame_flags;
        uint8_t matrix_coefficients;
    } picture_parameter;
    struct {
        uint32_t slice_data_size[256];
        uint32_t slice_data_offset[256];
        uint16_t slice_data_row[256];
        uint16_t slice_data_col[256];
        uint8_t slice_data_anchor_frame_idx[256];
        uint16_t slice_count;
    } slice_parameter;
};

#endif
"""


def patch_section(patch_text: str, relative_path: str) -> str:
    marker = f"diff --git a/{relative_path} b/{relative_path}\n"
    section = patch_text.split(marker, 1)[1]
    next_diff = section.find("\ndiff --git ")
    return section if next_diff == -1 else section[: next_diff + 1]


def extract_new_file(patch_text: str, relative_path: str) -> str:
    section = patch_section(patch_text, relative_path)
    lines = []
    in_hunk = False
    for line in section.splitlines():
        if line.startswith("@@ "):
            in_hunk = True
            continue
        if in_hunk and line.startswith("+"):
            lines.append(line[1:])
    return "\n".join(lines) + "\n"


def resolve_c_compiler() -> list[str]:
    configured = os.environ.get("CC")
    if configured:
        parts = shlex.split(configured)
        if parts and shutil.which(parts[0]):
            return parts
    for candidate in ("cc", "clang", "gcc"):
        found = shutil.which(candidate)
        if found:
            return [found]
    raise AssertionError("no C compiler (cc, clang, or gcc) available in PATH")


class VirGLVideoToolboxContractTests(unittest.TestCase):
    def test_builder_pins_applies_and_links_videotoolbox_patches(self) -> None:
        self.assertTrue(QEMU_VIDEO_PATCH.is_file())
        self.assertTrue(VIRGL_VT_PATCH.is_file())
        self.assertTrue(VIRGL_VT_ASYNC_PATCH.is_file())
        builder = BUILDER.read_text(encoding="utf-8")

        for variable, patch_file, target_dir in (
            ("virgl_video_patch", QEMU_VIDEO_PATCH, "$source_dir"),
            ("virgl_videotoolbox_patch", VIRGL_VT_PATCH, "$virgl_source"),
            ("virgl_videotoolbox_async_decode_patch", VIRGL_VT_ASYNC_PATCH, "$virgl_source"),
        ):
            self.assertIn(f'{variable}="$native_dir/patches/{patch_file.name}"', builder)
            pinned = re.search(rf"^{variable}_sha256=([a-f0-9]{{64}})$", builder, re.M)
            self.assertIsNotNone(pinned, variable)
            self.assertEqual(hashlib.sha256(patch_file.read_bytes()).hexdigest(), pinned.group(1), patch_file.name)
            self.assertIn(f'"${variable}" "${variable}_sha256"', builder)
            self.assertIn(f'patch -d "{target_dir}" -p1 -f -i "${variable}"', builder)

        qemu_applied = re.findall(r'^patch -d "\$source_dir" -p1 -f -i "\$(\w+)"$', builder, re.M)
        self.assertLess(qemu_applied.index("fence_poll_patch"), qemu_applied.index("virgl_video_patch"))
        self.assertLess(qemu_applied.index("virgl_video_patch"), qemu_applied.index("notch_patch"))

        virgl_applied = re.findall(r'^patch -d "\$virgl_source" -p1 -f -i "\$(\w+)"$', builder, re.M)
        self.assertLess(
            virgl_applied.index("virgl_core_profile_bit_patch"),
            virgl_applied.index("virgl_videotoolbox_patch"),
        )
        self.assertLess(
            virgl_applied.index("virgl_videotoolbox_patch"),
            virgl_applied.index("virgl_videotoolbox_async_decode_patch"),
        )
        self.assertLess(
            virgl_applied.index("virgl_videotoolbox_async_decode_patch"),
            virgl_applied.index("virgl_tex_swizzle_writemask_patch"),
        )

        self.assertIn("-Dvideo=true", builder)
        self.assertNotIn("-Dvideo=false", builder)

        for runner in (
            '"$virgl_tap/tests/run-driver-regressions.py"',
            '"$native_dir/Tests/virgl/run-regressions.py"',
        ):
            start = builder.index(runner)
            end = builder.index('"-Wl,-rpath,$angle_root/lib"', start)
            invocation = builder[start:end]
            for framework in FRAMEWORKS:
                self.assertIn(f"-framework {framework}", invocation, f"{runner} missing {framework}")

    def test_virgl_regressions_runner_executes_videotoolbox_test(self) -> None:
        self.assertTrue(VT_C_TEST.is_file())
        regressions = REGRESSIONS.read_text(encoding="utf-8")
        self.assertIn('run_test("test-videotoolbox-video", "vrend_renderer.c")', regressions)

    def test_async_decode_patch_offloads_vt_and_guards_fences_and_draws(self) -> None:
        async_added = "\n".join(
            line[1:]
            for line in VIRGL_VT_ASYNC_PATCH.read_text(encoding="utf-8").splitlines()
            if line.startswith("+") and not line.startswith("+++")
        )
        self.assertIn("struct vt_dec_runner", async_added)
        self.assertIn("vt_teardown_runner_fn", async_added)
        self.assertIn("VT_DEC_MAX_TOTAL_QUEUED", async_added)
        self.assertIn("vt_retiring_seq", async_added)
        self.assertIn("kVTDecompressionPropertyKey_RealTime", async_added)
        self.assertIn("dispatch_async_f(runner->queue, job, vt_decode_worker_fn);", async_added)
        self.assertIn("pthread_cond_timedwait_relative_np", async_added)
        self.assertIn("struct virgl_video_dma_buf local_dmabuf;", async_added)
        self.assertIn("glColorMaski(0,", async_added)
        self.assertIn("vrend_video_finish_buffer_and_planes(", async_added)
        self.assertIn("vrend_video_decode_plane_res(", async_added)
        self.assertIn("vrend_video_decode_poll();", async_added)
        self.assertIn("vrend_video_decode_done(fence->video_dec_seq)", async_added)
        self.assertIn("vrend_video_uploads_done(fence->video_dec_seq)", async_added)
        self.assertIn("vrend_video_record_upload_sync(", async_added)
        self.assertIn("vrend_video_sync_signaled(", async_added)
        self.assertIn("glWaitSync(entry->sync, 0, GL_TIMEOUT_IGNORED);", async_added)
        self.assertIn("video_upload_seq", async_added)
        self.assertIn("vrend_video_finish_pending(", async_added)
        self.assertIn("TRYOMARCHY_VIDEO_DECODE_SYNC", async_added)
        self.assertIn("vt_submit_async_decode(", async_added)
        self.assertIn("job->decode_flags", async_added)
        self.assertIn("job->expect_frame", async_added)
        self.assertIn("job->output_canceled", async_added)
        self.assertIn("runner->is_av1", async_added)
        self.assertIn("av1_fg_handle", async_added)
        # Ensure original guest fences are preserved, render condition is balanced, and no async-flag guessing exists.
        self.assertEqual(async_added.count("vrend_video_pause_render_condition(true);"), 2)
        self.assertEqual(async_added.count("vrend_video_pause_render_condition(false);"), 2)
        self.assertNotIn("glDeleteSync(fence->glsyncobj)", async_added)
        self.assertNotIn("kVTDecodeInfo_Asynchronous", async_added)

    def test_async_decode_patch_applies_cleanly_to_videotoolbox_vt_source(self) -> None:
        vt_patch = VIRGL_VT_PATCH.read_text(encoding="utf-8")
        async_patch = VIRGL_VT_ASYNC_PATCH.read_text(encoding="utf-8")
        vt_c = extract_new_file(vt_patch, "src/vrend/virgl_video_vt.c")
        vt_async_diff = patch_section(async_patch, "src/vrend/virgl_video_vt.c")

        with tempfile.TemporaryDirectory() as directory:
            work = Path(directory)
            target = work / "src/vrend/virgl_video_vt.c"
            target.parent.mkdir(parents=True)
            target.write_text(vt_c, encoding="utf-8")
            patch_file = work / "vt-async.patch"
            patch_file.write_text(vt_async_diff, encoding="utf-8")
            result = subprocess.run(
                ["patch", "-d", str(work), "-p1", "-f", "-i", str(patch_file)],
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertNotIn("fuzz", (result.stdout + result.stderr).lower())
            patched = target.read_text(encoding="utf-8")
            self.assertNotIn("->dec_session", patched)
            self.assertNotIn("dec_frame_ctx", patched)
            self.assertIn("vt_submit_async_decode(codec, output_target, sample_buf, decode_flags,", patched)

    def test_builder_pins_applies_and_tests_2d_view_array_sampler_patch(self) -> None:
        self.assertTrue(VIRGL_2D_VIEW_PATCH.is_file())
        self.assertTrue(TWO_D_VIEW_C_TEST.is_file())
        builder = BUILDER.read_text(encoding="utf-8")

        variable = "virgl_2d_view_array_sampler_patch"
        self.assertIn(f'{variable}="$native_dir/patches/{VIRGL_2D_VIEW_PATCH.name}"', builder)
        pinned = re.search(rf"^{variable}_sha256=([a-f0-9]{{64}})$", builder, re.M)
        self.assertIsNotNone(pinned, variable)
        self.assertEqual(
            hashlib.sha256(VIRGL_2D_VIEW_PATCH.read_bytes()).hexdigest(),
            pinned.group(1),
            VIRGL_2D_VIEW_PATCH.name,
        )
        self.assertIn(f'"${variable}" "${variable}_sha256"', builder)

        virgl_applied = re.findall(r'^patch -d "\$virgl_source" -p1 -f -i "\$(\w+)"$', builder, re.M)
        self.assertLess(
            virgl_applied.index("virgl_tex_swizzle_writemask_patch"),
            virgl_applied.index(variable),
        )

        regressions = REGRESSIONS.read_text(encoding="utf-8")
        self.assertIn('run_test("test-2d-view-array-sampler", "vrend_shader.c")', regressions)

    def test_builder_pins_applies_and_tests_tex_swizzle_writemask_patch(self) -> None:
        self.assertTrue(VIRGL_TEX_SWIZZLE_PATCH.is_file())
        self.assertTrue(TEX_SWIZZLE_C_TEST.is_file())
        builder = BUILDER.read_text(encoding="utf-8")

        variable = "virgl_tex_swizzle_writemask_patch"
        self.assertIn(f'{variable}="$native_dir/patches/{VIRGL_TEX_SWIZZLE_PATCH.name}"', builder)
        pinned = re.search(rf"^{variable}_sha256=([a-f0-9]{{64}})$", builder, re.M)
        self.assertIsNotNone(pinned, variable)
        self.assertEqual(
            hashlib.sha256(VIRGL_TEX_SWIZZLE_PATCH.read_bytes()).hexdigest(),
            pinned.group(1),
            VIRGL_TEX_SWIZZLE_PATCH.name,
        )
        self.assertIn(f'"${variable}" "${variable}_sha256"', builder)
        self.assertIn(f'patch -d "$virgl_source" -p1 -f -i "${variable}"', builder)

        virgl_applied = re.findall(r'^patch -d "\$virgl_source" -p1 -f -i "\$(\w+)"$', builder, re.M)
        self.assertLess(
            virgl_applied.index("virgl_videotoolbox_patch"),
            virgl_applied.index(variable),
        )

        regressions = REGRESSIONS.read_text(encoding="utf-8")
        self.assertIn('run_test("test-tex-swizzle-writemask", "vrend_shader.c")', regressions)

    def test_qemu_patch_and_runtime_scripts_share_opt_in_contract(self) -> None:
        patch_text = QEMU_VIDEO_PATCH.read_text(encoding="utf-8")
        added = "\n".join(
            line[1:]
            for line in patch_text.splitlines()
            if line.startswith("+") and not line.startswith("+++")
        )
        self.assertIn(
            'DEFINE_PROP_BIT("video", VirtIOGPU, parent_obj.conf.flags,\n'
            "                    VIRTIO_GPU_FLAG_VIDEO_ENABLED, false),",
            added,
        )
        self.assertIn("#define VIRGL_RENDERER_UNSTABLE_APIS", added)
        self.assertIn("flags |= VIRGL_RENDERER_USE_VIDEO;", added)
        self.assertIn("virgl video acceleration", added)

        preparer = PREPARER.read_text(encoding="utf-8")
        self.assertIn('"$qemu" -device virtio-gpu-gl-pci,help', preparer)
        self.assertIn("'video=<bool>'", preparer)
        self.assertIn("'virgl video acceleration'", preparer)
        self.assertIn("VideoToolbox.framework", preparer)

    def test_videotoolbox_patch_includes_av1_decode_support(self) -> None:
        patch_text = VIRGL_VT_PATCH.read_text(encoding="utf-8")
        self.assertIn("virgl_video_vt_syntax_av1.c", patch_text)
        self.assertIn("kCMVideoCodecType_AV1", patch_text)
        self.assertIn("PIPE_VIDEO_PROFILE_AV1_MAIN", patch_text)

    def test_extracted_syntax_and_bounds_pass_live_c_verification(self) -> None:
        patch_text = VIRGL_VT_PATCH.read_text(encoding="utf-8")
        enums_diff = patch_section(patch_text, "src/gallium/include/pipe/p_video_enums.h")
        syntax_h = extract_new_file(patch_text, "src/vrend/virgl_video_vt_syntax.h")
        syntax_c = extract_new_file(patch_text, "src/vrend/virgl_video_vt_syntax.c")
        syntax_av1_h = extract_new_file(patch_text, "src/vrend/virgl_video_vt_syntax_av1.h")
        syntax_av1_c = extract_new_file(patch_text, "src/vrend/virgl_video_vt_syntax_av1.c")

        with tempfile.TemporaryDirectory() as directory:
            work = Path(directory)
            (work / "pipe").mkdir()
            (work / "vrend").mkdir()

            p_video_enums = work / "pipe/p_video_enums.h"
            p_video_enums.write_text(BASELINE_P_VIDEO_ENUMS, encoding="utf-8")
            enums_patch = work / "enums.patch"
            enums_patch.write_text(enums_diff, encoding="utf-8")
            subprocess.run(
                ["patch", "-p5", "-f", "-s", str(p_video_enums), "-i", str(enums_patch)],
                check=True,
            )

            (work / "pipe/p_video_state.h").write_text(
                "#ifndef PIPE_VIDEO_STATE_H\n#define PIPE_VIDEO_STATE_H\n#endif\n",
                encoding="utf-8",
            )
            (work / "virgl_video_hw.h").write_text(VIRGL_VIDEO_HW_STUB, encoding="utf-8")
            (work / "vrend/virgl_video_vt_syntax.h").write_text(syntax_h, encoding="utf-8")
            (work / "vrend/virgl_video_vt_syntax.c").write_text(syntax_c, encoding="utf-8")
            (work / "vrend/virgl_video_vt_syntax_av1.h").write_text(syntax_av1_h, encoding="utf-8")
            (work / "vrend/virgl_video_vt_syntax_av1.c").write_text(syntax_av1_c, encoding="utf-8")

            binary = work / "test-vt-syntax"
            compiler = resolve_c_compiler()
            subprocess.run(
                [
                    *compiler,
                    "-std=c11",
                    "-DVT_SYNTAX_TEST_ONLY",
                    "-Wall",
                    "-Wextra",
                    "-Werror",
                    "-Werror=pedantic",
                    "-Werror=missing-prototypes",
                    f"-I{work}",
                    f"-I{work / 'vrend'}",
                    str(work / "vrend/virgl_video_vt_syntax.c"),
                    str(work / "vrend/virgl_video_vt_syntax_av1.c"),
                    str(VT_C_TEST),
                    "-o",
                    str(binary),
                ],
                check=True,
            )
            result = subprocess.run([str(binary)], capture_output=True, text=True, check=True)
            for expected in (
                "PASS: pipe_video_profile and pipe_video_entrypoint match Mesa 26.3.1 wire values",
                "PASS: RBSP->EBSP 0x000003 emulation prevention and EBSP Exp-Golomb reader roundtrip",
                "PASS: H.264 SPS/PPS synthesis",
                "PASS: HEVC VPS/SPS/PPS synthesis",
                "PASS: HEVC inter-RPS reconstruction",
                "PASS: Annex-B <-> AVCC converters and untrusted-guest dimension/length validators",
                "PASS: AV1 syntax, av1C, DPB, temporal unit synthesis, and untrusted-guest validation",
            ):
                self.assertIn(expected, result.stdout)


if __name__ == "__main__":
    unittest.main()
