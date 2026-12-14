#ifndef GL_SILENCE_DEPRECATION
#define GL_SILENCE_DEPRECATION 1
#endif

#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#ifndef VT_SYNTAX_TEST_ONLY
#include "vrend/vrend_renderer.c"
#include "vrend/virgl_video.h"
#endif

#include "vrend/virgl_video_vt_syntax.h"

#if defined(__APPLE__) && !defined(VT_SYNTAX_TEST_ONLY)
#include <IOSurface/IOSurface.h>
#include <VideoToolbox/VideoToolbox.h>
#endif

#define CHECK(cond, msg) do { \
    if (!(cond)) { \
        fprintf(stderr, "FAIL: %s (line %d)\n", (msg), __LINE__); \
        return false; \
    } \
} while (0)

static bool test_mesa_26_3_enum_sync(void)
{
    CHECK(PIPE_VIDEO_PROFILE_VC1_SIMPLE == 4, "VC1_SIMPLE == 4");
    CHECK(PIPE_VIDEO_PROFILE_MPEG4_AVC_CONSTRAINED_BASELINE == 8, "AVC_CONSTRAINED_BASELINE == 8");
    CHECK(PIPE_VIDEO_PROFILE_MPEG4_AVC_MAIN == 9, "AVC_MAIN == 9");
    CHECK(PIPE_VIDEO_PROFILE_MPEG4_AVC_HIGH == 11, "AVC_HIGH == 11");
    CHECK(PIPE_VIDEO_PROFILE_HEVC_MAIN == 15, "HEVC_MAIN == 15");
    CHECK(PIPE_VIDEO_PROFILE_HEVC_MAIN_10 == 16, "HEVC_MAIN_10 == 16");
    CHECK(PIPE_VIDEO_PROFILE_HEVC_MAIN10_444 == 19, "HEVC_MAIN10_444 == 19");
    CHECK(PIPE_VIDEO_PROFILE_HEVC_MAIN_422 == 20, "HEVC_MAIN_422 == 20");
    CHECK(PIPE_VIDEO_PROFILE_HEVC_MAIN10_422 == 21, "HEVC_MAIN10_422 == 21");
    CHECK(PIPE_VIDEO_PROFILE_HEVC_MAIN_444 == 22, "HEVC_MAIN_444 == 22");
    CHECK(PIPE_VIDEO_PROFILE_JPEG_BASELINE == 23, "JPEG_BASELINE == 23");
    CHECK(PIPE_VIDEO_PROFILE_VP9_PROFILE0 == 24, "VP9_PROFILE0 == 24");
    CHECK(PIPE_VIDEO_PROFILE_VP9_PROFILE2 == 25, "VP9_PROFILE2 == 25");
    CHECK(PIPE_VIDEO_PROFILE_AV1_MAIN == 26, "AV1_MAIN == 26");
    CHECK(PIPE_VIDEO_PROFILE_AV1_PROFILE2 == 27, "AV1_PROFILE2 == 27");
    CHECK(PIPE_VIDEO_PROFILE_MAX == 28, "PIPE_VIDEO_PROFILE_MAX == 28");
    CHECK(PIPE_VIDEO_ENTRYPOINT_BITSTREAM == 1, "ENTRYPOINT_BITSTREAM == 1");
    CHECK(PIPE_VIDEO_ENTRYPOINT_ENCODE == 4, "ENTRYPOINT_ENCODE == 4");
    CHECK(PIPE_VIDEO_ENTRYPOINT_PROCESSING == 5, "ENTRYPOINT_PROCESSING == 5");
    CHECK(VT_CHROMA_FORMAT_420 == 2u, "VT_CHROMA_FORMAT_420 == 2");
#ifndef VT_SYNTAX_TEST_ONLY
    CHECK(PIPE_VIDEO_CHROMA_FORMAT_NONE == 0, "CHROMA_FORMAT_NONE == 0");
    CHECK(PIPE_VIDEO_CHROMA_FORMAT_400 == 1, "CHROMA_FORMAT_400 == 1");
    CHECK(PIPE_VIDEO_CHROMA_FORMAT_420 == 2, "CHROMA_FORMAT_420 == 2");
    CHECK(PIPE_VIDEO_CHROMA_FORMAT_422 == 3, "CHROMA_FORMAT_422 == 3");
    CHECK(PIPE_VIDEO_CHROMA_FORMAT_440 == 4, "CHROMA_FORMAT_440 == 4");
    CHECK(PIPE_VIDEO_CHROMA_FORMAT_444 == 5, "CHROMA_FORMAT_444 == 5");
#endif
    puts("PASS: pipe_video_profile and pipe_video_entrypoint match Mesa 26.3.1 wire values");
    return true;
}

static bool ebsp_has_forbidden_sequence(const uint8_t *ebsp, size_t len)
{
    if (len < 3u)
        return false;
    for (size_t i = 0; i <= len - 3u; i++) {
        if (ebsp[i] == 0x00u && ebsp[i + 1u] == 0x00u && ebsp[i + 2u] <= 0x02u)
            return true;
    }
    return false;
}

static bool test_rbsp_ebsp_roundtrip(void)
{
    static const uint8_t raw_patterns[] = {
        0x00u, 0x00u, 0x00u,
        0x00u, 0x00u, 0x01u,
        0x00u, 0x00u, 0x02u,
        0x00u, 0x00u, 0x03u,
        0x00u, 0x00u, 0x00u, 0x00u, 0x01u,
        0x00u, 0x00u, 0x04u, 0xffu, 0x80u
    };
    uint8_t nal_hdr = 0x67u;
    uint8_t ebsp[128];
    size_t ebsp_len = 0;
    struct vt_ebsp_reader r;

    CHECK(vt_rbsp_to_ebsp_nalu(&nal_hdr, 1u, raw_patterns, sizeof(raw_patterns),
                               ebsp, sizeof(ebsp), &ebsp_len) == 0,
          "rbsp_to_ebsp_nalu raw patterns");
    CHECK(ebsp_len > sizeof(raw_patterns) + 1u, "emulation prevention bytes inserted");
    CHECK(!ebsp_has_forbidden_sequence(ebsp + 1u, ebsp_len - 1u),
          "no forbidden 00 00 00/01/02 sequences in EBSP");

    vt_ebsp_reader_init(&r, ebsp + 1u, ebsp_len - 1u);
    for (size_t i = 0; i < sizeof(raw_patterns); i++) {
        uint32_t got = vt_ebsp_get_u(&r, 8u);
        CHECK(!r.eof && got == raw_patterns[i], "ebsp_reader exact byte roundtrip");
    }

    {
        static const uint32_t ue_vals[] = { 0u, 1u, 2u, 3u, 7u, 16u, 255u, 65535u, 0xffffffffu };
        static const int32_t se_vals[] = { 0, 1, -1, 2, -2, 15, -16, 127, -128 };
        uint8_t rbsp[256];
        struct vt_rbsp_writer w;

        vt_rbsp_init(&w, rbsp, sizeof(rbsp));
        vt_rbsp_put_u(&w, 0u, 24u);
        vt_rbsp_put_u(&w, 0x01u, 8u);
        for (size_t i = 0; i < sizeof(ue_vals) / sizeof(ue_vals[0]); i++)
            vt_rbsp_put_ue(&w, ue_vals[i]);
        for (size_t i = 0; i < sizeof(se_vals) / sizeof(se_vals[0]); i++)
            vt_rbsp_put_se(&w, se_vals[i]);
        vt_rbsp_trailing_bits(&w);
        CHECK(!w.overflow, "exp-golomb writer no overflow");

        CHECK(vt_rbsp_to_ebsp_nalu(&nal_hdr, 1u, rbsp, vt_rbsp_byte_len(&w),
                                   ebsp, sizeof(ebsp), &ebsp_len) == 0,
              "exp-golomb rbsp_to_ebsp_nalu");

        vt_ebsp_reader_init(&r, ebsp + 1u, ebsp_len - 1u);
        CHECK(vt_ebsp_get_u(&r, 24u) == 0u, "zero prefix u(24)");
        CHECK(vt_ebsp_get_u(&r, 8u) == 1u, "u(8) == 1 after emulation prevention");
        for (size_t i = 0; i < sizeof(ue_vals) / sizeof(ue_vals[0]); i++)
            CHECK(vt_ebsp_get_ue(&r) == ue_vals[i] && !r.eof, "ue(v) roundtrip");
        for (size_t i = 0; i < sizeof(se_vals) / sizeof(se_vals[0]); i++)
            CHECK(vt_ebsp_get_se(&r) == se_vals[i] && !r.eof, "se(v) roundtrip");

        vt_rbsp_init(&w, rbsp, sizeof(rbsp));
        vt_rbsp_put_ue(&w, UINT32_MAX);
        vt_rbsp_put_ue(&w, UINT32_MAX - 1u);
        vt_rbsp_trailing_bits(&w);
        CHECK(!w.overflow, "se(v) UINT32_MAX boundary writer no overflow");
        CHECK(vt_rbsp_to_ebsp_nalu(&nal_hdr, 1u, rbsp, vt_rbsp_byte_len(&w),
                                   ebsp, sizeof(ebsp), &ebsp_len) == 0,
              "se(v) UINT32_MAX boundary rbsp_to_ebsp_nalu");
        vt_ebsp_reader_init(&r, ebsp + 1u, ebsp_len - 1u);
        CHECK(vt_ebsp_get_se(&r) == INT32_MAX && !r.eof,
              "se(v) clamps UINT32_MAX to INT32_MAX without overflow");
        CHECK(vt_ebsp_get_se(&r) == -INT32_MAX && !r.eof,
              "se(v) decodes UINT32_MAX - 1 to -INT32_MAX");
    }

    puts("PASS: RBSP->EBSP 0x000003 emulation prevention and EBSP Exp-Golomb reader roundtrip");
    return true;
}

static void decode_h264_scaling_list(struct vt_ebsp_reader *r,
                                     uint8_t *out_zigzag,
                                     unsigned size)
{
    int32_t last_scale = 8;
    int32_t next_scale = 8;

    for (unsigned j = 0; j < size; j++) {
        if (next_scale != 0) {
            int32_t delta = vt_ebsp_get_se(r);
            next_scale = (last_scale + delta + 256) % 256;
        }
        out_zigzag[j] = (uint8_t)((next_scale == 0) ? last_scale : next_scale);
        last_scale = out_zigzag[j];
    }
}

static bool test_h264_param_set_synthesis(void)
{
    uint8_t slice_rbsp[32];
    uint8_t slice_ebsp[64];
    size_t slice_ebsp_len = 0;
    uint8_t *avcc_buf = NULL;
    size_t avcc_len = 0, avcc_cap = 0;
    uint8_t slice_hdr = 0x65u;
    struct vt_rbsp_writer w;
    struct virgl_h264_picture_desc desc;
    struct vt_h264_param_sets ps;
    struct vt_ebsp_reader r;

    vt_rbsp_init(&w, slice_rbsp, sizeof(slice_rbsp));
    vt_rbsp_put_ue(&w, 0u);
    vt_rbsp_put_ue(&w, 2u);
    vt_rbsp_put_ue(&w, 2u);
    vt_rbsp_put_ue(&w, 0u);
    vt_rbsp_trailing_bits(&w);
    CHECK(vt_rbsp_to_ebsp_nalu(&slice_hdr, 1u, slice_rbsp, vt_rbsp_byte_len(&w),
                               slice_ebsp, sizeof(slice_ebsp), &slice_ebsp_len) == 0,
          "build synthetic H.264 IDR slice");
    CHECK(vt_annexb_to_length_prefixed(slice_ebsp, slice_ebsp_len,
                                       &avcc_buf, &avcc_len, &avcc_cap,
                                       VT_MAX_BITSTREAM_BYTES) == 0,
          "frame synthetic H.264 IDR slice as AVCC");

    memset(&desc, 0, sizeof(desc));
    desc.base.profile = PIPE_VIDEO_PROFILE_MPEG4_AVC_MAIN;
    desc.num_ref_frames = 4;
    desc.num_ref_idx_l0_active_minus1 = 3;
    desc.num_ref_idx_l1_active_minus1 = 1;
    desc.pps.sps.log2_max_frame_num_minus4 = 4;
    desc.pps.sps.pic_order_cnt_type = 0;
    desc.pps.sps.log2_max_pic_order_cnt_lsb_minus4 = 5;
    desc.pps.sps.frame_mbs_only_flag = 1;
    desc.pps.sps.direct_8x8_inference_flag = 1;
    desc.pps.entropy_coding_mode_flag = 1;
    desc.pps.num_slice_groups_minus1 = 3;
    desc.pps.pic_init_qp_minus26 = -2;
    desc.pps.chroma_qp_index_offset = 1;
    desc.pps.second_chroma_qp_index_offset = -3;
    desc.pps.deblocking_filter_control_present_flag = 1;
    desc.pps.transform_8x8_mode_flag = 1;

    for (unsigned m = 0; m < 6u; m++) {
        for (unsigned i = 0; i < 16u; i++)
            desc.pps.ScalingList4x4[m][i] = (uint8_t)(10u + m + i * 3u);
    }
    for (unsigned m = 0; m < 2u; m++) {
        for (unsigned i = 0; i < 64u; i++)
            desc.pps.ScalingList8x8[m][i] = (uint8_t)(8u + m * 5u + (i * 3u) % 200u);
    }

    CHECK(vt_synthesize_h264_param_sets(&desc,
                                        PIPE_VIDEO_PROFILE_MPEG4_AVC_MAIN,
                                        0u, 1920u, 1080u, 2u,
                                        avcc_buf, avcc_len, &ps) == 0,
          "synthesize H.264 SPS and PPS");
    free(avcc_buf);

    CHECK(ps.is_idr, "detected IDR VCL slice");
    CHECK(ps.slice_pps_id == 2u, "parsed slice_pps_id == 2");
    CHECK(ps.profile_idc == 100u, "upgraded profile_idc to High (100)");
    CHECK(ps.sps[0] == 0x67u && ps.pps[0] == 0x68u, "SPS 0x67 and PPS 0x68 headers");

    vt_ebsp_reader_init(&r, ps.sps + 1u, ps.sps_len - 1u);
    CHECK(vt_ebsp_get_u(&r, 8u) == 100u, "SPS profile_idc == 100");
    CHECK(vt_ebsp_get_u(&r, 8u) == 0u, "SPS constraint flags");
    CHECK(vt_ebsp_get_u(&r, 8u) >= 41u, "SPS inferred level_idc >= 41 for 1080p");
    CHECK(vt_ebsp_get_ue(&r) == 0u, "SPS id == 0");
    CHECK(vt_ebsp_get_ue(&r) == 1u, "SPS chroma_format_idc == 1");
    CHECK(vt_ebsp_get_ue(&r) == 0u, "SPS bit_depth_luma_minus8 == 0");
    CHECK(vt_ebsp_get_ue(&r) == 0u, "SPS bit_depth_chroma_minus8 == 0");
    CHECK(vt_ebsp_get_bit(&r) == 0u, "SPS qpprime_y_zero_transform_bypass == 0");
    CHECK(vt_ebsp_get_bit(&r) == 0u, "SPS seq_scaling_matrix_present_flag == 0");
    CHECK(vt_ebsp_get_ue(&r) == 4u, "SPS log2_max_frame_num_minus4 == 4");
    CHECK(vt_ebsp_get_ue(&r) == 0u, "SPS pic_order_cnt_type == 0");
    CHECK(vt_ebsp_get_ue(&r) == 5u, "SPS log2_max_pic_order_cnt_lsb_minus4 == 5");
    CHECK(vt_ebsp_get_ue(&r) == 4u, "SPS max_num_ref_frames == 4");
    CHECK(vt_ebsp_get_bit(&r) == 1u, "SPS gaps_in_frame_num_value_allowed == 1");
    CHECK(vt_ebsp_get_ue(&r) == 119u, "SPS pic_width_in_mbs_minus1 == 119");
    CHECK(vt_ebsp_get_ue(&r) == 67u, "SPS pic_height_in_map_units_minus1 == 67");
    CHECK(vt_ebsp_get_bit(&r) == 1u, "SPS frame_mbs_only_flag == 1");
    CHECK(vt_ebsp_get_bit(&r) == 1u, "SPS direct_8x8_inference_flag == 1");
    CHECK(vt_ebsp_get_bit(&r) == 1u, "SPS frame_cropping_flag == 1");
    CHECK(vt_ebsp_get_ue(&r) == 0u, "SPS crop_left == 0");
    CHECK(vt_ebsp_get_ue(&r) == 0u, "SPS crop_right == 0");
    CHECK(vt_ebsp_get_ue(&r) == 0u, "SPS crop_top == 0");
    CHECK(vt_ebsp_get_ue(&r) == 4u, "SPS crop_bottom == 4 (1088 -> 1080)");
    CHECK(!r.eof, "SPS parsed cleanly");

    vt_ebsp_reader_init(&r, ps.pps + 1u, ps.pps_len - 1u);
    CHECK(vt_ebsp_get_ue(&r) == 2u, "PPS pic_parameter_set_id == 2");
    CHECK(vt_ebsp_get_ue(&r) == 0u, "PPS seq_parameter_set_id == 0");
    CHECK(vt_ebsp_get_bit(&r) == 1u, "PPS entropy_coding_mode_flag == 1");
    CHECK(vt_ebsp_get_bit(&r) == 0u, "PPS bottom_field_pic_order == 0");
    CHECK(vt_ebsp_get_ue(&r) == 0u, "PPS num_slice_groups_minus1 forced to 0");
    CHECK(vt_ebsp_get_ue(&r) == 3u, "PPS num_ref_idx_l0_default_active_minus1 == 3");
    CHECK(vt_ebsp_get_ue(&r) == 1u, "PPS num_ref_idx_l1_default_active_minus1 == 1");
    CHECK(vt_ebsp_get_bit(&r) == 0u, "PPS weighted_pred_flag == 0");
    CHECK(vt_ebsp_get_u(&r, 2u) == 0u, "PPS weighted_bipred_idc == 0");
    CHECK(vt_ebsp_get_se(&r) == -2, "PPS pic_init_qp_minus26 == -2");
    CHECK(vt_ebsp_get_se(&r) == 0, "PPS pic_init_qs_minus26 == 0");
    CHECK(vt_ebsp_get_se(&r) == 1, "PPS chroma_qp_index_offset == 1");
    CHECK(vt_ebsp_get_bit(&r) == 1u, "PPS deblocking_filter_control_present_flag == 1");
    CHECK(vt_ebsp_get_bit(&r) == 0u, "PPS constrained_intra_pred_flag == 0");
    CHECK(vt_ebsp_get_bit(&r) == 0u, "PPS redundant_pic_cnt_present_flag == 0");
    CHECK(vt_ebsp_get_bit(&r) == 1u, "PPS transform_8x8_mode_flag == 1");
    CHECK(vt_ebsp_get_bit(&r) == 1u, "PPS pic_scaling_matrix_present_flag == 1");

    for (unsigned m = 0; m < 6u; m++) {
        uint8_t zz[16];
        CHECK(vt_ebsp_get_bit(&r) == 1u, "PPS 4x4 scaling list present");
        decode_h264_scaling_list(&r, zz, 16u);
        CHECK(zz[0] == desc.pps.ScalingList4x4[m][0] &&
              zz[1] == desc.pps.ScalingList4x4[m][1] &&
              zz[2] == desc.pps.ScalingList4x4[m][4] &&
              zz[3] == desc.pps.ScalingList4x4[m][8] &&
              zz[15] == desc.pps.ScalingList4x4[m][15],
              "PPS 4x4 raster-to-zigzag scaling list exact match");
    }
    for (unsigned m = 0; m < 2u; m++) {
        uint8_t zz[64];
        CHECK(vt_ebsp_get_bit(&r) == 1u, "PPS 8x8 scaling list present");
        decode_h264_scaling_list(&r, zz, 64u);
        CHECK(zz[0] == desc.pps.ScalingList8x8[m][0] &&
              zz[1] == desc.pps.ScalingList8x8[m][1] &&
              zz[2] == desc.pps.ScalingList8x8[m][8] &&
              zz[3] == desc.pps.ScalingList8x8[m][16] &&
              zz[63] == desc.pps.ScalingList8x8[m][63],
              "PPS 8x8 raster-to-zigzag scaling list exact match");
    }

    CHECK(vt_ebsp_get_se(&r) == -3, "PPS second_chroma_qp_index_offset == -3");
    CHECK(!r.eof, "PPS parsed cleanly");

    puts("PASS: H.264 SPS/PPS synthesis handles slice_pps_id, High profile upgrade, zigzag scaling lists, and active ref counts");
    return true;
}

static bool test_hevc_param_set_synthesis(void)
{
    uint8_t slice_rbsp[32];
    uint8_t slice_ebsp[64];
    size_t slice_ebsp_len = 0;
    uint8_t *hvcc_buf = NULL;
    size_t hvcc_len = 0, hvcc_cap = 0;
    uint8_t slice_hdr[2] = { 0x02u, 0x01u };
    struct vt_rbsp_writer w;
    struct virgl_h265_picture_desc desc;
    struct vt_hevc_rps_state rps_state;
    struct vt_hevc_param_sets ps;
    struct vt_ebsp_reader r;

    memset(&desc, 0, sizeof(desc));
    memset(&rps_state, 0, sizeof(rps_state));
    desc.base.profile = PIPE_VIDEO_PROFILE_HEVC_MAIN;
    desc.pps.sps.pic_width_in_luma_samples = 1920;
    desc.pps.sps.pic_height_in_luma_samples = 1080;
    desc.pps.sps.chroma_format_idc = 1;
    desc.pps.sps.log2_max_pic_order_cnt_lsb_minus4 = 4;
    desc.pps.sps.sps_max_dec_pic_buffering_minus1 = 4;
    desc.pps.sps.log2_min_luma_coding_block_size_minus3 = 0;
    desc.pps.sps.log2_diff_max_min_luma_coding_block_size = 3;
    desc.pps.sps.log2_min_transform_block_size_minus2 = 0;
    desc.pps.sps.log2_diff_max_min_transform_block_size = 3;
    desc.pps.sps.max_transform_hierarchy_depth_inter = 2;
    desc.pps.sps.max_transform_hierarchy_depth_intra = 2;
    desc.pps.sps.num_short_term_ref_pic_sets = 2;
    desc.pps.sps.scaling_list_enabled_flag = 1;

    for (unsigned m = 0; m < 6u; m++) {
        for (unsigned k = 0; k < 16u; k++)
            desc.pps.sps.ScalingList4x4[m][k] = (uint8_t)(16u + m + k);
        for (unsigned k = 0; k < 64u; k++) {
            desc.pps.sps.ScalingList8x8[m][k] = 16u;
            desc.pps.sps.ScalingList16x16[m][k] = 18u;
        }
        desc.pps.sps.ScalingListDCCoeff16x16[m] = 20u;
    }
    for (unsigned m = 0; m < 2u; m++) {
        for (unsigned k = 0; k < 64u; k++)
            desc.pps.sps.ScalingList32x32[m][k] = 22u;
        desc.pps.sps.ScalingListDCCoeff32x32[m] = 24u;
    }

    desc.pps.tiles_enabled_flag = 1;
    desc.pps.uniform_spacing_flag = 1;
    desc.pps.num_tile_columns_minus1 = 1;
    desc.pps.num_tile_rows_minus1 = 1;
    desc.pps.column_width_minus1[0] = 14;
    desc.pps.row_height_minus1[0] = 8;
    desc.pps.loop_filter_across_tiles_enabled_flag = 1;
    desc.pps.deblocking_filter_control_present_flag = 0;
    desc.pps.deblocking_filter_override_enabled_flag = 1;
    desc.pps.pps_deblocking_filter_disabled_flag = 0;
    desc.pps.pps_beta_offset_div2 = -2;
    desc.pps.pps_tc_offset_div2 = 3;
    desc.pps.log2_parallel_merge_level_minus2 = 1;

    desc.CurrPicOrderCntVal = 4;
    desc.ref[0] = 10u;
    desc.PicOrderCntVal[0] = 0;
    desc.ref[1] = 11u;
    desc.PicOrderCntVal[1] = 2;
    desc.ref[2] = 12u;
    desc.PicOrderCntVal[2] = 8;
    desc.NumPocStCurrBefore = 2;
    desc.RefPicSetStCurrBefore[0] = 0;
    desc.RefPicSetStCurrBefore[1] = 1;
    desc.NumPocStCurrAfter = 1;
    desc.RefPicSetStCurrAfter[0] = 2;

    vt_rbsp_init(&w, slice_rbsp, sizeof(slice_rbsp));
    vt_rbsp_put_bit(&w, 1u);
    vt_rbsp_put_ue(&w, 3u);
    vt_rbsp_put_ue(&w, 1u);
    vt_rbsp_put_u(&w, 4u, 8u);
    vt_rbsp_put_bit(&w, 1u);
    vt_rbsp_put_bit(&w, 1u);
    vt_rbsp_trailing_bits(&w);
    CHECK(vt_rbsp_to_ebsp_nalu(slice_hdr, 2u, slice_rbsp, vt_rbsp_byte_len(&w),
                               slice_ebsp, sizeof(slice_ebsp), &slice_ebsp_len) == 0,
          "build synthetic HEVC TRAIL_R slice");
    CHECK(vt_annexb_to_length_prefixed(slice_ebsp, slice_ebsp_len,
                                       &hvcc_buf, &hvcc_len, &hvcc_cap,
                                       VT_MAX_BITSTREAM_BYTES) == 0,
          "frame synthetic HEVC slice as HVCC");

    CHECK(vt_synthesize_hevc_param_sets(&desc,
                                        PIPE_VIDEO_PROFILE_HEVC_MAIN,
                                        153u, 1920u, 1080u, 4u,
                                        hvcc_buf, hvcc_len,
                                        &rps_state, &ps) == 0,
          "synthesize HEVC VPS, SPS, and PPS");
    free(hvcc_buf);

    CHECK(!ps.is_irap, "non-IRAP TRAIL_R slice detected");
    CHECK(ps.slice_pps_id == 3u, "parsed HEVC slice_pps_id == 3");
    CHECK(ps.st_rps_updated && ps.updated_st_rps_idx == 1u,
          "reconstructed st_rps[1] from DPB");
    CHECK(rps_state.sets[1].valid &&
          rps_state.sets[1].num_negative_pics == 2u &&
          rps_state.sets[1].delta_poc_s0_minus1[0] == 1u &&
          rps_state.sets[1].delta_poc_s0_minus1[1] == 1u &&
          rps_state.sets[1].used_by_curr_pic_s0_flag[0] == 1u &&
          rps_state.sets[1].used_by_curr_pic_s0_flag[1] == 1u &&
          rps_state.sets[1].num_positive_pics == 1u &&
          rps_state.sets[1].delta_poc_s1_minus1[0] == 3u &&
          rps_state.sets[1].used_by_curr_pic_s1_flag[0] == 1u,
          "HEVC DPB POC deltas match ITU-T H.265 7.3.7");
    CHECK(ps.vps[0] == 0x40u && ps.vps[1] == 0x01u &&
          ps.sps[0] == 0x42u && ps.sps[1] == 0x01u &&
          ps.pps[0] == 0x44u && ps.pps[1] == 0x01u,
          "HEVC VPS/SPS/PPS 2-byte NALU headers");

    vt_ebsp_reader_init(&r, ps.pps + 2u, ps.pps_len - 2u);
    CHECK(vt_ebsp_get_ue(&r) == 3u, "HEVC PPS pps_pic_parameter_set_id == 3");
    CHECK(vt_ebsp_get_ue(&r) == 0u, "HEVC PPS pps_seq_parameter_set_id == 0");
    CHECK(vt_ebsp_get_bit(&r) == 0u, "HEVC PPS dependent_slice_segments == 0");
    CHECK(vt_ebsp_get_bit(&r) == 0u, "HEVC PPS output_flag_present == 0");
    CHECK(vt_ebsp_get_u(&r, 3u) == 0u, "HEVC PPS num_extra_slice_header_bits == 0");
    CHECK(vt_ebsp_get_bit(&r) == 0u, "HEVC PPS sign_data_hiding == 0");
    CHECK(vt_ebsp_get_bit(&r) == 0u, "HEVC PPS cabac_init_present == 0");
    CHECK(vt_ebsp_get_ue(&r) == 0u, "HEVC PPS l0_default_active_minus1 == 0");
    CHECK(vt_ebsp_get_ue(&r) == 0u, "HEVC PPS l1_default_active_minus1 == 0");
    CHECK(vt_ebsp_get_se(&r) == 0, "HEVC PPS init_qp_minus26 == 0");
    CHECK(vt_ebsp_get_bit(&r) == 0u, "HEVC PPS constrained_intra_pred == 0");
    CHECK(vt_ebsp_get_bit(&r) == 0u, "HEVC PPS transform_skip == 0");
    CHECK(vt_ebsp_get_bit(&r) == 0u, "HEVC PPS cu_qp_delta_enabled == 0");
    CHECK(vt_ebsp_get_se(&r) == 0, "HEVC PPS cb_qp_offset == 0");
    CHECK(vt_ebsp_get_se(&r) == 0, "HEVC PPS cr_qp_offset == 0");
    CHECK(vt_ebsp_get_bit(&r) == 0u, "HEVC PPS slice_chroma_qp_offsets == 0");
    CHECK(vt_ebsp_get_bit(&r) == 0u, "HEVC PPS weighted_pred == 0");
    CHECK(vt_ebsp_get_bit(&r) == 0u, "HEVC PPS weighted_bipred == 0");
    CHECK(vt_ebsp_get_bit(&r) == 0u, "HEVC PPS transquant_bypass == 0");
    CHECK(vt_ebsp_get_bit(&r) == 1u, "HEVC PPS tiles_enabled_flag == 1");
    CHECK(vt_ebsp_get_bit(&r) == 0u, "HEVC PPS entropy_coding_sync == 0");
    CHECK(vt_ebsp_get_ue(&r) == 1u, "HEVC PPS num_tile_columns_minus1 == 1");
    CHECK(vt_ebsp_get_ue(&r) == 1u, "HEVC PPS num_tile_rows_minus1 == 1");
    CHECK(vt_ebsp_get_bit(&r) == 0u, "HEVC PPS uniform_spacing_flag forced to 0");
    CHECK(vt_ebsp_get_ue(&r) == 14u, "HEVC PPS column_width_minus1[0] == 14");
    CHECK(vt_ebsp_get_ue(&r) == 8u, "HEVC PPS row_height_minus1[0] == 8");
    CHECK(vt_ebsp_get_bit(&r) == 1u, "HEVC PPS loop_filter_across_tiles == 1");
    CHECK(vt_ebsp_get_bit(&r) == 0u, "HEVC PPS loop_filter_across_slices == 0");
    CHECK(vt_ebsp_get_bit(&r) == 1u, "HEVC PPS deblocking_filter_control_present forced to 1");
    CHECK(vt_ebsp_get_bit(&r) == 1u, "HEVC PPS deblocking_filter_override == 1");
    CHECK(vt_ebsp_get_bit(&r) == 0u, "HEVC PPS deblocking_filter_disabled == 0");
    CHECK(vt_ebsp_get_se(&r) == -2, "HEVC PPS beta_offset_div2 == -2");
    CHECK(vt_ebsp_get_se(&r) == 3, "HEVC PPS tc_offset_div2 == 3");
    CHECK(vt_ebsp_get_bit(&r) == 0u, "HEVC PPS scaling_list_data_present == 0");
    CHECK(vt_ebsp_get_bit(&r) == 0u, "HEVC PPS lists_modification_present == 0");
    CHECK(vt_ebsp_get_ue(&r) == 1u, "HEVC PPS log2_parallel_merge_level_minus2 == 1");
    CHECK(!r.eof, "HEVC PPS parsed cleanly");

    puts("PASS: HEVC VPS/SPS/PPS synthesis handles slice_pps_id, deblocking control, explicit tiles, scaling lists, and DPB st_ref_pic_set");
    return true;
}

static bool test_framing_and_untrusted_bounds(void)
{
    static const uint8_t annexb_in[] = {
        0x00u, 0x00u, 0x00u, 0x01u, 0x67u, 0x64u, 0x00u, 0x28u,
        0x00u, 0x00u, 0x01u, 0x65u, 0x88u, 0x84u
    };
    static const uint8_t raw_slice[] = { 0x41u, 0x9au, 0x22u };
    uint8_t *lp_buf = NULL;
    size_t lp_len = 0, lp_cap = 0;
    const uint8_t ps0[] = { 0x67u, 0x42u, 0x00u, 0x1eu };
    const uint8_t ps1[] = { 0x68u, 0xceu, 0x3cu, 0x80u };
    const uint8_t *ps_ptrs[2] = { ps0, ps1 };
    const size_t ps_sizes[2] = { sizeof(ps0), sizeof(ps1) };
    uint8_t *annexb_out = NULL;
    size_t annexb_out_len = 0;

    CHECK(vt_annexb_to_length_prefixed(annexb_in, sizeof(annexb_in),
                                       &lp_buf, &lp_len, &lp_cap, 1024u) == 0,
          "Annex-B 3-byte and 4-byte start codes to AVCC");
    CHECK(vt_annexb_to_length_prefixed(raw_slice, sizeof(raw_slice),
                                       &lp_buf, &lp_len, &lp_cap, 1024u) == 0,
          "raw start-code-free NALU appended to AVCC");
    CHECK(lp_len == (4u + 4u) + (4u + 3u) + (4u + 3u), "exact AVCC output size");
    CHECK(vt_strip_inband_param_sets(false, lp_buf, &lp_len) == 0,
          "strip in-band H.264 SPS from AVCC buffer");
    CHECK(lp_len == (4u + 3u) + (4u + 3u), "only VCL slices remain after strip");

    CHECK(vt_avcc_to_annexb(2u, ps_ptrs, ps_sizes, lp_buf, lp_len, 4u,
                            &annexb_out, &annexb_out_len) == 0,
          "AVCC + parameter sets to Annex-B");
    CHECK(annexb_out_len == (4u + 4u) + (4u + 4u) + (4u + 3u) + (4u + 3u),
          "exact Annex-B output size");
    CHECK(annexb_out[0] == 0 && annexb_out[1] == 0 &&
          annexb_out[2] == 0 && annexb_out[3] == 1 &&
          annexb_out[4] == 0x67u,
          "Annex-B starts with 00 00 00 01 + SPS");
    free(annexb_out);
    annexb_out = NULL;

    {
        static const uint8_t truncated_hdr[] = { 0x00u, 0x00u, 0x01u };
        static const uint8_t truncated_nalu[] = { 0x00u, 0x00u, 0x00u, 0x10u, 0x65u, 0x88u };

        CHECK(vt_avcc_to_annexb(0u, NULL, NULL, truncated_hdr, sizeof(truncated_hdr),
                                4u, &annexb_out, &annexb_out_len) != 0,
              "reject truncated 4-byte NALU length prefix");
        CHECK(vt_avcc_to_annexb(0u, NULL, NULL, truncated_nalu, sizeof(truncated_nalu),
                                4u, &annexb_out, &annexb_out_len) != 0,
              "reject NALU length exceeding buffer");
        CHECK(vt_avcc_to_annexb(0u, NULL, NULL, lp_buf, lp_len,
                                3u, &annexb_out, &annexb_out_len) != 0,
              "reject invalid nal_len_size == 3");
        CHECK(vt_annexb_to_length_prefixed(raw_slice, sizeof(raw_slice),
                                           &lp_buf, &lp_len, &lp_cap,
                                           lp_len + 2u) != 0,
              "reject bitstream exceeding max_total_bytes cap");
        {
            uint8_t *tiny_buf = NULL;
            size_t tiny_len = 0, tiny_cap = 0;
            const uint8_t *huge_ps[1] = { ps0 };
            const size_t huge_ps_sizes[1] = { VT_MAX_CODED_BYTES - 3u };

            CHECK(vt_avcc_to_annexb(1u, huge_ps, huge_ps_sizes, lp_buf, lp_len,
                                    4u, &annexb_out, &annexb_out_len) != 0,
                  "reject param_set_size == VT_MAX_CODED_BYTES - 3 without underflow");
            CHECK(vt_annexb_to_length_prefixed(raw_slice, sizeof(raw_slice),
                                               &tiny_buf, &tiny_len, &tiny_cap,
                                               3u) != 0,
                  "reject annexb append when max_total_bytes < 4");
            CHECK(vt_prepend_length_prefixed_nalu(raw_slice, sizeof(raw_slice),
                                                  &tiny_buf, &tiny_len, &tiny_cap,
                                                  3u) != 0,
                  "reject prepend when max_total_bytes < 4");
            free(tiny_buf);
        }
    }
    free(lp_buf);

    CHECK(vt_validate_codec_args(PIPE_VIDEO_PROFILE_MPEG4_AVC_HIGH,
                                 PIPE_VIDEO_ENTRYPOINT_BITSTREAM,
                                 VT_CHROMA_FORMAT_420, 1920u, 1080u),
          "accept 1920x1080 H.264 decode");
    CHECK(!vt_validate_codec_args(PIPE_VIDEO_PROFILE_MPEG4_AVC_HIGH,
                                  PIPE_VIDEO_ENTRYPOINT_BITSTREAM,
                                  VT_CHROMA_FORMAT_420, 1921u, 1080u),
          "reject odd width");
    CHECK(!vt_validate_codec_args(PIPE_VIDEO_PROFILE_MPEG4_AVC_HIGH,
                                  PIPE_VIDEO_ENTRYPOINT_BITSTREAM,
                                  VT_CHROMA_FORMAT_420, 1920u, 1081u),
          "reject odd height");
    CHECK(!vt_validate_codec_args(PIPE_VIDEO_PROFILE_MPEG4_AVC_HIGH,
                                  PIPE_VIDEO_ENTRYPOINT_BITSTREAM,
                                  VT_CHROMA_FORMAT_420, 126u, 128u),
          "reject < 128 dimension");
    CHECK(!vt_validate_codec_args(PIPE_VIDEO_PROFILE_MPEG4_AVC_HIGH,
                                  PIPE_VIDEO_ENTRYPOINT_BITSTREAM,
                                  VT_CHROMA_FORMAT_420, 4098u, 2160u),
          "reject > 4096 H.264 width");
    CHECK(vt_validate_codec_args(PIPE_VIDEO_PROFILE_HEVC_MAIN_10,
                                 PIPE_VIDEO_ENTRYPOINT_BITSTREAM,
                                 VT_CHROMA_FORMAT_420, 8192u, 8192u),
          "accept 8192x8192 HEVC decode");
    CHECK(vt_validate_codec_args(PIPE_VIDEO_PROFILE_HEVC_MAIN_10,
                                 PIPE_VIDEO_ENTRYPOINT_ENCODE,
                                 VT_CHROMA_FORMAT_420, 8192u, 4320u),
          "accept 8192x4320 HEVC encode");
    CHECK(!vt_validate_codec_args(PIPE_VIDEO_PROFILE_HEVC_MAIN_10,
                                  PIPE_VIDEO_ENTRYPOINT_ENCODE,
                                  VT_CHROMA_FORMAT_420, 3840u, 4322u),
          "reject > 4320 HEVC encode height");
    CHECK(!vt_validate_codec_args(PIPE_VIDEO_PROFILE_VP9_PROFILE0,
                                  PIPE_VIDEO_ENTRYPOINT_BITSTREAM,
                                  VT_CHROMA_FORMAT_420, 1920u, 1080u),
          "reject unsupported VP9 profile");
    CHECK(!vt_validate_codec_args(PIPE_VIDEO_PROFILE_MPEG4_AVC_HIGH,
                                  PIPE_VIDEO_ENTRYPOINT_BITSTREAM,
                                  3u, 1920u, 1080u),
          "reject non-4:2:0 chroma format");

    puts("PASS: Annex-B <-> AVCC converters and untrusted-guest dimension/length validators reject malformed inputs");
    return true;
}

#ifndef VT_SYNTAX_TEST_ONLY
static const GLubyte *GLAPIENTRY stub_get_string(GLenum name)
{
    switch (name) {
    case GL_VENDOR: return (const GLubyte *)"Apple";
    case GL_RENDERER: return (const GLubyte *)"Apple M4 Max";
    case GL_VERSION: return (const GLubyte *)"4.1 Metal - 90.5";
    case GL_SHADING_LANGUAGE_VERSION: return (const GLubyte *)"4.10";
    default: return (const GLubyte *)"";
    }
}

static void GLAPIENTRY stub_get_integer(UNUSED GLenum name, GLint *value)
{
    *value = 0;
}

static void GLAPIENTRY stub_get_float(GLenum name, GLfloat *value)
{
    value[0] = 0;
    if (name == GL_ALIASED_POINT_SIZE_RANGE || name == GL_ALIASED_LINE_WIDTH_RANGE ||
        name == GL_SMOOTH_POINT_SIZE_RANGE || name == GL_SMOOTH_LINE_WIDTH_RANGE)
        value[1] = 0;
}

static GLenum GLAPIENTRY stub_get_error(void)
{
    return GL_NO_ERROR;
}

static void GLAPIENTRY stub_gen_names(GLsizei count, GLuint *names)
{
    for (GLsizei i = 0; i < count; i++)
        names[i] = (GLuint)(i + 1);
}

static void GLAPIENTRY stub_bind_name(UNUSED GLenum target, UNUSED GLuint name) {}
static void GLAPIENTRY stub_delete_names(UNUSED GLsizei count, UNUSED const GLuint *names) {}
static GLenum GLAPIENTRY stub_fb_status(UNUSED GLenum target) { return GL_FRAMEBUFFER_UNSUPPORTED; }
static void GLAPIENTRY stub_tex_image_2d(UNUSED GLenum target, UNUSED GLint level, UNUSED GLint internal_format,
                                         UNUSED GLsizei width, UNUSED GLsizei height, UNUSED GLint border,
                                         UNUSED GLenum format, UNUSED GLenum type, UNUSED const void *pixels) {}
static void GLAPIENTRY stub_tex_ms(UNUSED GLenum target, UNUSED GLsizei samples, UNUSED GLenum internal_format,
                                   UNUSED GLsizei width, UNUSED GLsizei height, UNUSED GLboolean fixed) {}
static void GLAPIENTRY stub_rb_ms(UNUSED GLenum target, UNUSED GLsizei samples, UNUSED GLenum internal_format,
                                  UNUSED GLsizei width, UNUSED GLsizei height) {}
static void GLAPIENTRY stub_fb_tex(UNUSED GLenum target, UNUSED GLenum attachment, UNUSED GLenum textarget,
                                   UNUSED GLuint texture, UNUSED GLint level) {}
static void GLAPIENTRY stub_fb_rb(UNUSED GLenum target, UNUSED GLenum attachment,
                                  UNUSED GLenum renderbuffertarget, UNUSED GLuint renderbuffer) {}
static void GLAPIENTRY stub_get_ms(UNUSED GLenum name, UNUSED GLuint index, GLfloat *value)
{
    value[0] = 0;
    value[1] = 0;
}

static void install_gl_stubs(void)
{
    epoxy_glGetString = stub_get_string;
    epoxy_glGetIntegerv = stub_get_integer;
    epoxy_glGetFloatv = stub_get_float;
    epoxy_glGetError = stub_get_error;
    epoxy_glGenTextures = stub_gen_names;
    epoxy_glGenFramebuffers = stub_gen_names;
    epoxy_glGenRenderbuffers = stub_gen_names;
    epoxy_glBindTexture = stub_bind_name;
    epoxy_glBindFramebuffer = stub_bind_name;
    epoxy_glBindRenderbuffer = stub_bind_name;
    epoxy_glDeleteTextures = stub_delete_names;
    epoxy_glDeleteFramebuffers = stub_delete_names;
    epoxy_glDeleteRenderbuffers = stub_delete_names;
    epoxy_glCheckFramebufferStatus = stub_fb_status;
    epoxy_glTexImage2D = stub_tex_image_2d;
    epoxy_glTexImage2DMultisample = stub_tex_ms;
    epoxy_glTexStorage2DMultisample = stub_tex_ms;
    epoxy_glRenderbufferStorageMultisample = stub_rb_ms;
    epoxy_glFramebufferTexture2D = stub_fb_tex;
    epoxy_glFramebufferRenderbuffer = stub_fb_rb;
    epoxy_glGetMultisamplefv = stub_get_ms;
}

static bool test_caps_and_resource_limits(void)
{
    static const struct {
        uint32_t profile;
        uint32_t entrypoint;
        uint32_t max_w;
        uint32_t max_h;
        uint32_t max_lvl;
        uint32_t fmt;
    } expected[10] = {
        { 8u,  1u, 4096u, 4096u, 52u,  PIPE_FORMAT_NV12 },
        { 9u,  1u, 4096u, 4096u, 52u,  PIPE_FORMAT_NV12 },
        { 11u, 1u, 4096u, 4096u, 52u,  PIPE_FORMAT_NV12 },
        { 15u, 1u, 8192u, 8192u, 186u, PIPE_FORMAT_NV12 },
        { 16u, 1u, 8192u, 8192u, 186u, PIPE_FORMAT_P010 },
        { 8u,  4u, 4096u, 4096u, 52u,  PIPE_FORMAT_NV12 },
        { 9u,  4u, 4096u, 4096u, 52u,  PIPE_FORMAT_NV12 },
        { 11u, 4u, 4096u, 4096u, 52u,  PIPE_FORMAT_NV12 },
        { 15u, 4u, 8192u, 4320u, 186u, PIPE_FORMAT_NV12 },
        { 16u, 4u, 8192u, 4320u, 186u, PIPE_FORMAT_P010 },
    };
    union virgl_caps caps;
    struct virgl_video_codec *codecs[VT_MAX_ACTIVE_CODECS];
    struct virgl_video_buffer *buffers[VT_MAX_ACTIVE_BUFFERS];

    install_gl_stubs();
    vrend_state.use_core_profile = true;
    vrend_video_fini();

    memset(&caps, 0xff, sizeof(caps));
    vrend_renderer_fill_caps(VIRTGPU_DRM_CAPSET_VIRGL2,
                             VREND_CAPSET_VIRGL2_MAX_VERSION, &caps);
    CHECK(caps.v2.num_video_caps == 0u,
          "num_video_caps == 0 when video is uninitialized");

    CHECK(vrend_video_init(-1) == 0, "vrend_video_init(-1) succeeds");
    memset(&caps, 0, sizeof(caps));
    vrend_renderer_fill_caps(VIRTGPU_DRM_CAPSET_VIRGL2,
                             VREND_CAPSET_VIRGL2_MAX_VERSION, &caps);
    if (caps.v2.num_video_caps == 0u) {
        CHECK(virgl_video_init(-1, NULL, 1u) == 0,
              "virgl_video_init with software-cap flag on headless VM");
        vrend_renderer_fill_caps(VIRTGPU_DRM_CAPSET_VIRGL2,
                                 VREND_CAPSET_VIRGL2_MAX_VERSION, &caps);
    }

    CHECK(caps.v2.num_video_caps == 10u, "num_video_caps == 10 when initialized");
    for (unsigned i = 0; i < 10u; i++) {
        const struct virgl_video_caps *vc = &caps.v2.video_caps[i];
        CHECK(vc->profile == expected[i].profile &&
              vc->entrypoint == expected[i].entrypoint &&
              vc->max_width == expected[i].max_w &&
              vc->max_height == expected[i].max_h &&
              vc->max_level == expected[i].max_lvl &&
              vc->prefered_format == expected[i].fmt &&
              vc->max_macroblocks == 65535u &&
              vc->npot_texture == 1u &&
              vc->supports_progressive == 1u &&
              vc->supports_interlaced == 0u,
              "virgl_video_caps entry matches Mesa 26.3 VideoToolbox contract");
    }

    {
        struct virgl_video_create_codec_args cargs = {
            .profile = PIPE_VIDEO_PROFILE_MPEG4_AVC_HIGH,
            .entrypoint = PIPE_VIDEO_ENTRYPOINT_BITSTREAM,
            .chroma_format = PIPE_VIDEO_CHROMA_FORMAT_420,
            .level = 41u,
            .width = 1920u,
            .height = 1080u,
            .max_references = 4u,
        };
        for (unsigned i = 0; i < VT_MAX_ACTIVE_CODECS; i++) {
            codecs[i] = virgl_video_create_codec(&cargs);
            CHECK(codecs[i] != NULL, "allocate codec within VT_MAX_ACTIVE_CODECS");
        }
        CHECK(virgl_video_create_codec(&cargs) == NULL,
              "reject codec beyond VT_MAX_ACTIVE_CODECS");
        for (unsigned i = 0; i < VT_MAX_ACTIVE_CODECS; i++)
            virgl_video_destroy_codec(codecs[i]);
    }

    {
        struct virgl_video_create_buffer_args bargs = {
            .format = PIPE_FORMAT_NV12,
            .width = 128u,
            .height = 128u,
            .interlaced = false,
        };
        for (unsigned i = 0; i < VT_MAX_ACTIVE_BUFFERS; i++) {
            buffers[i] = virgl_video_create_buffer(&bargs);
            CHECK(buffers[i] != NULL, "allocate buffer within VT_MAX_ACTIVE_BUFFERS");
        }
        CHECK(virgl_video_create_buffer(&bargs) == NULL,
              "reject buffer beyond VT_MAX_ACTIVE_BUFFERS");
        for (unsigned i = 0; i < VT_MAX_ACTIVE_BUFFERS; i++)
            virgl_video_destroy_buffer(buffers[i]);

        bargs.format = PIPE_FORMAT_YV12;
        buffers[0] = virgl_video_create_buffer(&bargs);
        CHECK(buffers[0] != NULL, "accept PIPE_FORMAT_YV12 3-plane video buffer");
        virgl_video_destroy_buffer(buffers[0]);

        bargs.format = PIPE_FORMAT_IYUV;
        buffers[0] = virgl_video_create_buffer(&bargs);
        CHECK(buffers[0] != NULL, "accept PIPE_FORMAT_IYUV 3-plane video buffer");
        virgl_video_destroy_buffer(buffers[0]);
    }

    vrend_video_fini();
    memset(&caps, 0xff, sizeof(caps));
    vrend_renderer_fill_caps(VIRTGPU_DRM_CAPSET_VIRGL2,
                             VREND_CAPSET_VIRGL2_MAX_VERSION, &caps);
    CHECK(caps.v2.num_video_caps == 0u,
          "num_video_caps resets to 0 after vrend_video_fini()");

    puts("PASS: vrend_renderer_fill_caps and codec/buffer cap limits verified");
    return true;
}

#ifdef __APPLE__
struct vt_roundtrip_state {
    uint8_t *encoded_annexb;
    size_t encoded_len;
    bool upload_called;
    bool decode_called;
    uint32_t decoded_w;
    uint32_t decoded_h;
    uint8_t left_luma;
    uint8_t right_luma;
    uint8_t mid_cb;
    uint8_t mid_cr;
};

static struct vt_roundtrip_state rt_state;

static void rt_encode_upload_cb(UNUSED struct virgl_video_codec *codec,
                                const struct virgl_video_dma_buf *dmabuf)
{
    IOSurfaceRef ios;

    if (!dmabuf || !dmabuf->iosurface)
        return;

    ios = (IOSurfaceRef)dmabuf->iosurface;
    if (IOSurfaceLock(ios, 0, NULL) == kIOReturnSuccess) {
        uint8_t *y_base = (uint8_t *)IOSurfaceGetBaseAddressOfPlane(ios, 0);
        size_t y_bpr = IOSurfaceGetBytesPerRowOfPlane(ios, 0);
        size_t y_w = IOSurfaceGetWidthOfPlane(ios, 0);
        size_t y_h = IOSurfaceGetHeightOfPlane(ios, 0);
        uint8_t *uv_base = (uint8_t *)IOSurfaceGetBaseAddressOfPlane(ios, 1);
        size_t uv_bpr = IOSurfaceGetBytesPerRowOfPlane(ios, 1);
        size_t uv_w = IOSurfaceGetWidthOfPlane(ios, 1);
        size_t uv_h = IOSurfaceGetHeightOfPlane(ios, 1);

        for (size_t row = 0; row < y_h; row++) {
            for (size_t col = 0; col < y_w; col++)
                y_base[row * y_bpr + col] = (col < y_w / 2u) ? 210u : 45u;
        }
        for (size_t row = 0; row < uv_h; row++) {
            for (size_t col = 0; col < uv_w * 2u; col++)
                uv_base[row * uv_bpr + col] = 128u;
        }
        rt_state.upload_called = true;
        IOSurfaceUnlock(ios, 0, NULL);
    }
}

static void rt_encode_completed_cb(UNUSED struct virgl_video_codec *codec,
                                   UNUSED const struct virgl_video_dma_buf *src_buf,
                                   UNUSED const struct virgl_video_dma_buf *ref_buf,
                                   unsigned num_coded_bufs,
                                   const void * const *coded_bufs,
                                   const unsigned *coded_sizes)
{
    size_t total = 0, pos = 0;

    if (!num_coded_bufs || !coded_bufs || !coded_sizes)
        return;
    for (unsigned i = 0; i < num_coded_bufs; i++)
        total += coded_sizes[i];
    if (total == 0)
        return;

    free(rt_state.encoded_annexb);
    rt_state.encoded_annexb = malloc(total);
    if (!rt_state.encoded_annexb)
        return;
    for (unsigned i = 0; i < num_coded_bufs; i++) {
        memcpy(rt_state.encoded_annexb + pos, coded_bufs[i], coded_sizes[i]);
        pos += coded_sizes[i];
    }
    rt_state.encoded_len = total;
}

static void rt_decode_completed_cb(UNUSED struct virgl_video_codec *codec,
                                   const struct virgl_video_dma_buf *dmabuf)
{
    IOSurfaceRef ios;

    if (!dmabuf || !dmabuf->iosurface)
        return;

    ios = (IOSurfaceRef)dmabuf->iosurface;
    if (IOSurfaceLock(ios, kIOSurfaceLockReadOnly, NULL) == kIOReturnSuccess) {
        const uint8_t *y_base = (const uint8_t *)IOSurfaceGetBaseAddressOfPlane(ios, 0);
        size_t y_bpr = IOSurfaceGetBytesPerRowOfPlane(ios, 0);
        size_t y_w = IOSurfaceGetWidthOfPlane(ios, 0);
        size_t y_h = IOSurfaceGetHeightOfPlane(ios, 0);
        const uint8_t *uv_base = (const uint8_t *)IOSurfaceGetBaseAddressOfPlane(ios, 1);
        size_t uv_bpr = IOSurfaceGetBytesPerRowOfPlane(ios, 1);

        if (y_base && uv_base && y_w >= 128u && y_h >= 128u) {
            rt_state.decoded_w = (uint32_t)y_w;
            rt_state.decoded_h = (uint32_t)y_h;
            rt_state.left_luma = y_base[64u * y_bpr + 32u];
            rt_state.right_luma = y_base[64u * y_bpr + 96u];
            rt_state.mid_cb = uv_base[32u * uv_bpr + 64u];
            rt_state.mid_cr = uv_base[32u * uv_bpr + 65u];
            rt_state.decode_called = true;
        }
        IOSurfaceUnlock(ios, kIOSurfaceLockReadOnly, NULL);
    }
}

static bool rbsp_has_more_data(const struct vt_ebsp_reader *r)
{
    struct vt_ebsp_reader probe = *r;
    size_t idx = 0;
    size_t last_one = 0;
    bool saw_one = false;

    while (!probe.eof) {
        uint32_t bit = vt_ebsp_get_bit(&probe);
        if (probe.eof)
            break;
        if (bit) {
            last_one = idx;
            saw_one = true;
        }
        idx++;
    }
    return saw_one && last_one > 0;
}

static void skip_h264_scaling_list(struct vt_ebsp_reader *r, unsigned size)
{
    int32_t last_scale = 8;
    int32_t next_scale = 8;

    for (unsigned j = 0; j < size && !r->eof; j++) {
        if (next_scale != 0) {
            int32_t delta = vt_ebsp_get_se(r);
            next_scale = (last_scale + delta + 256) % 256;
        }
        last_scale = (next_scale == 0) ? last_scale : next_scale;
    }
}

static void populate_h264_desc_from_encoded_annexb(const uint8_t *annexb,
                                                   size_t annexb_len,
                                                   struct virgl_h264_picture_desc *out_desc,
                                                   uint32_t *out_coded_w,
                                                   uint32_t *out_coded_h,
                                                   uint8_t **out_vcl_avcc,
                                                   size_t *out_vcl_len)
{
    uint8_t *lp_buf = NULL;
    size_t lp_len = 0, lp_cap = 0;
    size_t off = 0;

    if (out_vcl_avcc)
        *out_vcl_avcc = NULL;
    if (out_vcl_len)
        *out_vcl_len = 0;

    memset(out_desc, 0, sizeof(*out_desc));
    out_desc->base.profile = PIPE_VIDEO_PROFILE_MPEG4_AVC_HIGH;
    out_desc->pps.sps.frame_mbs_only_flag = 1;
    out_desc->pps.sps.direct_8x8_inference_flag = 1;
    out_desc->num_ref_frames = 2;

    if (vt_annexb_to_length_prefixed(annexb, annexb_len,
                                     &lp_buf, &lp_len, &lp_cap,
                                     VT_MAX_BITSTREAM_BYTES) != 0)
        return;

    while (off + 4u <= lp_len) {
        uint32_t nlen = ((uint32_t)lp_buf[off] << 24) |
                        ((uint32_t)lp_buf[off + 1u] << 16) |
                        ((uint32_t)lp_buf[off + 2u] << 8) |
                        (uint32_t)lp_buf[off + 3u];
        const uint8_t *nalu = lp_buf + off + 4u;
        uint8_t ntype;

        off += 4u;
        if (nlen == 0 || nlen > lp_len - off)
            break;
        off += nlen;
        ntype = nalu[0] & 0x1fu;

        if (ntype == 7u && nlen > 4u) {
            struct vt_ebsp_reader r;
            uint32_t prof;

            vt_ebsp_reader_init(&r, nalu + 1u, nlen - 1u);
            prof = vt_ebsp_get_u(&r, 8u);
            (void)vt_ebsp_get_u(&r, 8u);
            out_desc->pps.sps.level_idc = (uint8_t)vt_ebsp_get_u(&r, 8u);
            (void)vt_ebsp_get_ue(&r);
            if (prof == 100u || prof == 110u || prof == 122u || prof == 244u) {
                uint32_t cf = vt_ebsp_get_ue(&r);
                out_desc->pps.sps.chroma_format_idc = (uint8_t)cf;
                if (cf == 3u)
                    (void)vt_ebsp_get_bit(&r);
                out_desc->pps.sps.bit_depth_luma_minus8 = (uint8_t)vt_ebsp_get_ue(&r);
                out_desc->pps.sps.bit_depth_chroma_minus8 = (uint8_t)vt_ebsp_get_ue(&r);
                (void)vt_ebsp_get_bit(&r);
                if (vt_ebsp_get_bit(&r)) {
                    unsigned count = (cf != 3u) ? 8u : 12u;
                    for (unsigned si = 0; si < count && !r.eof; si++) {
                        if (vt_ebsp_get_bit(&r))
                            skip_h264_scaling_list(&r, si < 6u ? 16u : 64u);
                    }
                }
            }
            out_desc->pps.sps.log2_max_frame_num_minus4 = (uint8_t)vt_ebsp_get_ue(&r);
            out_desc->pps.sps.pic_order_cnt_type = (uint8_t)vt_ebsp_get_ue(&r);
            if (out_desc->pps.sps.pic_order_cnt_type == 0u)
                out_desc->pps.sps.log2_max_pic_order_cnt_lsb_minus4 = (uint8_t)vt_ebsp_get_ue(&r);
            out_desc->pps.sps.max_num_ref_frames = (uint8_t)vt_ebsp_get_ue(&r);
            (void)vt_ebsp_get_bit(&r);
            {
                uint32_t mbw = vt_ebsp_get_ue(&r) + 1u;
                uint32_t mbh = vt_ebsp_get_ue(&r) + 1u;
                if (!r.eof && mbw > 0 && mbh > 0) {
                    if (out_coded_w)
                        *out_coded_w = mbw * 16u;
                    if (out_coded_h)
                        *out_coded_h = mbh * 16u;
                }
            }
        } else if (ntype == 8u && nlen > 1u) {
            struct vt_ebsp_reader r;

            vt_ebsp_reader_init(&r, nalu + 1u, nlen - 1u);
            (void)vt_ebsp_get_ue(&r);
            (void)vt_ebsp_get_ue(&r);
            out_desc->pps.entropy_coding_mode_flag = (uint8_t)vt_ebsp_get_bit(&r);
            out_desc->pps.bottom_field_pic_order_in_frame_present_flag = (uint8_t)vt_ebsp_get_bit(&r);
            (void)vt_ebsp_get_ue(&r);
            out_desc->num_ref_idx_l0_active_minus1 = (uint8_t)vt_ebsp_get_ue(&r);
            out_desc->num_ref_idx_l1_active_minus1 = (uint8_t)vt_ebsp_get_ue(&r);
            out_desc->pps.weighted_pred_flag = (uint8_t)vt_ebsp_get_bit(&r);
            out_desc->pps.weighted_bipred_idc = (uint8_t)vt_ebsp_get_u(&r, 2u);
            out_desc->pps.pic_init_qp_minus26 = (int8_t)vt_ebsp_get_se(&r);
            out_desc->pps.pic_init_qs_minus26 = (int8_t)vt_ebsp_get_se(&r);
            out_desc->pps.chroma_qp_index_offset = (int8_t)vt_ebsp_get_se(&r);
            out_desc->pps.deblocking_filter_control_present_flag = (uint8_t)vt_ebsp_get_bit(&r);
            out_desc->pps.constrained_intra_pred_flag = (uint8_t)vt_ebsp_get_bit(&r);
            out_desc->pps.redundant_pic_cnt_present_flag = (uint8_t)vt_ebsp_get_bit(&r);
            if (rbsp_has_more_data(&r)) {
                out_desc->pps.transform_8x8_mode_flag = (uint8_t)vt_ebsp_get_bit(&r);
                if (vt_ebsp_get_bit(&r)) {
                    unsigned count = 6u + (out_desc->pps.transform_8x8_mode_flag ? 2u : 0u);
                    for (unsigned si = 0; si < count && !r.eof; si++) {
                        if (vt_ebsp_get_bit(&r))
                            skip_h264_scaling_list(&r, si < 6u ? 16u : 64u);
                    }
                }
                if (!r.eof)
                    out_desc->pps.second_chroma_qp_index_offset = (int8_t)vt_ebsp_get_se(&r);
            } else {
                out_desc->pps.second_chroma_qp_index_offset = out_desc->pps.chroma_qp_index_offset;
            }
        }
    }

    (void)vt_strip_inband_param_sets(false, lp_buf, &lp_len);
    *out_vcl_avcc = lp_buf;
    *out_vcl_len = lp_len;
}

static bool test_apple_videotoolbox_roundtrip(void)
{
    struct virgl_video_callbacks cbs = {
        .decode_completed = rt_decode_completed_cb,
        .encode_upload_picture = rt_encode_upload_cb,
        .encode_completed = rt_encode_completed_cb,
    };
    struct virgl_video_create_codec_args enc_args = {
        .profile = PIPE_VIDEO_PROFILE_MPEG4_AVC_HIGH,
        .entrypoint = PIPE_VIDEO_ENTRYPOINT_ENCODE,
        .chroma_format = PIPE_VIDEO_CHROMA_FORMAT_420,
        .level = 41u,
        .width = 128u,
        .height = 128u,
        .max_references = 2u,
    };
    struct virgl_video_create_codec_args dec_args = enc_args;
    struct virgl_video_create_buffer_args buf_args = {
        .format = PIPE_FORMAT_NV12,
        .width = 128u,
        .height = 128u,
        .interlaced = false,
    };
    struct virgl_video_codec *enc_codec, *dec_codec;
    struct virgl_video_buffer *src_buf, *dst_buf;
    union virgl_picture_desc enc_desc, dec_desc;
    uint8_t *vcl_avcc = NULL;
    size_t vcl_avcc_len = 0;

    if (!VTIsHardwareDecodeSupported(kCMVideoCodecType_H264)) {
        puts("SKIP: VTIsHardwareDecodeSupported(H264) unavailable on headless VM runner");
        return true;
    }

    memset(&rt_state, 0, sizeof(rt_state));
    CHECK(virgl_video_init(-1, &cbs, 0u) == 0, "init virgl_video_vt for roundtrip");

    enc_codec = virgl_video_create_codec(&enc_args);
    src_buf = virgl_video_create_buffer(&buf_args);
    CHECK(enc_codec && src_buf, "create H.264 encoder and NV12 source buffer");

    memset(&enc_desc, 0, sizeof(enc_desc));
    enc_desc.h264_enc.base.profile = PIPE_VIDEO_PROFILE_MPEG4_AVC_HIGH;
    enc_desc.h264_enc.base.entry_point = PIPE_VIDEO_ENTRYPOINT_ENCODE;
    enc_desc.h264_enc.rate_ctrl[0].rate_ctrl_method = PIPE_H2645_ENC_RATE_CONTROL_METHOD_CONSTANT;
    enc_desc.h264_enc.rate_ctrl[0].target_bitrate = 2000000u;
    enc_desc.h264_enc.rate_ctrl[0].frame_rate_num = 30u;
    enc_desc.h264_enc.rate_ctrl[0].frame_rate_den = 1u;
    enc_desc.h264_enc.pic_ctrl.enc_cabac_enable = 1u;
    enc_desc.h264_enc.intra_idr_period = 30u;
    enc_desc.h264_enc.quant_i_frames = 20u;
    enc_desc.h264_enc.picture_type = PIPE_H2645_ENC_PICTURE_TYPE_IDR;

    CHECK(virgl_video_begin_frame(enc_codec, src_buf) == 0, "encode begin_frame");
    CHECK(virgl_video_encode_bitstream(enc_codec, src_buf, &enc_desc) == 0, "encode_bitstream");
    CHECK(virgl_video_end_frame(enc_codec, src_buf) == 0, "encode end_frame");
    CHECK(rt_state.upload_called && rt_state.encoded_annexb && rt_state.encoded_len > 16u,
          "VTCompressionSession produced Annex-B H.264 bitstream");

    uint32_t dec_coded_w = 128u;
    uint32_t dec_coded_h = 128u;
    memset(&dec_desc, 0, sizeof(dec_desc));
    populate_h264_desc_from_encoded_annexb(rt_state.encoded_annexb, rt_state.encoded_len,
                                           &dec_desc.h264, &dec_coded_w, &dec_coded_h,
                                           &vcl_avcc, &vcl_avcc_len);
    CHECK(vcl_avcc && vcl_avcc_len > 4u, "extracted VCL IDR slice without encoder SPS/PPS");

    dec_args.entrypoint = PIPE_VIDEO_ENTRYPOINT_BITSTREAM;
    dec_args.width = dec_coded_w;
    dec_args.height = dec_coded_h;
    dec_codec = virgl_video_create_codec(&dec_args);
    buf_args.width = dec_coded_w;
    buf_args.height = dec_coded_h;
    dst_buf = virgl_video_create_buffer(&buf_args);
    CHECK(dec_codec && dst_buf, "create H.264 decoder and NV12 target buffer");

    {
        const void *slice_ptrs[16];
        unsigned slice_sizes[16];
        unsigned num_slices = 0;
        size_t off = 0;

        while (off + 4u <= vcl_avcc_len && num_slices < 16u) {
            uint32_t nlen = ((uint32_t)vcl_avcc[off] << 24) |
                            ((uint32_t)vcl_avcc[off + 1u] << 16) |
                            ((uint32_t)vcl_avcc[off + 2u] << 8) |
                            (uint32_t)vcl_avcc[off + 3u];
            const uint8_t *nalu = vcl_avcc + off + 4u;

            off += 4u;
            if (nlen == 0 || nlen > vcl_avcc_len - off)
                break;
            off += nlen;
            if ((nalu[0] & 0x1fu) >= 1u && (nalu[0] & 0x1fu) <= 5u) {
                slice_ptrs[num_slices] = nalu;
                slice_sizes[num_slices] = nlen;
                num_slices++;
            }
        }

        CHECK(num_slices > 0, "found at least one VCL IDR slice NALU");
        CHECK(virgl_video_begin_frame(dec_codec, dst_buf) == 0, "decode begin_frame");
        CHECK(virgl_video_decode_bitstream(dec_codec, dst_buf, &dec_desc,
                                           num_slices, slice_ptrs, slice_sizes) == 0,
              "decode_bitstream raw VCL IDR slice");
        CHECK(virgl_video_end_frame(dec_codec, dst_buf) == 0, "decode end_frame");
    }

    CHECK(rt_state.decode_called &&
          rt_state.decoded_w == dec_coded_w && rt_state.decoded_h == dec_coded_h &&
          rt_state.left_luma > 170u && rt_state.right_luma < 85u &&
          rt_state.mid_cb >= 110u && rt_state.mid_cb <= 146u &&
          rt_state.mid_cr >= 110u && rt_state.mid_cr <= 146u,
          "VTDecompressionSession decoded synthesized SPS/PPS + IDR slice with accurate NV12 pixels");

    free(vcl_avcc);
    free(rt_state.encoded_annexb);
    rt_state.encoded_annexb = NULL;
    virgl_video_destroy_codec(dec_codec);
    virgl_video_destroy_buffer(dst_buf);
    virgl_video_destroy_codec(enc_codec);
    virgl_video_destroy_buffer(src_buf);
    virgl_video_destroy();

    puts("PASS: hardware VTCompressionSession -> Annex-B -> synthesized SPS/PPS -> VTDecompressionSession 128x128 NV12 roundtrip");
    return true;
}
#endif
#endif

int main(void)
{
    bool ok = true;

    ok = ok && test_mesa_26_3_enum_sync();
    ok = ok && test_rbsp_ebsp_roundtrip();
    ok = ok && test_h264_param_set_synthesis();
    ok = ok && test_hevc_param_set_synthesis();
    ok = ok && test_framing_and_untrusted_bounds();
#ifndef VT_SYNTAX_TEST_ONLY
    ok = ok && test_caps_and_resource_limits();
#ifdef __APPLE__
    ok = ok && test_apple_videotoolbox_roundtrip();
#endif
#endif
    return ok ? 0 : 1;
}
