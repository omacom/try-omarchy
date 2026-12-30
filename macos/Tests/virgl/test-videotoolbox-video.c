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
#include "vrend/virgl_video_vt_syntax_av1.h"

#if defined(__APPLE__) && !defined(VT_SYNTAX_TEST_ONLY)
#include <IOSurface/IOSurface.h>
#include <OpenGL/OpenGL.h>
#include <VideoToolbox/VideoToolbox.h>
#endif

#define CHECK(cond, msg) do { \
    if (!(cond)) { \
        fprintf(stderr, "FAIL: %s (line %d)\n", (msg), __LINE__); \
        return false; \
    } \
} while (0)

#define CHECK_GOTO(cond, msg, label) do { \
    if (!(cond)) { \
        fprintf(stderr, "FAIL: %s (line %d)\n", (msg), __LINE__); \
        goto label; \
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
        CHECK_GOTO(vt_ebsp_get_se(&r) == -INT32_MAX && !r.eof,
              "se(v) decodes UINT32_MAX - 1 to -INT32_MAX", out_rbsp_check);
        vt_rbsp_init(&w, rbsp, sizeof(rbsp));
        vt_rbsp_put_u(&w, 1u, 33u);
        CHECK_GOTO(w.overflow, "vt_rbsp_put_u rejects num_bits > 32 via overflow", out_rbsp_check);
    }

    puts("PASS: RBSP->EBSP 0x000003 emulation prevention and EBSP Exp-Golomb reader roundtrip");
    return true;
out_rbsp_check:
    return false;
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
    bool ok = false;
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
    CHECK_GOTO(vt_rbsp_to_ebsp_nalu(&slice_hdr, 1u, slice_rbsp, vt_rbsp_byte_len(&w),
                                    slice_ebsp, sizeof(slice_ebsp), &slice_ebsp_len) == 0,
               "build synthetic H.264 IDR slice", out);
    CHECK_GOTO(vt_annexb_to_length_prefixed(slice_ebsp, slice_ebsp_len,
                                            &avcc_buf, &avcc_len, &avcc_cap,
                                            VT_MAX_BITSTREAM_BYTES) == 0,
               "frame synthetic H.264 IDR slice as AVCC", out);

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

    CHECK_GOTO(vt_synthesize_h264_param_sets(&desc,
                                             PIPE_VIDEO_PROFILE_MPEG4_AVC_MAIN,
                                             0u, 1920u, 1080u, 2u,
                                             avcc_buf, avcc_len, &ps) == 0,
               "synthesize H.264 SPS and PPS", out);

    CHECK_GOTO(ps.is_idr, "detected IDR VCL slice", out);
    CHECK_GOTO(ps.slice_pps_id == 2u, "parsed slice_pps_id == 2", out);
    CHECK_GOTO(ps.profile_idc == 100u, "upgraded profile_idc to High (100)", out);
    CHECK_GOTO(ps.sps[0] == 0x67u && ps.pps[0] == 0x68u, "SPS 0x67 and PPS 0x68 headers", out);

    vt_ebsp_reader_init(&r, ps.sps + 1u, ps.sps_len - 1u);
    CHECK_GOTO(vt_ebsp_get_u(&r, 8u) == 100u, "SPS profile_idc == 100", out);
    CHECK_GOTO(vt_ebsp_get_u(&r, 8u) == 0u, "SPS constraint flags", out);
    CHECK_GOTO(vt_ebsp_get_u(&r, 8u) >= 41u, "SPS inferred level_idc >= 41 for 1080p", out);
    CHECK_GOTO(vt_ebsp_get_ue(&r) == 0u, "SPS id == 0", out);
    CHECK_GOTO(vt_ebsp_get_ue(&r) == 1u, "SPS chroma_format_idc == 1", out);
    CHECK_GOTO(vt_ebsp_get_ue(&r) == 0u, "SPS bit_depth_luma_minus8 == 0", out);
    CHECK_GOTO(vt_ebsp_get_ue(&r) == 0u, "SPS bit_depth_chroma_minus8 == 0", out);
    CHECK_GOTO(vt_ebsp_get_bit(&r) == 0u, "SPS qpprime_y_zero_transform_bypass == 0", out);
    CHECK_GOTO(vt_ebsp_get_bit(&r) == 0u, "SPS seq_scaling_matrix_present_flag == 0", out);
    CHECK_GOTO(vt_ebsp_get_ue(&r) == 4u, "SPS log2_max_frame_num_minus4 == 4", out);
    CHECK_GOTO(vt_ebsp_get_ue(&r) == 0u, "SPS pic_order_cnt_type == 0", out);
    CHECK_GOTO(vt_ebsp_get_ue(&r) == 5u, "SPS log2_max_pic_order_cnt_lsb_minus4 == 5", out);
    CHECK_GOTO(vt_ebsp_get_ue(&r) == 4u, "SPS max_num_ref_frames == 4", out);
    CHECK_GOTO(vt_ebsp_get_bit(&r) == 1u, "SPS gaps_in_frame_num_value_allowed == 1", out);
    CHECK_GOTO(vt_ebsp_get_ue(&r) == 119u, "SPS pic_width_in_mbs_minus1 == 119", out);
    CHECK_GOTO(vt_ebsp_get_ue(&r) == 67u, "SPS pic_height_in_map_units_minus1 == 67", out);
    CHECK_GOTO(vt_ebsp_get_bit(&r) == 1u, "SPS frame_mbs_only_flag == 1", out);
    CHECK_GOTO(vt_ebsp_get_bit(&r) == 1u, "SPS direct_8x8_inference_flag == 1", out);
    CHECK_GOTO(vt_ebsp_get_bit(&r) == 1u, "SPS frame_cropping_flag == 1", out);
    CHECK_GOTO(vt_ebsp_get_ue(&r) == 0u, "SPS crop_left == 0", out);
    CHECK_GOTO(vt_ebsp_get_ue(&r) == 0u, "SPS crop_right == 0", out);
    CHECK_GOTO(vt_ebsp_get_ue(&r) == 0u, "SPS crop_top == 0", out);
    CHECK_GOTO(vt_ebsp_get_ue(&r) == 4u, "SPS crop_bottom == 4 (1088 -> 1080)", out);
    CHECK_GOTO(!r.eof, "SPS parsed cleanly", out);

    vt_ebsp_reader_init(&r, ps.pps + 1u, ps.pps_len - 1u);
    CHECK_GOTO(vt_ebsp_get_ue(&r) == 2u, "PPS pic_parameter_set_id == 2", out);
    CHECK_GOTO(vt_ebsp_get_ue(&r) == 0u, "PPS seq_parameter_set_id == 0", out);
    CHECK_GOTO(vt_ebsp_get_bit(&r) == 1u, "PPS entropy_coding_mode_flag == 1", out);
    CHECK_GOTO(vt_ebsp_get_bit(&r) == 0u, "PPS bottom_field_pic_order == 0", out);
    CHECK_GOTO(vt_ebsp_get_ue(&r) == 0u, "PPS num_slice_groups_minus1 forced to 0", out);
    CHECK_GOTO(vt_ebsp_get_ue(&r) == 3u, "PPS num_ref_idx_l0_default_active_minus1 == 3", out);
    CHECK_GOTO(vt_ebsp_get_ue(&r) == 1u, "PPS num_ref_idx_l1_default_active_minus1 == 1", out);
    CHECK_GOTO(vt_ebsp_get_bit(&r) == 0u, "PPS weighted_pred_flag == 0", out);
    CHECK_GOTO(vt_ebsp_get_u(&r, 2u) == 0u, "PPS weighted_bipred_idc == 0", out);
    CHECK_GOTO(vt_ebsp_get_se(&r) == -2, "PPS pic_init_qp_minus26 == -2", out);
    CHECK_GOTO(vt_ebsp_get_se(&r) == 0, "PPS pic_init_qs_minus26 == 0", out);
    CHECK_GOTO(vt_ebsp_get_se(&r) == 1, "PPS chroma_qp_index_offset == 1", out);
    CHECK_GOTO(vt_ebsp_get_bit(&r) == 1u, "PPS deblocking_filter_control_present_flag == 1", out);
    CHECK_GOTO(vt_ebsp_get_bit(&r) == 0u, "PPS constrained_intra_pred_flag == 0", out);
    CHECK_GOTO(vt_ebsp_get_bit(&r) == 0u, "PPS redundant_pic_cnt_present_flag == 0", out);
    CHECK_GOTO(vt_ebsp_get_bit(&r) == 1u, "PPS transform_8x8_mode_flag == 1", out);
    CHECK_GOTO(vt_ebsp_get_bit(&r) == 1u, "PPS pic_scaling_matrix_present_flag == 1", out);

    for (unsigned m = 0; m < 6u; m++) {
        uint8_t zz[16];
        CHECK_GOTO(vt_ebsp_get_bit(&r) == 1u, "PPS 4x4 scaling list present", out);
        decode_h264_scaling_list(&r, zz, 16u);
        CHECK_GOTO(zz[0] == desc.pps.ScalingList4x4[m][0] &&
                   zz[1] == desc.pps.ScalingList4x4[m][1] &&
                   zz[2] == desc.pps.ScalingList4x4[m][4] &&
                   zz[3] == desc.pps.ScalingList4x4[m][8] &&
                   zz[15] == desc.pps.ScalingList4x4[m][15],
                   "PPS 4x4 raster-to-zigzag scaling list exact match", out);
    }
    for (unsigned m = 0; m < 2u; m++) {
        uint8_t zz[64];
        CHECK_GOTO(vt_ebsp_get_bit(&r) == 1u, "PPS 8x8 scaling list present", out);
        decode_h264_scaling_list(&r, zz, 64u);
        CHECK_GOTO(zz[0] == desc.pps.ScalingList8x8[m][0] &&
                   zz[1] == desc.pps.ScalingList8x8[m][1] &&
                   zz[2] == desc.pps.ScalingList8x8[m][8] &&
                   zz[3] == desc.pps.ScalingList8x8[m][16] &&
                   zz[63] == desc.pps.ScalingList8x8[m][63],
                   "PPS 8x8 raster-to-zigzag scaling list exact match", out);
    }

    CHECK_GOTO(vt_ebsp_get_se(&r) == -3, "PPS second_chroma_qp_index_offset == -3", out);
    CHECK_GOTO(!r.eof, "PPS parsed cleanly", out);

    desc.pps.sps.frame_mbs_only_flag = 0;
    desc.pps.num_ref_idx_l0_default_active_minus1 = 5;
    desc.pps.num_ref_idx_l1_default_active_minus1 = 4;
    CHECK_GOTO(vt_synthesize_h264_param_sets(&desc,
                                             PIPE_VIDEO_PROFILE_MPEG4_AVC_MAIN,
                                             0u, 1920u, 1080u, 2u,
                                             avcc_buf, avcc_len, &ps) == 0,
               "synthesize H.264 SPS/PPS with frame_mbs_only_flag=0 and PPS ref defaults", out);

    vt_ebsp_reader_init(&r, ps.sps + 1u, ps.sps_len - 1u);
    (void)vt_ebsp_get_u(&r, 8u);
    (void)vt_ebsp_get_u(&r, 8u);
    (void)vt_ebsp_get_u(&r, 8u);
    (void)vt_ebsp_get_ue(&r);
    (void)vt_ebsp_get_ue(&r);
    (void)vt_ebsp_get_ue(&r);
    (void)vt_ebsp_get_ue(&r);
    (void)vt_ebsp_get_bit(&r);
    (void)vt_ebsp_get_bit(&r);
    (void)vt_ebsp_get_ue(&r);
    (void)vt_ebsp_get_ue(&r);
    (void)vt_ebsp_get_ue(&r);
    (void)vt_ebsp_get_ue(&r);
    (void)vt_ebsp_get_bit(&r);
    (void)vt_ebsp_get_ue(&r);
    CHECK_GOTO(vt_ebsp_get_ue(&r) == 33u, "SPS pic_height_in_map_units_minus1 == 33 for frame_mbs_only=0", out);
    CHECK_GOTO(vt_ebsp_get_bit(&r) == 0u, "SPS frame_mbs_only_flag == 0 honored", out);
    CHECK_GOTO(vt_ebsp_get_bit(&r) == 0u, "SPS mb_adaptive_frame_field_flag == 0", out);
    CHECK_GOTO(!r.eof, "SPS frame_mbs_only=0 parsed cleanly", out);

    vt_ebsp_reader_init(&r, ps.pps + 1u, ps.pps_len - 1u);
    (void)vt_ebsp_get_ue(&r);
    (void)vt_ebsp_get_ue(&r);
    (void)vt_ebsp_get_bit(&r);
    (void)vt_ebsp_get_bit(&r);
    (void)vt_ebsp_get_ue(&r);
    CHECK_GOTO(vt_ebsp_get_ue(&r) == 5u, "PPS num_ref_idx_l0_default_active_minus1 takes precedence over desc", out);
    CHECK_GOTO(vt_ebsp_get_ue(&r) == 4u, "PPS num_ref_idx_l1_default_active_minus1 takes precedence over desc", out);
    CHECK_GOTO(!r.eof, "PPS ref defaults parsed cleanly", out);

    puts("PASS: H.264 SPS/PPS synthesis handles slice_pps_id, High profile upgrade, zigzag scaling lists, frame_mbs_only_flag, and PPS ref defaults");
    ok = true;
out:
    free(avcc_buf);
    return ok;
}

static bool test_hevc_param_set_synthesis(void)
{
    bool ok = false;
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
    CHECK_GOTO(vt_rbsp_to_ebsp_nalu(slice_hdr, 2u, slice_rbsp, vt_rbsp_byte_len(&w),
                                    slice_ebsp, sizeof(slice_ebsp), &slice_ebsp_len) == 0,
               "build synthetic HEVC TRAIL_R slice", out);
    CHECK_GOTO(vt_annexb_to_length_prefixed(slice_ebsp, slice_ebsp_len,
                                            &hvcc_buf, &hvcc_len, &hvcc_cap,
                                            VT_MAX_BITSTREAM_BYTES) == 0,
               "frame synthetic HEVC slice as HVCC", out);

    CHECK_GOTO(vt_synthesize_hevc_param_sets(&desc,
                                             PIPE_VIDEO_PROFILE_HEVC_MAIN,
                                             153u, 1920u, 1080u, 4u,
                                             hvcc_buf, hvcc_len,
                                             &rps_state, &ps) == 0,
               "synthesize HEVC VPS, SPS, and PPS", out);

    CHECK_GOTO(!ps.is_irap, "non-IRAP TRAIL_R slice detected", out);
    CHECK_GOTO(ps.slice_pps_id == 3u, "parsed HEVC slice_pps_id == 3", out);
    CHECK_GOTO(ps.st_rps_updated && ps.updated_st_rps_idx == 1u,
               "reconstructed st_rps[1] from DPB", out);
    CHECK_GOTO(rps_state.sets[1].valid &&
               rps_state.sets[1].num_negative_pics == 2u &&
               rps_state.sets[1].delta_poc_s0_minus1[0] == 1u &&
               rps_state.sets[1].delta_poc_s0_minus1[1] == 1u &&
               rps_state.sets[1].used_by_curr_pic_s0_flag[0] == 1u &&
               rps_state.sets[1].used_by_curr_pic_s0_flag[1] == 1u &&
               rps_state.sets[1].num_positive_pics == 1u &&
               rps_state.sets[1].delta_poc_s1_minus1[0] == 3u &&
               rps_state.sets[1].used_by_curr_pic_s1_flag[0] == 1u,
               "HEVC DPB POC deltas match ITU-T H.265 7.3.7", out);
    CHECK_GOTO(ps.vps[0] == 0x40u && ps.vps[1] == 0x01u &&
               ps.sps[0] == 0x42u && ps.sps[1] == 0x01u &&
               ps.pps[0] == 0x44u && ps.pps[1] == 0x01u,
               "HEVC VPS/SPS/PPS 2-byte NALU headers", out);

    vt_ebsp_reader_init(&r, ps.pps + 2u, ps.pps_len - 2u);
    CHECK_GOTO(vt_ebsp_get_ue(&r) == 3u, "HEVC PPS pps_pic_parameter_set_id == 3", out);
    CHECK_GOTO(vt_ebsp_get_ue(&r) == 0u, "HEVC PPS pps_seq_parameter_set_id == 0", out);
    CHECK_GOTO(vt_ebsp_get_bit(&r) == 0u, "HEVC PPS dependent_slice_segments == 0", out);
    CHECK_GOTO(vt_ebsp_get_bit(&r) == 0u, "HEVC PPS output_flag_present == 0", out);
    CHECK_GOTO(vt_ebsp_get_u(&r, 3u) == 0u, "HEVC PPS num_extra_slice_header_bits == 0", out);
    CHECK_GOTO(vt_ebsp_get_bit(&r) == 0u, "HEVC PPS sign_data_hiding == 0", out);
    CHECK_GOTO(vt_ebsp_get_bit(&r) == 0u, "HEVC PPS cabac_init_present == 0", out);
    CHECK_GOTO(vt_ebsp_get_ue(&r) == 0u, "HEVC PPS l0_default_active_minus1 == 0", out);
    CHECK_GOTO(vt_ebsp_get_ue(&r) == 0u, "HEVC PPS l1_default_active_minus1 == 0", out);
    CHECK_GOTO(vt_ebsp_get_se(&r) == 0, "HEVC PPS init_qp_minus26 == 0", out);
    CHECK_GOTO(vt_ebsp_get_bit(&r) == 0u, "HEVC PPS constrained_intra_pred == 0", out);
    CHECK_GOTO(vt_ebsp_get_bit(&r) == 0u, "HEVC PPS transform_skip == 0", out);
    CHECK_GOTO(vt_ebsp_get_bit(&r) == 0u, "HEVC PPS cu_qp_delta_enabled == 0", out);
    CHECK_GOTO(vt_ebsp_get_se(&r) == 0, "HEVC PPS cb_qp_offset == 0", out);
    CHECK_GOTO(vt_ebsp_get_se(&r) == 0, "HEVC PPS cr_qp_offset == 0", out);
    CHECK_GOTO(vt_ebsp_get_bit(&r) == 0u, "HEVC PPS slice_chroma_qp_offsets == 0", out);
    CHECK_GOTO(vt_ebsp_get_bit(&r) == 0u, "HEVC PPS weighted_pred == 0", out);
    CHECK_GOTO(vt_ebsp_get_bit(&r) == 0u, "HEVC PPS weighted_bipred == 0", out);
    CHECK_GOTO(vt_ebsp_get_bit(&r) == 0u, "HEVC PPS transquant_bypass == 0", out);
    CHECK_GOTO(vt_ebsp_get_bit(&r) == 1u, "HEVC PPS tiles_enabled_flag == 1", out);
    CHECK_GOTO(vt_ebsp_get_bit(&r) == 0u, "HEVC PPS entropy_coding_sync == 0", out);
    CHECK_GOTO(vt_ebsp_get_ue(&r) == 1u, "HEVC PPS num_tile_columns_minus1 == 1", out);
    CHECK_GOTO(vt_ebsp_get_ue(&r) == 1u, "HEVC PPS num_tile_rows_minus1 == 1", out);
    CHECK_GOTO(vt_ebsp_get_bit(&r) == 0u, "HEVC PPS uniform_spacing_flag forced to 0", out);
    CHECK_GOTO(vt_ebsp_get_ue(&r) == 14u, "HEVC PPS column_width_minus1[0] == 14", out);
    CHECK_GOTO(vt_ebsp_get_ue(&r) == 8u, "HEVC PPS row_height_minus1[0] == 8", out);
    CHECK_GOTO(vt_ebsp_get_bit(&r) == 1u, "HEVC PPS loop_filter_across_tiles == 1", out);
    CHECK_GOTO(vt_ebsp_get_bit(&r) == 0u, "HEVC PPS loop_filter_across_slices == 0", out);
    CHECK_GOTO(vt_ebsp_get_bit(&r) == 1u, "HEVC PPS deblocking_filter_control_present forced to 1", out);
    CHECK_GOTO(vt_ebsp_get_bit(&r) == 1u, "HEVC PPS deblocking_filter_override == 1", out);
    CHECK_GOTO(vt_ebsp_get_bit(&r) == 0u, "HEVC PPS deblocking_filter_disabled == 0", out);
    CHECK_GOTO(vt_ebsp_get_se(&r) == -2, "HEVC PPS beta_offset_div2 == -2", out);
    CHECK_GOTO(vt_ebsp_get_se(&r) == 3, "HEVC PPS tc_offset_div2 == 3", out);
    CHECK_GOTO(vt_ebsp_get_bit(&r) == 0u, "HEVC PPS scaling_list_data_present == 0", out);
    CHECK_GOTO(vt_ebsp_get_bit(&r) == 0u, "HEVC PPS lists_modification_present == 0", out);
    CHECK_GOTO(vt_ebsp_get_ue(&r) == 1u, "HEVC PPS log2_parallel_merge_level_minus2 == 1", out);
    CHECK_GOTO(!r.eof, "HEVC PPS parsed cleanly", out);

    desc.pps.sps.long_term_ref_pics_present_flag = 1;
    desc.pps.sps.num_long_term_ref_pics_sps = 1;
    CHECK_GOTO(vt_synthesize_hevc_param_sets(&desc,
                                             PIPE_VIDEO_PROFILE_HEVC_MAIN,
                                             153u, 1920u, 1080u, 4u,
                                             hvcc_buf, hvcc_len,
                                             &rps_state, &ps) == -1,
               "reject HEVC SPS with num_long_term_ref_pics_sps > 0", out);
    desc.pps.sps.long_term_ref_pics_present_flag = 0;
    desc.pps.sps.num_long_term_ref_pics_sps = 0;

    /* Truncated explicit short-term RPS predicting from unpopulated SPS slot 0 must fail. */
    hvcc_len = 0;
    vt_rbsp_init(&w, slice_rbsp, sizeof(slice_rbsp));
    vt_rbsp_put_bit(&w, 1u);
    vt_rbsp_put_ue(&w, 3u);
    vt_rbsp_put_ue(&w, 1u);
    vt_rbsp_put_u(&w, 4u, 8u);
    vt_rbsp_put_bit(&w, 0u);
    vt_rbsp_put_bit(&w, 1u);
    vt_rbsp_put_ue(&w, 1u);
    vt_rbsp_trailing_bits(&w);
    CHECK_GOTO(vt_rbsp_to_ebsp_nalu(slice_hdr, 2u, slice_rbsp, vt_rbsp_byte_len(&w),
                                    slice_ebsp, sizeof(slice_ebsp), &slice_ebsp_len) == 0,
               "build synthetic HEVC truncated explicit-RPS-pred slice", out);
    CHECK_GOTO(vt_annexb_to_length_prefixed(slice_ebsp, slice_ebsp_len,
                                            &hvcc_buf, &hvcc_len, &hvcc_cap,
                                            VT_MAX_BITSTREAM_BYTES) == 0,
               "frame synthetic HEVC truncated explicit-RPS-pred slice", out);
    CHECK_GOTO(vt_synthesize_hevc_param_sets(&desc,
                                             PIPE_VIDEO_PROFILE_HEVC_MAIN,
                                             153u, 1920u, 1080u, 4u,
                                             hvcc_buf, hvcc_len,
                                             &rps_state, &ps) == -1,
               "reject truncated HEVC explicit short-term RPS predicting from unpopulated SPS slot", out);

    puts("PASS: HEVC VPS/SPS/PPS synthesis handles slice_pps_id, deblocking control, explicit tiles, scaling lists, DPB st_ref_pic_set, and LTR/RPS validation");
    ok = true;
out:
    free(hvcc_buf);
    return ok;
}

static bool parse_synthesized_hevc_sps_st_rps(const uint8_t *sps_nalu,
                                              size_t sps_len,
                                              unsigned target_idx,
                                              unsigned *out_n0,
                                              unsigned *out_n1,
                                              int64_t *out_s0,
                                              int64_t *out_s1)
{
    struct vt_ebsp_reader r;
    uint32_t chroma_idc, num_st_rps;

    if (!sps_nalu || sps_len <= 2u)
        return false;

    vt_ebsp_reader_init(&r, sps_nalu + 2u, sps_len - 2u);
    (void)vt_ebsp_get_u(&r, 4u);
    (void)vt_ebsp_get_u(&r, 3u);
    (void)vt_ebsp_get_bit(&r);
    /* profile_tier_level(1, 0): 96 bits total */
    (void)vt_ebsp_get_u(&r, 32u);
    (void)vt_ebsp_get_u(&r, 32u);
    (void)vt_ebsp_get_u(&r, 32u);
    (void)vt_ebsp_get_ue(&r);
    chroma_idc = vt_ebsp_get_ue(&r);
    if (chroma_idc == 3u)
        (void)vt_ebsp_get_bit(&r);
    (void)vt_ebsp_get_ue(&r);
    (void)vt_ebsp_get_ue(&r);
    if (vt_ebsp_get_bit(&r)) {
        (void)vt_ebsp_get_ue(&r);
        (void)vt_ebsp_get_ue(&r);
        (void)vt_ebsp_get_ue(&r);
        (void)vt_ebsp_get_ue(&r);
    }
    (void)vt_ebsp_get_ue(&r);
    (void)vt_ebsp_get_ue(&r);
    (void)vt_ebsp_get_ue(&r);
    (void)vt_ebsp_get_bit(&r);
    (void)vt_ebsp_get_ue(&r);
    (void)vt_ebsp_get_ue(&r);
    (void)vt_ebsp_get_ue(&r);
    (void)vt_ebsp_get_ue(&r);
    (void)vt_ebsp_get_ue(&r);
    (void)vt_ebsp_get_ue(&r);
    (void)vt_ebsp_get_ue(&r);
    (void)vt_ebsp_get_ue(&r);
    (void)vt_ebsp_get_ue(&r);
    if (vt_ebsp_get_bit(&r))
        return false;
    (void)vt_ebsp_get_bit(&r);
    (void)vt_ebsp_get_bit(&r);
    if (vt_ebsp_get_bit(&r))
        return false;

    num_st_rps = vt_ebsp_get_ue(&r);
    if (r.eof || target_idx >= num_st_rps)
        return false;

    for (unsigned idx = 0; idx <= target_idx; idx++) {
        uint32_t n0, n1;
        int64_t acc = 0;

        if (idx > 0u && vt_ebsp_get_bit(&r) != 0u)
            return false;
        n0 = vt_ebsp_get_ue(&r);
        n1 = vt_ebsp_get_ue(&r);
        if (r.eof || n0 > 15u || n1 > 15u)
            return false;

        for (unsigned j = 0; j < n0; j++) {
            uint32_t d_m1 = vt_ebsp_get_ue(&r);
            (void)vt_ebsp_get_bit(&r);
            acc -= (int64_t)d_m1 + 1;
            if (idx == target_idx)
                out_s0[j] = acc;
        }
        acc = 0;
        for (unsigned j = 0; j < n1; j++) {
            uint32_t d_m1 = vt_ebsp_get_ue(&r);
            (void)vt_ebsp_get_bit(&r);
            acc += (int64_t)d_m1 + 1;
            if (idx == target_idx)
                out_s1[j] = acc;
        }
        if (idx == target_idx) {
            *out_n0 = n0;
            *out_n1 = n1;
        }
    }

    return !r.eof;
}

static bool test_hevc_inter_rps_reconstruction(void)
{
    bool ok = false;
    uint8_t slice_rbsp[64];
    uint8_t slice_ebsp[128];
    size_t slice_ebsp_len = 0;
    uint8_t *hvcc_buf = NULL;
    size_t hvcc_len = 0, hvcc_cap = 0;
    const uint8_t idr_hdr[2] = { (19u << 1), 0x01u };
    const uint8_t trail_hdr[2] = { (1u << 1), 0x01u };
    struct vt_rbsp_writer w;
    struct virgl_h265_picture_desc desc;
    struct vt_hevc_rps_state rps_state;
    struct vt_hevc_param_sets ps;

    memset(&desc, 0, sizeof(desc));
    memset(&rps_state, 0, sizeof(rps_state));
    desc.base.profile = PIPE_VIDEO_PROFILE_HEVC_MAIN;
    desc.pps.sps.pic_width_in_luma_samples = 1280;
    desc.pps.sps.pic_height_in_luma_samples = 720;
    desc.pps.sps.chroma_format_idc = 1;
    desc.pps.sps.log2_max_pic_order_cnt_lsb_minus4 = 4;
    desc.pps.sps.sps_max_dec_pic_buffering_minus1 = 5;
    desc.pps.sps.log2_min_luma_coding_block_size_minus3 = 0;
    desc.pps.sps.log2_diff_max_min_luma_coding_block_size = 3;
    desc.pps.sps.log2_min_transform_block_size_minus2 = 0;
    desc.pps.sps.log2_diff_max_min_transform_block_size = 3;
    desc.pps.sps.max_transform_hierarchy_depth_inter = 2;
    desc.pps.sps.max_transform_hierarchy_depth_intra = 2;
    desc.pps.sps.num_short_term_ref_pic_sets = 2;

    /* Frame 1: IRAP (IDR_W_RADL) clears RPS state. */
    desc.IDRPicFlag = 1;
    desc.RAPPicFlag = 1;
    desc.CurrPicOrderCntVal = 0;
    vt_rbsp_init(&w, slice_rbsp, sizeof(slice_rbsp));
    vt_rbsp_put_bit(&w, 1u);
    vt_rbsp_put_bit(&w, 0u);
    vt_rbsp_put_ue(&w, 0u);
    vt_rbsp_put_ue(&w, 2u);
    vt_rbsp_trailing_bits(&w);
    CHECK_GOTO(vt_rbsp_to_ebsp_nalu(idr_hdr, 2u, slice_rbsp, vt_rbsp_byte_len(&w),
                                    slice_ebsp, sizeof(slice_ebsp), &slice_ebsp_len) == 0,
               "build synthetic HEVC IDR slice", out);
    CHECK_GOTO(vt_annexb_to_length_prefixed(slice_ebsp, slice_ebsp_len,
                                            &hvcc_buf, &hvcc_len, &hvcc_cap,
                                            VT_MAX_BITSTREAM_BYTES) == 0,
               "frame synthetic HEVC IDR slice", out);
    memset(&rps_state, 0, sizeof(rps_state));
    CHECK_GOTO(vt_synthesize_hevc_param_sets(&desc,
                                             PIPE_VIDEO_PROFILE_HEVC_MAIN,
                                             153u, 1280u, 720u, 5u,
                                             hvcc_buf, hvcc_len,
                                             &rps_state, &ps) == 0,
               "synthesize HEVC param sets for IDR frame", out);
    CHECK_GOTO(ps.is_irap, "IDR frame detected as IRAP", out);

    /*
     * Frame 2: Non-IRAP with short_term_ref_pic_set_sps_flag=0 and
     * inter_ref_pic_set_prediction_flag=1 predicting from unseen SPS slot 0,
     * with sign-crossing delta_rps = -4, a dropped slot (j=1), an StFoll ref
     * (j=3, used=0, use_delta=1), and j=NumDeltaPocs kept (used=1).
     */
    {
        static const uint8_t used_flags[5] = { 1u, 0u, 1u, 0u, 1u };
        static const uint8_t use_delta[5] = { 1u, 0u, 1u, 1u, 1u };
        const int64_t delta_rps = -4;
        unsigned ref_n0 = 0, ref_n1 = 0;
        int64_t ref_s0[15] = { 0 };
        int64_t ref_s1[15] = { 0 };
        int64_t fwd_dpoc[16] = { 0 };
        uint8_t fwd_used[16] = { 0 };
        unsigned fwd_cnt = 0;

        desc.IDRPicFlag = 0;
        desc.RAPPicFlag = 0;
        desc.CurrPicOrderCntVal = 6;
        desc.NumDeltaPocsOfRefRpsIdx = 4;
        desc.ref[0] = 10u;
        desc.PicOrderCntVal[0] = 0;
        desc.ref[1] = 11u;
        desc.PicOrderCntVal[1] = 2;
        desc.ref[2] = 12u;
        desc.PicOrderCntVal[2] = 4;
        desc.ref[3] = 13u;
        desc.PicOrderCntVal[3] = 8;
        desc.NumPocStCurrBefore = 3;
        desc.RefPicSetStCurrBefore[0] = 0;
        desc.RefPicSetStCurrBefore[1] = 1;
        desc.RefPicSetStCurrBefore[2] = 2;
        desc.NumPocStCurrAfter = 0;

        hvcc_len = 0;
        vt_rbsp_init(&w, slice_rbsp, sizeof(slice_rbsp));
        vt_rbsp_put_bit(&w, 1u);
        vt_rbsp_put_ue(&w, 0u);
        vt_rbsp_put_ue(&w, 1u);
        vt_rbsp_put_u(&w, 6u, 8u);
        vt_rbsp_put_bit(&w, 0u);
        vt_rbsp_put_bit(&w, 1u);
        vt_rbsp_put_ue(&w, 1u);
        vt_rbsp_put_bit(&w, 1u);
        vt_rbsp_put_ue(&w, 3u);
        for (unsigned j = 0; j <= 4u; j++) {
            vt_rbsp_put_bit(&w, used_flags[j]);
            if (!used_flags[j])
                vt_rbsp_put_bit(&w, use_delta[j]);
        }
        vt_rbsp_trailing_bits(&w);
        CHECK_GOTO(vt_rbsp_to_ebsp_nalu(trail_hdr, 2u, slice_rbsp, vt_rbsp_byte_len(&w),
                                        slice_ebsp, sizeof(slice_ebsp), &slice_ebsp_len) == 0,
                   "build synthetic HEVC inter-RPS-pred slice", out);
        CHECK_GOTO(vt_annexb_to_length_prefixed(slice_ebsp, slice_ebsp_len,
                                                &hvcc_buf, &hvcc_len, &hvcc_cap,
                                                VT_MAX_BITSTREAM_BYTES) == 0,
                   "frame synthetic HEVC inter-RPS-pred slice", out);

        CHECK_GOTO(vt_synthesize_hevc_param_sets(&desc,
                                                 PIPE_VIDEO_PROFILE_HEVC_MAIN,
                                                 153u, 1280u, 720u, 5u,
                                                 hvcc_buf, hvcc_len,
                                                 &rps_state, &ps) == 0,
                   "reconstruct unseen SPS slot 0 for HEVC inter-RPS prediction", out);
        CHECK_GOTO(ps.st_rps_updated && ps.updated_st_rps_idx == 0u,
                   "inter-RPS reconstruction marked SPS slot 0 updated", out);
        CHECK_GOTO(parse_synthesized_hevc_sps_st_rps(ps.sps, ps.sps_len, 0u,
                                                     &ref_n0, &ref_n1, ref_s0, ref_s1),
                   "parse reconstructed SPS slot 0 from emitted SPS NALU", out);
        CHECK_GOTO(ref_n0 + ref_n1 == desc.NumDeltaPocsOfRefRpsIdx,
                   "reconstructed SPS slot 0 NumDeltaPocs matches NumDeltaPocsOfRefRpsIdx", out);

        for (unsigned j = 0; j < ref_n0; j++) {
            if (use_delta[j]) {
                fwd_dpoc[fwd_cnt] = ref_s0[j] + delta_rps;
                fwd_used[fwd_cnt] = used_flags[j];
                fwd_cnt++;
            }
        }
        for (unsigned j = 0; j < ref_n1; j++) {
            if (use_delta[ref_n0 + j]) {
                fwd_dpoc[fwd_cnt] = ref_s1[j] + delta_rps;
                fwd_used[fwd_cnt] = used_flags[ref_n0 + j];
                fwd_cnt++;
            }
        }
        if (use_delta[ref_n0 + ref_n1]) {
            fwd_dpoc[fwd_cnt] = delta_rps;
            fwd_used[fwd_cnt] = used_flags[ref_n0 + ref_n1];
            fwd_cnt++;
        }

        CHECK_GOTO(fwd_cnt == 4u, "forward inter-RPS prediction produced 4 refs", out);
        {
            static const int64_t expect_dpoc[4] = { -6, -4, -2, 2 };
            static const uint8_t expect_used[4] = { 1u, 1u, 1u, 0u };

            for (unsigned e = 0; e < 4u; e++) {
                bool found = false;
                for (unsigned f = 0; f < fwd_cnt; f++) {
                    if (fwd_dpoc[f] == expect_dpoc[e] && fwd_used[f] == expect_used[e]) {
                        found = true;
                        break;
                    }
                }
                CHECK_GOTO(found, "forward inter-RPS prediction reproduces exact curr_dPoc and used flag", out);
            }
        }
    }

    /*
     * Frame 2b: Second inter-RPS frame predicting from the same inferred SPS slot 0
     * that keeps the previously-dropped index j=1, refining slot 0.
     */
    {
        static const uint8_t used_flags[5] = { 1u, 1u, 1u, 0u, 1u };
        static const uint8_t use_delta[5] = { 1u, 1u, 1u, 1u, 1u };
        const int64_t delta_rps = -3;
        unsigned ref_n0 = 0, ref_n1 = 0;
        int64_t ref_s0[15] = { 0 };
        int64_t ref_s1[15] = { 0 };
        int64_t fwd_dpoc[16] = { 0 };
        uint8_t fwd_used[16] = { 0 };
        unsigned fwd_cnt = 0;

        memset(desc.ref, 0, sizeof(desc.ref));
        memset(desc.PicOrderCntVal, 0, sizeof(desc.PicOrderCntVal));
        desc.IDRPicFlag = 0;
        desc.RAPPicFlag = 0;
        desc.CurrPicOrderCntVal = 10;
        desc.NumDeltaPocsOfRefRpsIdx = 4;
        desc.ref[0] = 14u;
        desc.PicOrderCntVal[0] = 5;
        desc.ref[1] = 15u;
        desc.PicOrderCntVal[1] = 3;
        desc.ref[2] = 16u;
        desc.PicOrderCntVal[2] = 9;
        desc.ref[3] = 17u;
        desc.PicOrderCntVal[3] = 7;
        desc.ref[4] = 18u;
        desc.PicOrderCntVal[4] = 13;
        desc.NumPocStCurrBefore = 4;
        desc.RefPicSetStCurrBefore[0] = 0;
        desc.RefPicSetStCurrBefore[1] = 1;
        desc.RefPicSetStCurrBefore[2] = 2;
        desc.RefPicSetStCurrBefore[3] = 3;
        desc.NumPocStCurrAfter = 0;

        hvcc_len = 0;
        vt_rbsp_init(&w, slice_rbsp, sizeof(slice_rbsp));
        vt_rbsp_put_bit(&w, 1u);
        vt_rbsp_put_ue(&w, 0u);
        vt_rbsp_put_ue(&w, 1u);
        vt_rbsp_put_u(&w, 10u, 8u);
        vt_rbsp_put_bit(&w, 0u);
        vt_rbsp_put_bit(&w, 1u);
        vt_rbsp_put_ue(&w, 1u);
        vt_rbsp_put_bit(&w, 1u);
        vt_rbsp_put_ue(&w, 2u);
        for (unsigned j = 0; j <= 4u; j++) {
            vt_rbsp_put_bit(&w, used_flags[j]);
            if (!used_flags[j])
                vt_rbsp_put_bit(&w, use_delta[j]);
        }
        vt_rbsp_trailing_bits(&w);
        CHECK_GOTO(vt_rbsp_to_ebsp_nalu(trail_hdr, 2u, slice_rbsp, vt_rbsp_byte_len(&w),
                                        slice_ebsp, sizeof(slice_ebsp), &slice_ebsp_len) == 0,
                   "build synthetic HEVC second inter-RPS-pred slice", out);
        CHECK_GOTO(vt_annexb_to_length_prefixed(slice_ebsp, slice_ebsp_len,
                                                &hvcc_buf, &hvcc_len, &hvcc_cap,
                                                VT_MAX_BITSTREAM_BYTES) == 0,
                   "frame synthetic HEVC second inter-RPS-pred slice", out);

        CHECK_GOTO(vt_synthesize_hevc_param_sets(&desc,
                                                 PIPE_VIDEO_PROFILE_HEVC_MAIN,
                                                 153u, 1280u, 720u, 5u,
                                                 hvcc_buf, hvcc_len,
                                                 &rps_state, &ps) == 0,
                   "refine inferred SPS slot 0 for second HEVC inter-RPS frame", out);
        CHECK_GOTO(ps.st_rps_updated && ps.updated_st_rps_idx == 0u &&
                   rps_state.sets[0].valid && rps_state.sets[0].inferred,
                   "second inter-RPS frame refined inferred SPS slot 0", out);
        CHECK_GOTO(parse_synthesized_hevc_sps_st_rps(ps.sps, ps.sps_len, 0u,
                                                     &ref_n0, &ref_n1, ref_s0, ref_s1),
                   "parse refined SPS slot 0 from emitted SPS NALU", out);
        CHECK_GOTO(ref_n0 + ref_n1 == desc.NumDeltaPocsOfRefRpsIdx,
                   "refined SPS slot 0 NumDeltaPocs matches NumDeltaPocsOfRefRpsIdx", out);

        for (unsigned j = 0; j < ref_n0; j++) {
            if (use_delta[j]) {
                fwd_dpoc[fwd_cnt] = ref_s0[j] + delta_rps;
                fwd_used[fwd_cnt] = used_flags[j];
                fwd_cnt++;
            }
        }
        for (unsigned j = 0; j < ref_n1; j++) {
            if (use_delta[ref_n0 + j]) {
                fwd_dpoc[fwd_cnt] = ref_s1[j] + delta_rps;
                fwd_used[fwd_cnt] = used_flags[ref_n0 + j];
                fwd_cnt++;
            }
        }
        if (use_delta[ref_n0 + ref_n1]) {
            fwd_dpoc[fwd_cnt] = delta_rps;
            fwd_used[fwd_cnt] = used_flags[ref_n0 + ref_n1];
            fwd_cnt++;
        }

        CHECK_GOTO(fwd_cnt == 5u, "second forward inter-RPS prediction produced 5 refs", out);
        {
            static const int64_t expect_dpoc[5] = { -7, -5, -3, -1, 3 };
            static const uint8_t expect_used[5] = { 1u, 1u, 1u, 1u, 0u };

            for (unsigned e = 0; e < 5u; e++) {
                bool found = false;
                for (unsigned f = 0; f < fwd_cnt; f++) {
                    if (fwd_dpoc[f] == expect_dpoc[e] && fwd_used[f] == expect_used[e]) {
                        found = true;
                        break;
                    }
                }
                CHECK_GOTO(found, "second forward inter-RPS prediction reproduces exact curr_dPoc and used flag", out);
            }
        }
    }

    /* Frame 3: Directly select SPS slot 0 (short_term_ref_pic_set_sps_flag=1) and update it. */
    memset(desc.ref, 0, sizeof(desc.ref));
    memset(desc.PicOrderCntVal, 0, sizeof(desc.PicOrderCntVal));
    desc.CurrPicOrderCntVal = 10;
    desc.NumDeltaPocsOfRefRpsIdx = 0;
    desc.ref[0] = 20u;
    desc.PicOrderCntVal[0] = 8;
    desc.ref[1] = 21u;
    desc.PicOrderCntVal[1] = 6;
    desc.NumPocStCurrBefore = 2;
    desc.RefPicSetStCurrBefore[0] = 0;
    desc.RefPicSetStCurrBefore[1] = 1;
    desc.NumPocStCurrAfter = 0;

    hvcc_len = 0;
    vt_rbsp_init(&w, slice_rbsp, sizeof(slice_rbsp));
    vt_rbsp_put_bit(&w, 1u);
    vt_rbsp_put_ue(&w, 0u);
    vt_rbsp_put_ue(&w, 1u);
    vt_rbsp_put_u(&w, 10u, 8u);
    vt_rbsp_put_bit(&w, 1u);
    vt_rbsp_put_bit(&w, 0u);
    vt_rbsp_trailing_bits(&w);
    CHECK_GOTO(vt_rbsp_to_ebsp_nalu(trail_hdr, 2u, slice_rbsp, vt_rbsp_byte_len(&w),
                                    slice_ebsp, sizeof(slice_ebsp), &slice_ebsp_len) == 0,
               "build synthetic HEVC direct SPS slot 0 slice", out);
    CHECK_GOTO(vt_annexb_to_length_prefixed(slice_ebsp, slice_ebsp_len,
                                            &hvcc_buf, &hvcc_len, &hvcc_cap,
                                            VT_MAX_BITSTREAM_BYTES) == 0,
               "frame synthetic HEVC direct SPS slot 0 slice", out);
    CHECK_GOTO(vt_synthesize_hevc_param_sets(&desc,
                                             PIPE_VIDEO_PROFILE_HEVC_MAIN,
                                             153u, 1280u, 720u, 5u,
                                             hvcc_buf, hvcc_len,
                                             &rps_state, &ps) == 0,
               "update SPS slot 0 from subsequent direct-SPS-RPS frame", out);
    CHECK_GOTO(ps.st_rps_updated && ps.updated_st_rps_idx == 0u &&
               rps_state.sets[0].valid &&
               rps_state.sets[0].num_negative_pics == 2u &&
               rps_state.sets[0].num_positive_pics == 0u &&
               rps_state.sets[0].delta_poc_s0_minus1[0] == 1u &&
               rps_state.sets[0].delta_poc_s0_minus1[1] == 1u,
               "subsequent direct-SPS-RPS frame updated slot 0 accurately", out);

    /* Frame 4: Malformed inconsistent inter-RPS frame (claims j=NumDeltaPocs kept, missing from DPB) must fail. */
    memset(&rps_state, 0, sizeof(rps_state));
    desc.CurrPicOrderCntVal = 10;
    desc.NumDeltaPocsOfRefRpsIdx = 1;
    desc.ref[0] = 30u;
    desc.PicOrderCntVal[0] = 8;
    desc.ref[1] = 0u;
    desc.NumPocStCurrBefore = 1;
    desc.RefPicSetStCurrBefore[0] = 0;

    hvcc_len = 0;
    vt_rbsp_init(&w, slice_rbsp, sizeof(slice_rbsp));
    vt_rbsp_put_bit(&w, 1u);
    vt_rbsp_put_ue(&w, 0u);
    vt_rbsp_put_ue(&w, 1u);
    vt_rbsp_put_u(&w, 10u, 8u);
    vt_rbsp_put_bit(&w, 0u);
    vt_rbsp_put_bit(&w, 1u);
    vt_rbsp_put_ue(&w, 1u);
    vt_rbsp_put_bit(&w, 1u);
    vt_rbsp_put_ue(&w, 4u);
    vt_rbsp_put_bit(&w, 1u);
    vt_rbsp_put_bit(&w, 1u);
    vt_rbsp_trailing_bits(&w);
    CHECK_GOTO(vt_rbsp_to_ebsp_nalu(trail_hdr, 2u, slice_rbsp, vt_rbsp_byte_len(&w),
                                    slice_ebsp, sizeof(slice_ebsp), &slice_ebsp_len) == 0,
               "build synthetic HEVC inconsistent inter-RPS slice", out);
    CHECK_GOTO(vt_annexb_to_length_prefixed(slice_ebsp, slice_ebsp_len,
                                            &hvcc_buf, &hvcc_len, &hvcc_cap,
                                            VT_MAX_BITSTREAM_BYTES) == 0,
               "frame synthetic HEVC inconsistent inter-RPS slice", out);
    CHECK_GOTO(vt_synthesize_hevc_param_sets(&desc,
                                             PIPE_VIDEO_PROFILE_HEVC_MAIN,
                                             153u, 1280u, 720u, 5u,
                                             hvcc_buf, hvcc_len,
                                             &rps_state, &ps) == -1,
               "reject malformed inconsistent HEVC inter-RPS frame", out);

    puts("PASS: HEVC inter-RPS reconstruction handles unseen SPS slots after IRAP, direct slot updates, and malformed rejection");
    ok = true;
out:
    free(hvcc_buf);
    return ok;
}

static bool test_framing_and_untrusted_bounds(void)
{
    bool ok = false;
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
    uint8_t *tiny_buf = NULL;
    size_t tiny_len = 0, tiny_cap = 0;

    CHECK_GOTO(vt_annexb_to_length_prefixed(annexb_in, sizeof(annexb_in),
                                            &lp_buf, &lp_len, &lp_cap, 1024u) == 0,
               "Annex-B 3-byte and 4-byte start codes to AVCC", out);
    CHECK_GOTO(vt_annexb_to_length_prefixed(raw_slice, sizeof(raw_slice),
                                            &lp_buf, &lp_len, &lp_cap, 1024u) == 0,
               "raw start-code-free NALU appended to AVCC", out);
    CHECK_GOTO(lp_len == (4u + 4u) + (4u + 3u) + (4u + 3u), "exact AVCC output size", out);
    CHECK_GOTO(vt_strip_inband_param_sets(false, lp_buf, &lp_len) == 0,
               "strip in-band H.264 SPS from AVCC buffer", out);
    CHECK_GOTO(lp_len == (4u + 3u) + (4u + 3u), "only VCL slices remain after strip", out);

    CHECK_GOTO(vt_avcc_to_annexb(2u, ps_ptrs, ps_sizes, lp_buf, lp_len, 4u,
                                 &annexb_out, &annexb_out_len) == 0,
               "AVCC + parameter sets to Annex-B", out);
    CHECK_GOTO(annexb_out_len == (4u + 4u) + (4u + 4u) + (4u + 3u) + (4u + 3u),
               "exact Annex-B output size", out);
    CHECK_GOTO(annexb_out[0] == 0 && annexb_out[1] == 0 &&
               annexb_out[2] == 0 && annexb_out[3] == 1 &&
               annexb_out[4] == 0x67u,
               "Annex-B starts with 00 00 00 01 + SPS", out);
    free(annexb_out);
    annexb_out = NULL;

    {
        static const uint8_t truncated_hdr[] = { 0x00u, 0x00u, 0x01u };
        static const uint8_t truncated_nalu[] = { 0x00u, 0x00u, 0x00u, 0x10u, 0x65u, 0x88u };
        const uint8_t *huge_ps[1] = { ps0 };
        const size_t huge_ps_sizes[1] = { VT_MAX_CODED_BYTES - 3u };

        CHECK_GOTO(vt_avcc_to_annexb(0u, NULL, NULL, truncated_hdr, sizeof(truncated_hdr),
                                     4u, &annexb_out, &annexb_out_len) != 0,
                   "reject truncated 4-byte NALU length prefix", out);
        CHECK_GOTO(vt_avcc_to_annexb(0u, NULL, NULL, truncated_nalu, sizeof(truncated_nalu),
                                     4u, &annexb_out, &annexb_out_len) != 0,
                   "reject NALU length exceeding buffer", out);
        CHECK_GOTO(vt_avcc_to_annexb(0u, NULL, NULL, lp_buf, lp_len,
                                     3u, &annexb_out, &annexb_out_len) != 0,
                   "reject invalid nal_len_size == 3", out);
        CHECK_GOTO(vt_annexb_to_length_prefixed(raw_slice, sizeof(raw_slice),
                                                &lp_buf, &lp_len, &lp_cap,
                                                lp_len + 2u) != 0,
                   "reject bitstream exceeding max_total_bytes cap", out);
        CHECK_GOTO(vt_avcc_to_annexb(1u, huge_ps, huge_ps_sizes, lp_buf, lp_len,
                                     4u, &annexb_out, &annexb_out_len) != 0,
                   "reject param_set_size == VT_MAX_CODED_BYTES - 3 without underflow", out);
        CHECK_GOTO(vt_annexb_to_length_prefixed(raw_slice, sizeof(raw_slice),
                                                &tiny_buf, &tiny_len, &tiny_cap,
                                                3u) != 0,
                   "reject annexb append when max_total_bytes < 4", out);
        CHECK_GOTO(vt_prepend_length_prefixed_nalu(raw_slice, sizeof(raw_slice),
                                                   &tiny_buf, &tiny_len, &tiny_cap,
                                                   3u) != 0,
                   "reject prepend when max_total_bytes < 4", out);
    }

    CHECK_GOTO(vt_validate_codec_args(PIPE_VIDEO_PROFILE_MPEG4_AVC_HIGH,
                                      PIPE_VIDEO_ENTRYPOINT_BITSTREAM,
                                      VT_CHROMA_FORMAT_420, 1920u, 1080u),
               "accept 1920x1080 H.264 decode", out);
    CHECK_GOTO(!vt_validate_codec_args(PIPE_VIDEO_PROFILE_MPEG4_AVC_HIGH,
                                       PIPE_VIDEO_ENTRYPOINT_BITSTREAM,
                                       VT_CHROMA_FORMAT_420, 1921u, 1080u),
               "reject odd width", out);
    CHECK_GOTO(!vt_validate_codec_args(PIPE_VIDEO_PROFILE_MPEG4_AVC_HIGH,
                                       PIPE_VIDEO_ENTRYPOINT_BITSTREAM,
                                       VT_CHROMA_FORMAT_420, 1920u, 1081u),
               "reject odd height", out);
    CHECK_GOTO(!vt_validate_codec_args(PIPE_VIDEO_PROFILE_MPEG4_AVC_HIGH,
                                       PIPE_VIDEO_ENTRYPOINT_BITSTREAM,
                                       VT_CHROMA_FORMAT_420, 126u, 128u),
               "reject < 128 dimension", out);
    CHECK_GOTO(!vt_validate_codec_args(PIPE_VIDEO_PROFILE_MPEG4_AVC_HIGH,
                                       PIPE_VIDEO_ENTRYPOINT_BITSTREAM,
                                       VT_CHROMA_FORMAT_420, 4098u, 2160u),
               "reject > 4096 H.264 width", out);
    CHECK_GOTO(vt_validate_codec_args(PIPE_VIDEO_PROFILE_HEVC_MAIN_10,
                                      PIPE_VIDEO_ENTRYPOINT_BITSTREAM,
                                      VT_CHROMA_FORMAT_420, 8192u, 8192u),
               "accept 8192x8192 HEVC decode", out);
    CHECK_GOTO(vt_validate_codec_args(PIPE_VIDEO_PROFILE_HEVC_MAIN_10,
                                      PIPE_VIDEO_ENTRYPOINT_ENCODE,
                                      VT_CHROMA_FORMAT_420, 8192u, 4320u),
               "accept 8192x4320 HEVC encode", out);
    CHECK_GOTO(!vt_validate_codec_args(PIPE_VIDEO_PROFILE_HEVC_MAIN_10,
                                       PIPE_VIDEO_ENTRYPOINT_ENCODE,
                                       VT_CHROMA_FORMAT_420, 3840u, 4322u),
               "reject > 4320 HEVC encode height", out);
    CHECK_GOTO(!vt_validate_codec_args(PIPE_VIDEO_PROFILE_VP9_PROFILE0,
                                       PIPE_VIDEO_ENTRYPOINT_BITSTREAM,
                                       VT_CHROMA_FORMAT_420, 1920u, 1080u),
               "reject unsupported VP9 profile", out);
    CHECK_GOTO(!vt_validate_codec_args(PIPE_VIDEO_PROFILE_MPEG4_AVC_HIGH,
                                       PIPE_VIDEO_ENTRYPOINT_BITSTREAM,
                                       3u, 1920u, 1080u),
               "reject non-4:2:0 chroma format", out);

    puts("PASS: Annex-B <-> AVCC converters and untrusted-guest dimension/length validators reject malformed inputs");
    ok = true;
out:
    free(tiny_buf);
    free(annexb_out);
    free(lp_buf);
    return ok;
}

static const uint8_t av1_keyframe_8bit_bs[198] = {
    0xd7u, 0xffu, 0x26u, 0x48u, 0x23u, 0xceu, 0x75u, 0x40u, 0xb0u, 0x54u, 0xf7u, 0x65u,
    0xabu, 0xe2u, 0xe4u, 0x84u, 0x40u, 0x7bu, 0x06u, 0x3du, 0xffu, 0x29u, 0x06u, 0x73u,
    0xc8u, 0x1du, 0x56u, 0xc5u, 0xa4u, 0xf6u, 0xebu, 0x14u, 0xbbu, 0xaau, 0xfdu, 0xcdu,
    0xdbu, 0x6bu, 0xedu, 0xe4u, 0x39u, 0x40u, 0x58u, 0x48u, 0x58u, 0xf9u, 0x8bu, 0xdfu,
    0x69u, 0x1au, 0x40u, 0xe4u, 0x54u, 0xceu, 0xe6u, 0x7eu, 0x7eu, 0xc7u, 0x67u, 0x37u,
    0xeau, 0x1eu, 0x54u, 0x6au, 0x3du, 0xafu, 0xf0u, 0x38u, 0x79u, 0x01u, 0xe3u, 0x93u,
    0xcbu, 0x4du, 0xdfu, 0x4eu, 0x4fu, 0xf9u, 0x8bu, 0xcbu, 0x7cu, 0x38u, 0xf5u, 0x43u,
    0x7cu, 0x2cu, 0x0bu, 0x42u, 0xe7u, 0x4du, 0xa3u, 0x8eu, 0x7bu, 0x01u, 0x47u, 0x75u,
    0xb1u, 0xc7u, 0x80u, 0x60u, 0x4eu, 0xb5u, 0x6eu, 0x0du, 0x7au, 0x9bu, 0xdeu, 0xfbu,
    0x48u, 0x07u, 0x28u, 0xa6u, 0xd5u, 0xbeu, 0x59u, 0xfdu, 0xfbu, 0xbdu, 0x93u, 0x32u,
    0x02u, 0xcdu, 0x6eu, 0x7cu, 0xa5u, 0x25u, 0x8eu, 0xdbu, 0x0bu, 0x3eu, 0x8du, 0x7au,
    0xa9u, 0x54u, 0x65u, 0xa2u, 0xaau, 0xe8u, 0x6fu, 0x6du, 0x9eu, 0xc2u, 0x71u, 0x43u,
    0x51u, 0x94u, 0x3eu, 0x8eu, 0xaau, 0x79u, 0x1bu, 0x10u, 0x88u, 0xf8u, 0x83u, 0xd5u,
    0xdau, 0x32u, 0xccu, 0x58u, 0x08u, 0x2du, 0x44u, 0x51u, 0x02u, 0x0fu, 0x63u, 0xe5u,
    0xc1u, 0xc2u, 0xb5u, 0x03u, 0xcdu, 0x0au, 0x75u, 0x14u, 0xa3u, 0xaau, 0xa6u, 0x2au,
    0xd0u, 0xd7u, 0xe5u, 0x13u, 0x2fu, 0xecu, 0x45u, 0xd7u, 0x17u, 0x62u, 0x34u, 0x88u,
    0x34u, 0xc3u, 0x42u, 0xcdu, 0xf3u, 0xc0u,
};

static const uint8_t av1_keyframe_10bit_bs[216] = {
    0xd7u, 0xffu, 0x26u, 0x48u, 0x23u, 0x13u, 0xc5u, 0x70u, 0x9cu, 0x9bu, 0x5fu, 0xe4u,
    0xd4u, 0x3cu, 0xe1u, 0x4du, 0xd8u, 0x73u, 0xc9u, 0x11u, 0xcdu, 0x04u, 0x65u, 0x7eu,
    0xaeu, 0x01u, 0xafu, 0x52u, 0xf0u, 0x61u, 0x74u, 0x7au, 0x0fu, 0xb9u, 0x3eu, 0xc4u,
    0xe3u, 0xefu, 0x04u, 0x84u, 0x43u, 0xb6u, 0xdbu, 0x22u, 0x10u, 0x65u, 0xb4u, 0x4fu,
    0x2au, 0x66u, 0x0fu, 0xfbu, 0x43u, 0xe3u, 0x29u, 0x9fu, 0x4au, 0xd7u, 0x7eu, 0x32u,
    0x26u, 0x1au, 0x28u, 0x2bu, 0x69u, 0xb9u, 0xf4u, 0x74u, 0x57u, 0xfau, 0x69u, 0x74u,
    0x92u, 0xeau, 0x34u, 0x4fu, 0x41u, 0xe6u, 0x4bu, 0x18u, 0xacu, 0x9cu, 0x21u, 0x62u,
    0xf6u, 0x89u, 0x04u, 0x4eu, 0xbfu, 0x9fu, 0xb0u, 0xb7u, 0x0cu, 0x60u, 0x57u, 0x8du,
    0x45u, 0x62u, 0x42u, 0x8eu, 0x11u, 0x19u, 0x4au, 0xf0u, 0xe5u, 0x82u, 0x4eu, 0x17u,
    0x6du, 0xe2u, 0x57u, 0x17u, 0x8fu, 0xf5u, 0x77u, 0x3bu, 0xd3u, 0xf9u, 0xdfu, 0x26u,
    0xf9u, 0x58u, 0x55u, 0xe3u, 0x99u, 0x01u, 0xc1u, 0x3au, 0x3fu, 0xaau, 0xdcu, 0x8du,
    0x34u, 0x9au, 0xc9u, 0x1au, 0xb2u, 0x49u, 0xbfu, 0x5cu, 0x52u, 0x14u, 0xdbu, 0x42u,
    0xa9u, 0xf2u, 0x21u, 0xcfu, 0x39u, 0xa0u, 0xb7u, 0xf5u, 0xf5u, 0xb4u, 0x5du, 0x2eu,
    0x73u, 0x54u, 0x07u, 0xfbu, 0x8cu, 0x03u, 0xacu, 0x33u, 0x3bu, 0x28u, 0xe3u, 0x7du,
    0x3eu, 0xeau, 0x87u, 0xe3u, 0xe3u, 0xc4u, 0x57u, 0xd1u, 0x45u, 0x1bu, 0x27u, 0x86u,
    0x56u, 0x88u, 0xd0u, 0x35u, 0x23u, 0x79u, 0xf2u, 0xa1u, 0x57u, 0xdeu, 0xabu, 0xffu,
    0xa1u, 0x36u, 0x29u, 0x6eu, 0x9eu, 0x85u, 0xeeu, 0xbfu, 0x57u, 0xacu, 0x9du, 0x7au,
    0xb6u, 0x02u, 0x58u, 0xa9u, 0x9eu, 0x1fu, 0xb2u, 0x5cu, 0x99u, 0x34u, 0xf3u, 0xa0u,
};

static void init_av1_keyframe_desc(struct virgl_av1_picture_desc *desc,
                                   bool is_10bit,
                                   size_t bs_len)
{
    memset(desc, 0, sizeof(*desc));
    desc->base.profile = PIPE_VIDEO_PROFILE_AV1_MAIN;
    desc->picture_parameter.profile = 0;
    desc->picture_parameter.order_hint_bits_minus_1 = 6;
    desc->picture_parameter.bit_depth_idx = is_10bit ? 1u : 0u;
    desc->picture_parameter.seq_info_fields.enable_filter_intra = 1;
    desc->picture_parameter.seq_info_fields.enable_intra_edge_filter = 1;
    desc->picture_parameter.seq_info_fields.enable_masked_compound = 1;
    desc->picture_parameter.seq_info_fields.enable_order_hint = 1;
    desc->picture_parameter.seq_info_fields.enable_cdef = 1;
    desc->picture_parameter.seq_info_fields.ref_frame_mvs = 1;
    desc->picture_parameter.frame_width = 128;
    desc->picture_parameter.frame_height = 128;
    desc->picture_parameter.max_width = 128;
    desc->picture_parameter.max_height = 128;
    desc->picture_parameter.primary_ref_frame = 7;
    desc->picture_parameter.matrix_coefficients = 5;
    desc->picture_parameter.refresh_frame_flags = 1;
    desc->picture_parameter.pic_info_fields.frame_type = 0;
    desc->picture_parameter.pic_info_fields.show_frame = 1;
    desc->picture_parameter.pic_info_fields.error_resilient_mode = 1;
    desc->picture_parameter.pic_info_fields.allow_screen_content_tools = 1;
    desc->picture_parameter.pic_info_fields.uniform_tile_spacing_flag = 1;
    desc->picture_parameter.superres_scale_denominator = 8;
    desc->picture_parameter.filter_level[0] = 4;
    desc->picture_parameter.filter_level[1] = 4;
    desc->picture_parameter.filter_level_u = 4;
    desc->picture_parameter.filter_level_v = 4;
    desc->picture_parameter.loop_filter_info_fields.mode_ref_delta_enabled = 1;
    desc->picture_parameter.ref_deltas[0] = 1;
    desc->picture_parameter.ref_deltas[4] = -1;
    desc->picture_parameter.ref_deltas[6] = -1;
    desc->picture_parameter.ref_deltas[7] = -1;
    desc->picture_parameter.base_qindex = 140;
    desc->picture_parameter.qmatrix_fields.qm_y = 15;
    desc->picture_parameter.qmatrix_fields.qm_u = 15;
    desc->picture_parameter.qmatrix_fields.qm_v = 15;
    desc->picture_parameter.mode_control_fields.tx_mode = 2;
    desc->picture_parameter.cdef_damping_minus_3 = 2;
    desc->picture_parameter.cdef_y_strengths[0] = 2;
    desc->picture_parameter.cdef_uv_strengths[0] = is_10bit ? 2u : 0u;
    desc->picture_parameter.tile_cols = 1;
    desc->picture_parameter.tile_rows = 1;
    desc->picture_parameter.width_in_sbs[0] = 2;
    desc->picture_parameter.height_in_sbs[0] = 2;
    for (unsigned i = 0; i < 7u; i++) {
        desc->picture_parameter.wm[i].wmmat[2] = 65536;
        desc->picture_parameter.wm[i].wmmat[5] = 65536;
    }
    desc->slice_parameter.slice_count = 1;
    desc->slice_parameter.slice_data_offset[0] = 0;
    desc->slice_parameter.slice_data_size[0] = (uint32_t)bs_len;
}

static bool test_av1_syntax_and_dpb(void)
{
    bool ok = false;
    struct virgl_av1_picture_desc desc8, desc10, altref, hidden, bad;
    struct vt_av1_seq_state s8, s8_ext, s10, s10_ext;
    struct vt_av1_dpb_state dpb;
    uint8_t av1c[VT_AV1_MAX_AV1C_BYTES];
    size_t av1c_len = 0;
    uint8_t *tu_buf = NULL;
    size_t tu_len = 0, tu_cap = 0;
    bool expect_frame = false;

    CHECK_GOTO(vt_validate_codec_args(PIPE_VIDEO_PROFILE_AV1_MAIN,
                                      PIPE_VIDEO_ENTRYPOINT_BITSTREAM,
                                      VT_CHROMA_FORMAT_420, 1920u, 1080u),
               "accept 1920x1080 AV1 Main decode", out);
    CHECK_GOTO(vt_validate_codec_args(PIPE_VIDEO_PROFILE_AV1_MAIN,
                                      PIPE_VIDEO_ENTRYPOINT_BITSTREAM,
                                      VT_CHROMA_FORMAT_420,
                                      VT_AV1_MAX_WIDTH, VT_AV1_MAX_HEIGHT),
               "accept 8192x4352 AV1 Main decode", out);
    CHECK_GOTO(!vt_validate_codec_args(PIPE_VIDEO_PROFILE_AV1_MAIN,
                                       PIPE_VIDEO_ENTRYPOINT_ENCODE,
                                       VT_CHROMA_FORMAT_420, 1920u, 1080u),
               "reject AV1 encode", out);
    CHECK_GOTO(!vt_validate_codec_args(PIPE_VIDEO_PROFILE_AV1_MAIN,
                                       PIPE_VIDEO_ENTRYPOINT_BITSTREAM,
                                       3u, 1920u, 1080u),
               "reject non-4:2:0 AV1 chroma format", out);
    CHECK_GOTO(!vt_validate_codec_args(PIPE_VIDEO_PROFILE_AV1_MAIN,
                                       PIPE_VIDEO_ENTRYPOINT_BITSTREAM,
                                       VT_CHROMA_FORMAT_420,
                                       VT_AV1_MAX_WIDTH + 2u, VT_AV1_MAX_HEIGHT),
               "reject oversized AV1 width", out);
    CHECK_GOTO(!vt_validate_codec_args(PIPE_VIDEO_PROFILE_AV1_MAIN,
                                       PIPE_VIDEO_ENTRYPOINT_BITSTREAM,
                                       VT_CHROMA_FORMAT_420,
                                       VT_AV1_MAX_WIDTH, VT_AV1_MAX_HEIGHT + 2u),
               "reject oversized AV1 height", out);
    CHECK_GOTO(!vt_validate_codec_args(PIPE_VIDEO_PROFILE_AV1_PROFILE2,
                                       PIPE_VIDEO_ENTRYPOINT_BITSTREAM,
                                       VT_CHROMA_FORMAT_420, 1920u, 1080u),
               "reject unsupported AV1 Profile 2", out);

    init_av1_keyframe_desc(&desc8, false, sizeof(av1_keyframe_8bit_bs));
    init_av1_keyframe_desc(&desc10, true, sizeof(av1_keyframe_10bit_bs));

    CHECK_GOTO(vt_av1_build_av1c(&desc8, av1c, sizeof(av1c), &av1c_len, &s8) == 0,
               "build 8-bit av1C", out);
    CHECK_GOTO(av1c_len > 4u && av1c[0] == 0x81u && (av1c[1] >> 5) == 0u &&
               (av1c[2] & 0x40u) == 0u && s8.valid,
               "8-bit av1C header and seq state", out);
    vt_av1_extract_seq_state(&desc8, &s8_ext);
    CHECK_GOTO(vt_av1_seq_state_equal(&s8, &s8_ext),
               "8-bit extracted seq state matches av1C seq state", out);

    CHECK_GOTO(vt_av1_build_av1c(&desc10, av1c, sizeof(av1c), &av1c_len, &s10) == 0,
               "build 10-bit av1C", out);
    CHECK_GOTO(av1c_len > 4u && av1c[0] == 0x81u && (av1c[1] >> 5) == 0u &&
               (av1c[2] & 0x40u) != 0u && s10.valid,
               "10-bit av1C high_bitdepth flag and seq state", out);
    vt_av1_extract_seq_state(&desc10, &s10_ext);
    CHECK_GOTO(vt_av1_seq_state_equal(&s10, &s10_ext),
               "10-bit extracted seq state matches av1C seq state", out);
    CHECK_GOTO(!vt_av1_seq_state_equal(&s8, &s10),
               "8-bit and 10-bit seq states differ", out);

    vt_av1_dpb_reset(&dpb);
    CHECK_GOTO(vt_av1_build_temporal_unit(&desc8, 100u,
                                          av1_keyframe_8bit_bs, sizeof(av1_keyframe_8bit_bs),
                                          true, &dpb, &tu_buf, &tu_len, &tu_cap,
                                          VT_MAX_BITSTREAM_BYTES, &expect_frame) == 0,
               "build 8-bit keyframe temporal unit", out);
    CHECK_GOTO(expect_frame && tu_len > sizeof(av1_keyframe_8bit_bs) &&
               tu_buf[0] == 0x12u && tu_buf[1] == 0x00u,
               "8-bit keyframe temporal unit starts with TD OBU and expects frame", out);
    CHECK_GOTO(dpb.slots[0].valid && dpb.slots[0].vbuf_id == 100u,
               "8-bit keyframe committed to DPB slot 0", out);

    altref = desc8;
    altref.ref[0] = 100u;
    altref.picture_parameter.pic_info_fields.frame_type = 1;
    altref.picture_parameter.pic_info_fields.show_frame = 0;
    altref.picture_parameter.pic_info_fields.showable_frame = 1;
    altref.picture_parameter.order_hint = 4;
    CHECK_GOTO(vt_av1_build_temporal_unit(&altref, 101u,
                                          av1_keyframe_8bit_bs, sizeof(av1_keyframe_8bit_bs),
                                          false, &dpb, &tu_buf, &tu_len, &tu_cap,
                                          VT_MAX_BITSTREAM_BYTES, &expect_frame) == 0,
               "build hidden alt-ref temporal unit", out);
    CHECK_GOTO(expect_frame && tu_len >= 3u &&
               tu_buf[tu_len - 3u] == 0x1Au &&
               tu_buf[tu_len - 2u] == 0x01u &&
               (tu_buf[tu_len - 1u] & 0x8Fu) == 0x88u,
               "hidden alt-ref emits 3-byte show_existing_frame trailer and expects frame", out);

    hidden = altref;
    hidden.picture_parameter.pic_info_fields.show_frame = 0;
    hidden.picture_parameter.pic_info_fields.showable_frame = 0;
    hidden.picture_parameter.order_hint = 8;
    CHECK_GOTO(vt_av1_build_temporal_unit(&hidden, 102u,
                                          av1_keyframe_8bit_bs, sizeof(av1_keyframe_8bit_bs),
                                          false, &dpb, &tu_buf, &tu_len, &tu_cap,
                                          VT_MAX_BITSTREAM_BYTES, &expect_frame) == 0,
               "build hidden non-showable temporal unit", out);
    CHECK_GOTO(!expect_frame,
               "hidden non-showable frame sets expect_frame=false", out);

    vt_av1_dpb_reset(&dpb);
    CHECK_GOTO(vt_av1_build_temporal_unit(&desc10, 200u,
                                          av1_keyframe_10bit_bs, sizeof(av1_keyframe_10bit_bs),
                                          true, &dpb, &tu_buf, &tu_len, &tu_cap,
                                          VT_MAX_BITSTREAM_BYTES, &expect_frame) == 0,
               "build 10-bit keyframe temporal unit", out);
    CHECK_GOTO(expect_frame && tu_len > sizeof(av1_keyframe_10bit_bs) &&
               tu_buf[0] == 0x12u && tu_buf[1] == 0x00u,
               "10-bit keyframe temporal unit starts with TD OBU and expects frame", out);

    bad = desc8;
    bad.picture_parameter.profile = 1;
    CHECK_GOTO(vt_av1_build_av1c(&bad, av1c, sizeof(av1c), &av1c_len, NULL) != 0,
               "reject AV1 profile != 0", out);

    bad = desc8;
    bad.picture_parameter.bit_depth_idx = 2;
    CHECK_GOTO(vt_av1_build_av1c(&bad, av1c, sizeof(av1c), &av1c_len, NULL) != 0,
               "reject AV1 bit_depth_idx > 1", out);

    bad = desc8;
    bad.slice_parameter.slice_data_offset[0] = (uint32_t)sizeof(av1_keyframe_8bit_bs) - 4u;
    bad.slice_parameter.slice_data_size[0] = 8u;
    CHECK_GOTO(vt_av1_build_temporal_unit(&bad, 300u,
                                          av1_keyframe_8bit_bs, sizeof(av1_keyframe_8bit_bs),
                                          false, &dpb, &tu_buf, &tu_len, &tu_cap,
                                          VT_MAX_BITSTREAM_BYTES, &expect_frame) != 0,
               "reject OOB AV1 tile offset + size", out);

    bad = desc8;
    bad.slice_parameter.slice_data_offset[0] = 0xFFFFFFFCu;
    bad.slice_parameter.slice_data_size[0] = 8u;
    CHECK_GOTO(vt_av1_build_temporal_unit(&bad, 301u,
                                          av1_keyframe_8bit_bs, sizeof(av1_keyframe_8bit_bs),
                                          false, &dpb, &tu_buf, &tu_len, &tu_cap,
                                          VT_MAX_BITSTREAM_BYTES, &expect_frame) != 0,
               "reject wrapping AV1 tile offset + size", out);

    bad = desc8;
    bad.slice_parameter.slice_data_size[0] = 0u;
    CHECK_GOTO(vt_av1_build_temporal_unit(&bad, 302u,
                                          av1_keyframe_8bit_bs, sizeof(av1_keyframe_8bit_bs),
                                          false, &dpb, &tu_buf, &tu_len, &tu_cap,
                                          VT_MAX_BITSTREAM_BYTES, &expect_frame) != 0,
               "reject zero AV1 tile size", out);

    bad = desc8;
    bad.slice_parameter.slice_count = 257u;
    CHECK_GOTO(vt_av1_build_temporal_unit(&bad, 303u,
                                          av1_keyframe_8bit_bs, sizeof(av1_keyframe_8bit_bs),
                                          false, &dpb, &tu_buf, &tu_len, &tu_cap,
                                          VT_MAX_BITSTREAM_BYTES, &expect_frame) != 0,
               "reject AV1 slice_count > 256", out);

    bad = desc8;
    bad.picture_parameter.seq_info_fields.film_grain_params_present = 1;
    bad.picture_parameter.film_grain_info.film_grain_info_fields.apply_grain = 1;
    bad.picture_parameter.film_grain_info.num_y_points = 15;
    CHECK_GOTO(vt_av1_build_temporal_unit(&bad, 304u,
                                          av1_keyframe_8bit_bs, sizeof(av1_keyframe_8bit_bs),
                                          false, &dpb, &tu_buf, &tu_len, &tu_cap,
                                          VT_MAX_BITSTREAM_BYTES, &expect_frame) != 0,
               "reject AV1 film grain num_y_points > 14", out);

    bad.picture_parameter.film_grain_info.num_y_points = 2;
    bad.picture_parameter.film_grain_info.point_y_value[0] = 50;
    bad.picture_parameter.film_grain_info.point_y_value[1] = 50;
    CHECK_GOTO(vt_av1_build_temporal_unit(&bad, 305u,
                                          av1_keyframe_8bit_bs, sizeof(av1_keyframe_8bit_bs),
                                          false, &dpb, &tu_buf, &tu_len, &tu_cap,
                                          VT_MAX_BITSTREAM_BYTES, &expect_frame) != 0,
               "reject non-increasing AV1 film grain point_y_value", out);

    bad = desc8;
    bad.picture_parameter.pic_info_fields.large_scale_tile = 1;
    CHECK_GOTO(vt_av1_build_temporal_unit(&bad, 306u,
                                          av1_keyframe_8bit_bs, sizeof(av1_keyframe_8bit_bs),
                                          false, &dpb, &tu_buf, &tu_len, &tu_cap,
                                          VT_MAX_BITSTREAM_BYTES, &expect_frame) != 0,
               "reject AV1 large_scale_tile != 0", out);

    bad = desc8;
    bad.picture_parameter.seq_info_fields.enable_order_hint = 1;
    bad.picture_parameter.order_hint_bits_minus_1 = 31;
    bad.picture_parameter.pic_info_fields.frame_type = 1;
    bad.ref[0] = 9999u;
    CHECK_GOTO(vt_av1_build_temporal_unit(&bad, 307u,
                                          av1_keyframe_8bit_bs, sizeof(av1_keyframe_8bit_bs),
                                          false, &dpb, &tu_buf, &tu_len, &tu_cap,
                                          VT_MAX_BITSTREAM_BYTES, &expect_frame) != 0,
               "reject AV1 order_hint_bits_minus_1 > 7 without shift UB", out);

    /* Regression: use_ref_frame_mvs == 1 when seq_info_fields.ref_frame_mvs == 0
     * must keep seq_state equal across keyframe -> inter and build frame header cleanly. */
    {
        struct virgl_av1_picture_desc kf_mvs = desc8;
        struct virgl_av1_picture_desc inter_mvs = desc8;
        struct vt_av1_seq_state seq_kf, seq_inter_0, seq_inter_1;
        struct vt_av1_frame_plan plan;
        uint8_t fh_obu[VT_AV1_MAX_FRM_HDR_BYTES];
        size_t fh_len = 0;

        kf_mvs.picture_parameter.seq_info_fields.enable_order_hint = 1;
        kf_mvs.picture_parameter.seq_info_fields.ref_frame_mvs = 0;
        kf_mvs.picture_parameter.pic_info_fields.use_ref_frame_mvs = 0;
        vt_av1_extract_seq_state(&kf_mvs, &seq_kf);

        inter_mvs = kf_mvs;
        inter_mvs.picture_parameter.pic_info_fields.frame_type = 1;
        inter_mvs.picture_parameter.pic_info_fields.use_ref_frame_mvs = 1;
        inter_mvs.picture_parameter.seq_info_fields.ref_frame_mvs = 0;
        vt_av1_extract_seq_state(&inter_mvs, &seq_inter_0);
        inter_mvs.picture_parameter.seq_info_fields.ref_frame_mvs = 1;
        vt_av1_extract_seq_state(&inter_mvs, &seq_inter_1);

        CHECK_GOTO(vt_av1_seq_state_equal(&seq_kf, &seq_inter_0) &&
                   vt_av1_seq_state_equal(&seq_kf, &seq_inter_1),
                   "AV1 seq_state ignores per-frame ref_frame_mvs changes", out);

        inter_mvs.picture_parameter.seq_info_fields.ref_frame_mvs = 0;
        vt_av1_dpb_reset(&dpb);
        dpb.slots[0].valid = true;
        dpb.slots[0].vbuf_id = 400u;
        memset(&plan, 0, sizeof(plan));
        plan.refresh_frame_flags = 1u << 1;
        CHECK_GOTO(vt_av1_build_frame_header_obu(&inter_mvs, &dpb, &plan,
                                                 fh_obu, sizeof(fh_obu), &fh_len) == 0 &&
                   fh_len > 2u,
                   "AV1 frame header builds with use_ref_frame_mvs=1 and seq.ref_frame_mvs=0", out);
    }

    /* Regression: shadow DPB surface reuse after a KEY_FRAME retains the newest
     * frame with a recycled vbuf_id instead of evicting it for a stale slot. */
    {
        struct virgl_av1_picture_desc f_inter = desc8;
        unsigned kept_slot = VT_AV1_NUM_REF_FRAMES;

        vt_av1_dpb_reset(&dpb);
        CHECK_GOTO(vt_av1_build_temporal_unit(&desc8, 500u,
                                              av1_keyframe_8bit_bs, sizeof(av1_keyframe_8bit_bs),
                                              true, &dpb, &tu_buf, &tu_len, &tu_cap,
                                              VT_MAX_BITSTREAM_BYTES, &expect_frame) == 0,
                   "reuse test: keyframe populates all 8 DPB slots with vbuf_id=500", out);

        f_inter.picture_parameter.pic_info_fields.frame_type = 1;
        f_inter.picture_parameter.order_hint = 2;
        f_inter.ref[0] = 500u;
        CHECK_GOTO(vt_av1_build_temporal_unit(&f_inter, 500u,
                                              av1_keyframe_8bit_bs, sizeof(av1_keyframe_8bit_bs),
                                              false, &dpb, &tu_buf, &tu_len, &tu_cap,
                                              VT_MAX_BITSTREAM_BYTES, &expect_frame) == 0,
                   "reuse test: inter frame reuses vbuf_id=500", out);

        for (unsigned s = 0; s < VT_AV1_NUM_REF_FRAMES; s++) {
            if (dpb.slots[s].valid && dpb.slots[s].vbuf_id == 500u) {
                CHECK_GOTO(kept_slot == VT_AV1_NUM_REF_FRAMES,
                           "reuse test: stale keyframe slots cleared vbuf_id=500", out);
                kept_slot = s;
                CHECK_GOTO(dpb.slots[s].order_hint == 2u,
                           "reuse test: only newest frame keeps vbuf_id=500", out);
            }
        }
        CHECK_GOTO(kept_slot < VT_AV1_NUM_REF_FRAMES,
                   "reuse test: newest frame with vbuf_id=500 is in DPB", out);

        f_inter.picture_parameter.order_hint = 4;
        f_inter.ref[0] = 500u;
        CHECK_GOTO(vt_av1_build_temporal_unit(&f_inter, 501u,
                                              av1_keyframe_8bit_bs, sizeof(av1_keyframe_8bit_bs),
                                              false, &dpb, &tu_buf, &tu_len, &tu_cap,
                                              VT_MAX_BITSTREAM_BYTES, &expect_frame) == 0,
                   "reuse test: subsequent inter frame with vbuf_id=501", out);
        CHECK_GOTO(dpb.slots[kept_slot].valid &&
                   dpb.slots[kept_slot].vbuf_id == 500u &&
                   dpb.slots[kept_slot].order_hint == 2u,
                   "reuse test: newest vbuf_id=500 frame retained after next frame", out);

        /* Duplicate eviction pass must evict older lru_seq copy, never newer one. */
        vt_av1_dpb_reset(&dpb);
        for (unsigned s = 0; s < VT_AV1_NUM_REF_FRAMES; s++) {
            dpb.slots[s].valid = true;
            dpb.slots[s].vbuf_id = 600u + s;
            dpb.slots[s].lru_seq = 10u + s;
        }
        dpb.slots[0].vbuf_id = 555u;
        dpb.slots[0].order_hint = 9u;
        dpb.slots[0].lru_seq = 50u;
        dpb.slots[3].vbuf_id = 555u;
        dpb.slots[3].order_hint = 1u;
        dpb.slots[3].lru_seq = 5u;
        dpb.seq_counter = 50u;

        f_inter.picture_parameter.pic_info_fields.frame_type = 2;
        f_inter.picture_parameter.order_hint = 12;
        memset(f_inter.ref, 0, sizeof(f_inter.ref));
        CHECK_GOTO(vt_av1_build_temporal_unit(&f_inter, 700u,
                                              av1_keyframe_8bit_bs, sizeof(av1_keyframe_8bit_bs),
                                              false, &dpb, &tu_buf, &tu_len, &tu_cap,
                                              VT_MAX_BITSTREAM_BYTES, &expect_frame) == 0,
                   "duplicate eviction test: intra-only frame succeeds", out);
        CHECK_GOTO(dpb.slots[0].vbuf_id == 555u && dpb.slots[0].order_hint == 9u &&
                   dpb.slots[3].vbuf_id == 700u,
                   "duplicate eviction evicts older lru_seq slot and preserves newer copy", out);
    }

    /* Regression: hidden showable KEY_FRAME preserves other DPB slots instead
     * of triggering AV1 6.8.2 refresh_frame_flags=0xFF on show_existing_frame. */
    {
        struct virgl_av1_picture_desc f_inter = desc8;
        struct virgl_av1_picture_desc fwd_kf = desc8;
        unsigned count_fwd = 0;
        bool kept_inter = false;

        vt_av1_dpb_reset(&dpb);
        CHECK_GOTO(vt_av1_build_temporal_unit(&desc8, 800u,
                                              av1_keyframe_8bit_bs, sizeof(av1_keyframe_8bit_bs),
                                              true, &dpb, &tu_buf, &tu_len, &tu_cap,
                                              VT_MAX_BITSTREAM_BYTES, &expect_frame) == 0,
                   "fwd keyframe test: initial keyframe", out);

        f_inter.picture_parameter.pic_info_fields.frame_type = 1;
        f_inter.picture_parameter.order_hint = 4;
        f_inter.ref[0] = 800u;
        CHECK_GOTO(vt_av1_build_temporal_unit(&f_inter, 801u,
                                              av1_keyframe_8bit_bs, sizeof(av1_keyframe_8bit_bs),
                                              false, &dpb, &tu_buf, &tu_len, &tu_cap,
                                              VT_MAX_BITSTREAM_BYTES, &expect_frame) == 0,
                   "fwd keyframe test: inter frame vbuf_id=801", out);

        fwd_kf.picture_parameter.pic_info_fields.frame_type = 0;
        fwd_kf.picture_parameter.pic_info_fields.show_frame = 0;
        fwd_kf.picture_parameter.pic_info_fields.showable_frame = 1;
        fwd_kf.picture_parameter.order_hint = 10;
        CHECK_GOTO(vt_av1_build_temporal_unit(&fwd_kf, 802u,
                                              av1_keyframe_8bit_bs, sizeof(av1_keyframe_8bit_bs),
                                              false, &dpb, &tu_buf, &tu_len, &tu_cap,
                                              VT_MAX_BITSTREAM_BYTES, &expect_frame) == 0,
                   "fwd keyframe test: hidden showable KEY_FRAME builds", out);
        CHECK_GOTO(expect_frame && tu_len >= 6u &&
                   tu_buf[2] == 0x1Au && ((tu_buf[4] >> 5) & 0x3u) == 2u,
                   "fwd keyframe synthesized as INTRA_ONLY in frame header", out);
        for (unsigned s = 0; s < VT_AV1_NUM_REF_FRAMES; s++) {
            if (dpb.slots[s].valid && dpb.slots[s].vbuf_id == 802u)
                count_fwd++;
            if (dpb.slots[s].valid && dpb.slots[s].vbuf_id == 801u)
                kept_inter = true;
        }
        CHECK_GOTO(count_fwd == 1u && kept_inter,
                   "hidden showable KEY_FRAME updates one slot and preserves existing DPB slots", out);
    }

    /* Regression: out-of-range seg_info.feature_data is rejected cleanly. */
    {
        bad = desc8;
        bad.picture_parameter.seg_info.segment_info_fields.enabled = 1;
        bad.picture_parameter.seg_info.feature_mask[0] = 1u << 0;
        bad.picture_parameter.seg_info.feature_data[0][0] = 256;
        CHECK_GOTO(vt_av1_build_temporal_unit(&bad, 900u,
                                              av1_keyframe_8bit_bs, sizeof(av1_keyframe_8bit_bs),
                                              false, &dpb, &tu_buf, &tu_len, &tu_cap,
                                              VT_MAX_BITSTREAM_BYTES, &expect_frame) != 0,
                   "reject out-of-range signed AV1 seg_info.feature_data (+256)", out);

        bad.picture_parameter.seg_info.feature_data[0][0] = -256;
        CHECK_GOTO(vt_av1_build_temporal_unit(&bad, 901u,
                                              av1_keyframe_8bit_bs, sizeof(av1_keyframe_8bit_bs),
                                              false, &dpb, &tu_buf, &tu_len, &tu_cap,
                                              VT_MAX_BITSTREAM_BYTES, &expect_frame) != 0,
                   "reject out-of-range signed AV1 seg_info.feature_data (-256)", out);

        bad = desc8;
        bad.picture_parameter.seg_info.segment_info_fields.enabled = 1;
        bad.picture_parameter.seg_info.feature_mask[0] = 1u << 5;
        bad.picture_parameter.seg_info.feature_data[0][5] = -1;
        CHECK_GOTO(vt_av1_build_temporal_unit(&bad, 902u,
                                              av1_keyframe_8bit_bs, sizeof(av1_keyframe_8bit_bs),
                                              false, &dpb, &tu_buf, &tu_len, &tu_cap,
                                              VT_MAX_BITSTREAM_BYTES, &expect_frame) != 0,
                   "reject negative unsigned AV1 seg_info.feature_data", out);

        bad.picture_parameter.seg_info.feature_data[0][5] = 8;
        CHECK_GOTO(vt_av1_build_temporal_unit(&bad, 903u,
                                              av1_keyframe_8bit_bs, sizeof(av1_keyframe_8bit_bs),
                                              false, &dpb, &tu_buf, &tu_len, &tu_cap,
                                              VT_MAX_BITSTREAM_BYTES, &expect_frame) != 0,
                   "reject >max unsigned AV1 seg_info.feature_data", out);
    }

    {
        struct virgl_av1_picture_desc mesa_uniform = desc8;
        static const uint8_t four_tile_bs[16] = {
            0x01u, 0x02u, 0x03u, 0x04u,
            0x05u, 0x06u, 0x07u, 0x08u,
            0x09u, 0x0au, 0x0bu, 0x0cu,
            0x0du, 0x0eu, 0x0fu, 0x10u,
        };

        mesa_uniform.picture_parameter.seq_info_fields.use_128x128_superblock = 1;
        mesa_uniform.picture_parameter.frame_width = 1920;
        mesa_uniform.picture_parameter.frame_height = 1080;
        mesa_uniform.picture_parameter.max_width = 1920;
        mesa_uniform.picture_parameter.max_height = 1080;
        mesa_uniform.picture_parameter.pic_info_fields.uniform_tile_spacing_flag = 1;
        mesa_uniform.picture_parameter.tile_cols = 2;
        mesa_uniform.picture_parameter.tile_rows = 2;
        mesa_uniform.picture_parameter.width_in_sbs[0] = 8;
        mesa_uniform.picture_parameter.width_in_sbs[1] = 8;
        mesa_uniform.picture_parameter.height_in_sbs[0] = 5;
        mesa_uniform.picture_parameter.height_in_sbs[1] = 5;
        mesa_uniform.slice_parameter.slice_count = 4;
        for (unsigned t = 0; t < 4u; t++) {
            mesa_uniform.slice_parameter.slice_data_offset[t] = t * 4u;
            mesa_uniform.slice_parameter.slice_data_size[t] = 4u;
            mesa_uniform.slice_parameter.slice_data_row[t] = (uint16_t)(t / 2u);
            mesa_uniform.slice_parameter.slice_data_col[t] = (uint16_t)(t % 2u);
        }
        vt_av1_dpb_reset(&dpb);
        CHECK_GOTO(vt_av1_build_temporal_unit(&mesa_uniform, 950u,
                                              four_tile_bs, sizeof(four_tile_bs),
                                              true, &dpb, &tu_buf, &tu_len, &tu_cap,
                                              VT_MAX_BITSTREAM_BYTES, &expect_frame) == 0,
                   "accept Mesa unclamped 1920x1080 uniform 2x2 tiles", out);
        CHECK_GOTO(expect_frame && tu_len > sizeof(four_tile_bs),
                   "1920x1080 uniform 2x2 tile temporal unit built", out);

        mesa_uniform.picture_parameter.width_in_sbs[1] = 9;
        CHECK_GOTO(vt_av1_build_temporal_unit(&mesa_uniform, 951u,
                                              four_tile_bs, sizeof(four_tile_bs),
                                              true, &dpb, &tu_buf, &tu_len, &tu_cap,
                                              VT_MAX_BITSTREAM_BYTES, &expect_frame) != 0,
                   "reject invalid uniform tile width_in_sbs", out);
    }

    {
        struct virgl_av1_picture_desc pyr = desc8;
        static const uint8_t pyr_ohs[VT_AV1_NUM_REF_FRAMES] = {
            0u, 32u, 16u, 8u, 4u, 2u, 1u, 3u
        };

        vt_av1_dpb_reset(&dpb);
        for (unsigned s = 0; s < VT_AV1_NUM_REF_FRAMES; s++) {
            dpb.slots[s].valid = true;
            dpb.slots[s].vbuf_id = 1000u + s;
            dpb.slots[s].order_hint = pyr_ohs[s];
            dpb.slots[s].frame_type = (s == 0u) ? 0u : 1u;
            dpb.slots[s].was_golden = (s == 0u);
            dpb.slots[s].lru_seq = (uint64_t)(s + 1u);
            pyr.ref[s] = 1000u + s;
        }
        dpb.seq_counter = VT_AV1_NUM_REF_FRAMES;

        pyr.picture_parameter.seq_info_fields.enable_order_hint = 1;
        pyr.picture_parameter.order_hint_bits_minus_1 = 6;
        pyr.picture_parameter.pic_info_fields.frame_type = 1;
        pyr.picture_parameter.pic_info_fields.show_frame = 0;
        pyr.picture_parameter.pic_info_fields.showable_frame = 1;
        pyr.picture_parameter.order_hint = 6;
        pyr.picture_parameter.primary_ref_frame = 2;
        pyr.picture_parameter.ref_frame_idx[0] = 4;
        pyr.picture_parameter.ref_frame_idx[1] = 7;
        pyr.picture_parameter.ref_frame_idx[2] = 5;
        pyr.picture_parameter.ref_frame_idx[3] = 0;
        pyr.picture_parameter.ref_frame_idx[4] = 3;
        pyr.picture_parameter.ref_frame_idx[5] = 6;
        pyr.picture_parameter.ref_frame_idx[6] = 1;

        CHECK_GOTO(vt_av1_build_temporal_unit(&pyr, 1008u,
                                              av1_keyframe_8bit_bs, sizeof(av1_keyframe_8bit_bs),
                                              false, &dpb, &tu_buf, &tu_len, &tu_cap,
                                              VT_MAX_BITSTREAM_BYTES, &expect_frame) == 0,
                   "full 8-slot alt-ref pyramid frame builds", out);
        CHECK_GOTO(dpb.slots[2].vbuf_id == 1002u && dpb.slots[2].order_hint == 16u &&
                   dpb.slots[6].vbuf_id == 1008u && dpb.slots[6].order_hint == 6u,
                   "preserve future alt-ref and evict oldest past short-term slot", out);

        vt_av1_dpb_reset(&dpb);
        {
            static const uint8_t gop2_ohs[VT_AV1_NUM_REF_FRAMES] = {
                62u, 32u, 80u, 61u, 64u, 63u, 72u, 96u
            };
            for (unsigned s = 0; s < VT_AV1_NUM_REF_FRAMES; s++) {
                dpb.slots[s].valid = true;
                dpb.slots[s].vbuf_id = 1100u + s;
                dpb.slots[s].order_hint = gop2_ohs[s];
                dpb.slots[s].frame_type = 1u;
                dpb.slots[s].was_golden = (s == 1u);
                dpb.slots[s].lru_seq = (uint64_t)(s + 1u);
                pyr.ref[s] = 1100u + s;
            }
            dpb.seq_counter = VT_AV1_NUM_REF_FRAMES;
        }
        pyr.picture_parameter.order_hint = 68;
        pyr.picture_parameter.primary_ref_frame = 4;
        pyr.picture_parameter.ref_frame_idx[0] = 5;
        pyr.picture_parameter.ref_frame_idx[1] = 0;
        pyr.picture_parameter.ref_frame_idx[2] = 3;
        pyr.picture_parameter.ref_frame_idx[3] = 4;
        pyr.picture_parameter.ref_frame_idx[4] = 6;
        pyr.picture_parameter.ref_frame_idx[5] = 1;
        pyr.picture_parameter.ref_frame_idx[6] = 7;

        CHECK_GOTO(vt_av1_build_temporal_unit(&pyr, 1108u,
                                              av1_keyframe_8bit_bs, sizeof(av1_keyframe_8bit_bs),
                                              false, &dpb, &tu_buf, &tu_len, &tu_cap,
                                              VT_MAX_BITSTREAM_BYTES, &expect_frame) == 0,
                   "GOP-boundary alt-ref frame builds", out);
        CHECK_GOTO(dpb.slots[1].vbuf_id == 1101u && dpb.slots[1].was_golden &&
                   dpb.slots[3].vbuf_id == 1108u && dpb.slots[3].order_hint == 68u &&
                   dpb.slots[4].was_golden,
                   "protect previous golden frame over short-term past slot and mark new golden", out);

        vt_av1_dpb_reset(&dpb);
        {
            static const uint8_t svt_ohs[VT_AV1_NUM_REF_FRAMES] = {
                0u, 30u, 32u, 34u, 35u, 38u, 48u, 64u
            };
            for (unsigned s = 0; s < VT_AV1_NUM_REF_FRAMES; s++) {
                dpb.slots[s].valid = true;
                dpb.slots[s].vbuf_id = 1200u + s;
                dpb.slots[s].order_hint = svt_ohs[s];
                dpb.slots[s].frame_type = (s == 0u) ? 0u : 1u;
                dpb.slots[s].was_golden = (s == 0u);
                dpb.slots[s].lru_seq = (uint64_t)(s + 1u);
                pyr.ref[s] = 1200u + s;
            }
            dpb.seq_counter = VT_AV1_NUM_REF_FRAMES;
        }
        pyr.picture_parameter.pic_info_fields.show_frame = 0;
        pyr.picture_parameter.pic_info_fields.showable_frame = 1;
        pyr.picture_parameter.order_hint = 40;
        pyr.picture_parameter.primary_ref_frame = 2;
        pyr.picture_parameter.ref_frame_idx[0] = 2;
        pyr.picture_parameter.ref_frame_idx[1] = 3;
        pyr.picture_parameter.ref_frame_idx[2] = 4;
        pyr.picture_parameter.ref_frame_idx[3] = 2;
        pyr.picture_parameter.ref_frame_idx[4] = 5;
        pyr.picture_parameter.ref_frame_idx[5] = 6;
        pyr.picture_parameter.ref_frame_idx[6] = 7;

        CHECK_GOTO(vt_av1_build_temporal_unit(&pyr, 1208u,
                                              av1_keyframe_8bit_bs, sizeof(av1_keyframe_8bit_bs),
                                              false, &dpb, &tu_buf, &tu_len, &tu_cap,
                                              VT_MAX_BITSTREAM_BYTES, &expect_frame) == 0,
                   "unreferenced keyframe protection frame 35 builds", out);
        CHECK_GOTO(dpb.slots[0].vbuf_id == 1200u && dpb.slots[0].order_hint == 0u &&
                   dpb.slots[1].vbuf_id == 1208u && dpb.slots[1].order_hint == 40u,
                   "evict unreferenced short-term past slot before unreferenced keyframe", out);

        dpb.slots[0].was_golden = false;
        pyr.ref[1] = 1208u;
        pyr.picture_parameter.pic_info_fields.show_frame = 1;
        pyr.picture_parameter.pic_info_fields.showable_frame = 0;
        pyr.picture_parameter.order_hint = 36;
        pyr.picture_parameter.primary_ref_frame = 0;
        pyr.picture_parameter.ref_frame_idx[0] = 4;
        pyr.picture_parameter.ref_frame_idx[1] = 3;
        pyr.picture_parameter.ref_frame_idx[2] = 2;
        pyr.picture_parameter.ref_frame_idx[3] = 0;
        pyr.picture_parameter.ref_frame_idx[4] = 5;
        pyr.picture_parameter.ref_frame_idx[5] = 1;
        pyr.picture_parameter.ref_frame_idx[6] = 6;

        CHECK_GOTO(vt_av1_build_temporal_unit(&pyr, 1209u,
                                              av1_keyframe_8bit_bs, sizeof(av1_keyframe_8bit_bs),
                                              false, &dpb, &tu_buf, &tu_len, &tu_cap,
                                              VT_MAX_BITSTREAM_BYTES, &expect_frame) == 0,
                   "frame 36 referencing preserved keyframe as GOLDEN_FRAME builds", out);
        CHECK_GOTO(dpb.slots[0].vbuf_id == 1200u && dpb.slots[0].order_hint == 0u &&
                   dpb.slots[0].was_golden,
                   "frame 36 resolves GOLDEN_FRAME to preserved keyframe oh=0", out);

        vt_av1_dpb_reset(&dpb);
        dpb.slots[0].valid = true;
        dpb.slots[0].vbuf_id = 1300u;
        dpb.slots[0].order_hint = 48u;
        dpb.slots[0].frame_type = 1u;
        dpb.slots[0].lru_seq = 1u;
        dpb.slots[1].valid = true;
        dpb.slots[1].vbuf_id = 1301u;
        dpb.slots[1].order_hint = 0u;
        dpb.slots[1].frame_type = 0u;
        dpb.slots[1].lru_seq = 2u;
        dpb.slots[2].valid = true;
        dpb.slots[2].vbuf_id = 1302u;
        dpb.slots[2].order_hint = 32u;
        dpb.slots[2].frame_type = 1u;
        dpb.slots[2].lru_seq = 3u;
        dpb.slots[3].valid = true;
        dpb.slots[3].vbuf_id = 1303u;
        dpb.slots[3].order_hint = 40u;
        dpb.slots[3].frame_type = 1u;
        dpb.slots[3].lru_seq = 4u;
        dpb.seq_counter = 4u;

        memset(pyr.ref, 0, sizeof(pyr.ref));
        pyr.ref[0] = 9999u;
        pyr.ref[1] = 1301u;
        pyr.picture_parameter.pic_info_fields.show_frame = 1;
        pyr.picture_parameter.pic_info_fields.showable_frame = 0;
        pyr.picture_parameter.order_hint = 36;
        pyr.picture_parameter.primary_ref_frame = 7;
        for (unsigned r = 0; r < VT_AV1_REFS_PER_FRAME; r++)
            pyr.picture_parameter.ref_frame_idx[r] = (r == 3u) ? 0u : 1u;

        CHECK_GOTO(vt_av1_build_temporal_unit(&pyr, 1310u,
                                              av1_keyframe_8bit_bs, sizeof(av1_keyframe_8bit_bs),
                                              false, &dpb, &tu_buf, &tu_len, &tu_cap,
                                              VT_MAX_BITSTREAM_BYTES, &expect_frame) == 0,
                   "DPB-miss fallback frame builds", out);
        CHECK_GOTO(dpb.slots[2].was_golden && !dpb.slots[0].was_golden && !dpb.slots[1].was_golden,
                   "DPB-miss fallback selects closest past slot instead of future alt-ref", out);

        vt_av1_dpb_reset(&dpb);
        CHECK_GOTO(!vt_av1_dpb_has_valid(&dpb), "empty DPB reports no valid slots", out);
        CHECK_GOTO(vt_av1_build_temporal_unit(&pyr, 1311u,
                                              av1_keyframe_8bit_bs, sizeof(av1_keyframe_8bit_bs),
                                              false, &dpb, &tu_buf, &tu_len, &tu_cap,
                                              VT_MAX_BITSTREAM_BYTES, &expect_frame) != 0,
                   "reject inter frame when AV1 DPB has no valid reference slots", out);
    }

    puts("PASS: AV1 syntax, av1C, DPB, temporal unit synthesis, and untrusted-guest validation");
    ok = true;
out:
    free(tu_buf);
    return ok;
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

static unsigned stub_fbo_gen_count = 0;
static unsigned stub_fbo_del_count = 0;

static void GLAPIENTRY stub_gen_fbos(GLsizei count, GLuint *names)
{
    stub_fbo_gen_count += (unsigned)count;
    for (GLsizei i = 0; i < count; i++)
        names[i] = (GLuint)(i + 1);
}

static void GLAPIENTRY stub_delete_fbos(GLsizei count, UNUSED const GLuint *names)
{
    stub_fbo_del_count += (unsigned)count;
}

static GLuint stub_bound_tex_2d = 0;
static unsigned stub_tex_upload_count = 0;
static GLuint stub_tex_upload_ids[16];
static unsigned stub_color_mask_global_calls = 0;
static unsigned stub_color_maski_other_idx = 0;
static unsigned stub_color_maski_zero_calls = 0;
static GLenum stub_client_wait_sync_result = GL_ALREADY_SIGNALED;
static bool stub_fence_sync_fail = false;
static unsigned stub_fence_sync_created = 0;
static unsigned stub_fence_sync_deleted = 0;
static unsigned stub_wait_sync_calls = 0;
static unsigned stub_finish_calls = 0;

static GLsync GLAPIENTRY stub_fence_sync(UNUSED GLenum condition, UNUSED GLbitfield flags)
{
    if (stub_fence_sync_fail)
        return NULL;
    stub_fence_sync_created++;
    return (GLsync)(uintptr_t)(0x1000u + stub_fence_sync_created);
}
static GLenum GLAPIENTRY stub_client_wait_sync(UNUSED GLsync sync, UNUSED GLbitfield flags,
                                               UNUSED GLuint64 timeout)
{
    return stub_client_wait_sync_result;
}
static void GLAPIENTRY stub_wait_sync(UNUSED GLsync sync, UNUSED GLbitfield flags,
                                      UNUSED GLuint64 timeout)
{
    stub_wait_sync_calls++;
}
static void GLAPIENTRY stub_delete_sync(GLsync sync)
{
    if (sync)
        stub_fence_sync_deleted++;
}

static void GLAPIENTRY stub_bind_texture(GLenum target, GLuint name)
{
    if (target == GL_TEXTURE_2D)
        stub_bound_tex_2d = name;
}
static void GLAPIENTRY stub_bind_name(UNUSED GLenum target, UNUSED GLuint name) {}
static void GLAPIENTRY stub_delete_names(UNUSED GLsizei count, UNUSED const GLuint *names) {}
static void GLAPIENTRY stub_bind_buffer(UNUSED GLenum target, UNUSED GLuint buffer) {}
static void *GLAPIENTRY stub_map_buffer_range(UNUSED GLenum target, UNUSED GLintptr offset,
                                              UNUSED GLsizeiptr length, UNUSED GLbitfield access)
{
    return NULL;
}
static GLboolean GLAPIENTRY stub_unmap_buffer(UNUSED GLenum target) { return GL_TRUE; }
static void GLAPIENTRY stub_buffer_sub_data(UNUSED GLenum target, UNUSED GLintptr offset,
                                            UNUSED GLsizeiptr size, UNUSED const void *data) {}
static void GLAPIENTRY stub_active_texture(UNUSED GLenum texture) {}
static GLboolean GLAPIENTRY stub_is_enabled(UNUSED GLenum cap) { return GL_FALSE; }
static void GLAPIENTRY stub_get_booleanv(UNUSED GLenum pname, GLboolean *params)
{
    params[0] = GL_TRUE;
    params[1] = GL_TRUE;
    params[2] = GL_TRUE;
    params[3] = GL_TRUE;
}
static void GLAPIENTRY stub_get_booleani_v(UNUSED GLenum pname, UNUSED GLuint index, GLboolean *params)
{
    params[0] = GL_TRUE;
    params[1] = GL_FALSE;
    params[2] = GL_TRUE;
    params[3] = GL_FALSE;
}
static void GLAPIENTRY stub_enable_disable(UNUSED GLenum cap) {}
static void GLAPIENTRY stub_color_mask(UNUSED GLboolean r, UNUSED GLboolean g,
                                       UNUSED GLboolean b, UNUSED GLboolean a)
{
    stub_color_mask_global_calls++;
}
static void GLAPIENTRY stub_color_maski(GLuint index, UNUSED GLboolean r, UNUSED GLboolean g,
                                        UNUSED GLboolean b, UNUSED GLboolean a)
{
    if (index == 0)
        stub_color_maski_zero_calls++;
    else
        stub_color_maski_other_idx++;
}
static void GLAPIENTRY stub_pixel_storei(UNUSED GLenum pname, UNUSED GLint param) {}
static void GLAPIENTRY stub_tex_parameteri(UNUSED GLenum target, UNUSED GLenum pname, UNUSED GLint param) {}
static void GLAPIENTRY stub_flush(void) {}
static void GLAPIENTRY stub_finish(void)
{
    stub_finish_calls++;
}
static void GLAPIENTRY stub_tex_sub_image_2d(GLenum target, UNUSED GLint level,
                                             UNUSED GLint xoffset, UNUSED GLint yoffset,
                                             UNUSED GLsizei width, UNUSED GLsizei height,
                                             UNUSED GLenum format, UNUSED GLenum type,
                                             UNUSED const void *pixels)
{
    if (target == GL_TEXTURE_2D && stub_tex_upload_count < 16u)
        stub_tex_upload_ids[stub_tex_upload_count++] = stub_bound_tex_2d;
}
static bool stub_get_tex_active = false;
static void GLAPIENTRY stub_get_tex_image(UNUSED GLenum target, UNUSED GLint level,
                                          GLenum format, UNUSED GLenum type,
                                          void *pixels)
{
    if (!pixels || !stub_get_tex_active)
        return;
    if (format == GL_RED)
        memset(pixels, 0x80u, 64u * 64u);
    else if (format == GL_RG)
        memset(pixels, 0x80u, 32u * 32u * 2u);
}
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
    epoxy_glGenFramebuffers = stub_gen_fbos;
    epoxy_glGenRenderbuffers = stub_gen_names;
    epoxy_glBindTexture = stub_bind_texture;
    epoxy_glBindFramebuffer = stub_bind_name;
    epoxy_glBindRenderbuffer = stub_bind_name;
    epoxy_glBindBufferARB = stub_bind_buffer;
    epoxy_glMapBufferRange = stub_map_buffer_range;
    epoxy_glUnmapBuffer = stub_unmap_buffer;
    epoxy_glBufferSubData = stub_buffer_sub_data;
    epoxy_glActiveTexture = stub_active_texture;
    epoxy_glIsEnabled = stub_is_enabled;
    epoxy_glGetBooleanv = stub_get_booleanv;
    epoxy_glGetBooleani_v = stub_get_booleani_v;
    epoxy_glEnable = stub_enable_disable;
    epoxy_glDisable = stub_enable_disable;
    epoxy_glColorMask = stub_color_mask;
    epoxy_glColorMaski = stub_color_maski;
    epoxy_glPixelStorei = stub_pixel_storei;
    epoxy_glTexParameteri = stub_tex_parameteri;
    epoxy_glGetTexImage = stub_get_tex_image;
    epoxy_glTexSubImage2D = stub_tex_sub_image_2d;
    epoxy_glFlush = stub_flush;
    epoxy_glFinish = stub_finish;
    epoxy_glFenceSync = stub_fence_sync;
    epoxy_glClientWaitSync = stub_client_wait_sync;
    epoxy_glWaitSync = stub_wait_sync;
    epoxy_glDeleteSync = stub_delete_sync;
    epoxy_glDeleteTextures = stub_delete_names;
    epoxy_glDeleteFramebuffers = stub_delete_fbos;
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

static bool require_vt_hw(void)
{
    const char *env = getenv("OMARCHY_REQUIRE_VT");
    return env != NULL && strcmp(env, "1") == 0;
}

static bool test_caps_and_resource_limits(void)
{
    bool ok = false;
    struct expected_vcap {
        uint32_t profile;
        uint32_t entrypoint;
        uint32_t max_w;
        uint32_t max_h;
        uint32_t max_lvl;
        uint32_t fmt;
    };
    static const struct expected_vcap expected_dec[5] = {
        { 8u,  1u, 4096u, 4096u, 52u,  PIPE_FORMAT_NV12 },
        { 9u,  1u, 4096u, 4096u, 52u,  PIPE_FORMAT_NV12 },
        { 11u, 1u, 4096u, 4096u, 52u,  PIPE_FORMAT_NV12 },
        { 15u, 1u, 8192u, 8192u, 186u, PIPE_FORMAT_NV12 },
        { 16u, 1u, 8192u, 8192u, 186u, PIPE_FORMAT_P010 },
    };
    static const struct expected_vcap expected_av1_dec = {
        PIPE_VIDEO_PROFILE_AV1_MAIN, PIPE_VIDEO_ENTRYPOINT_BITSTREAM,
        VT_AV1_MAX_WIDTH, VT_AV1_MAX_HEIGHT, 17u, PIPE_FORMAT_NV12
    };
    static const struct expected_vcap expected_enc[5] = {
        { 8u,  4u, 4096u, 4096u, 52u,  PIPE_FORMAT_NV12 },
        { 9u,  4u, 4096u, 4096u, 52u,  PIPE_FORMAT_NV12 },
        { 11u, 4u, 4096u, 4096u, 52u,  PIPE_FORMAT_NV12 },
        { 15u, 4u, 8192u, 4320u, 186u, PIPE_FORMAT_NV12 },
        { 16u, 4u, 8192u, 4320u, 186u, PIPE_FORMAT_P010 },
    };
    struct expected_vcap expected[11];
    unsigned expected_count = 0;
#ifdef __APPLE__
    bool av1_ok = VTIsHardwareDecodeSupported(kCMVideoCodecType_AV1);
#else
    bool av1_ok = false;
#endif
    union virgl_caps caps;
    struct virgl_video_codec *codecs[VT_MAX_ACTIVE_CODECS];
    struct virgl_video_buffer *buffers[VT_MAX_ACTIVE_BUFFERS];

    for (unsigned i = 0; i < 5u; i++)
        expected[expected_count++] = expected_dec[i];
    if (av1_ok)
        expected[expected_count++] = expected_av1_dec;
    for (unsigned i = 0; i < 5u; i++)
        expected[expected_count++] = expected_enc[i];

    memset(codecs, 0, sizeof(codecs));
    memset(buffers, 0, sizeof(buffers));

    install_gl_stubs();
    vrend_state.use_core_profile = true;
    vrend_video_fini();

    memset(&caps, 0xff, sizeof(caps));
    vrend_renderer_fill_caps(VIRTGPU_DRM_CAPSET_VIRGL2,
                             VREND_CAPSET_VIRGL2_MAX_VERSION, &caps);
    CHECK_GOTO(caps.v2.num_video_caps == 0u,
               "num_video_caps == 0 when video is uninitialized", out);

    CHECK_GOTO(vrend_video_init(-1) == 0, "vrend_video_init(-1) succeeds", out);
    memset(&caps, 0, sizeof(caps));
    vrend_renderer_fill_caps(VIRTGPU_DRM_CAPSET_VIRGL2,
                             VREND_CAPSET_VIRGL2_MAX_VERSION, &caps);
    if (caps.v2.num_video_caps == 0u) {
        CHECK_GOTO(!require_vt_hw(),
                   "OMARCHY_REQUIRE_VT=1 set but VideoToolbox hardware decode unavailable", out);
        puts("SKIP: VideoToolbox hardware decode unavailable; skipping caps assertion");
    } else {
        bool saw_av1_dec = false;
        bool saw_av1_enc = false;

        CHECK_GOTO(caps.v2.num_video_caps == expected_count,
                   "num_video_caps matches expected H.264/HEVC/AV1 entries", out);
        for (unsigned i = 0; i < expected_count; i++) {
            const struct virgl_video_caps *vc = &caps.v2.video_caps[i];
            if (vc->profile == PIPE_VIDEO_PROFILE_AV1_MAIN &&
                vc->entrypoint == PIPE_VIDEO_ENTRYPOINT_BITSTREAM)
                saw_av1_dec = true;
            if (vc->profile == PIPE_VIDEO_PROFILE_AV1_MAIN &&
                vc->entrypoint == PIPE_VIDEO_ENTRYPOINT_ENCODE)
                saw_av1_enc = true;
            CHECK_GOTO(vc->profile == expected[i].profile &&
                       vc->entrypoint == expected[i].entrypoint &&
                       vc->max_width == expected[i].max_w &&
                       vc->max_height == expected[i].max_h &&
                       vc->max_level == expected[i].max_lvl &&
                       vc->prefered_format == expected[i].fmt &&
                       vc->max_macroblocks == 65535u &&
                       vc->npot_texture == 1u &&
                       vc->supports_progressive == 1u &&
                       vc->supports_interlaced == 0u,
                       "virgl_video_caps entry matches Mesa 26.3 VideoToolbox contract", out);
        }
        CHECK_GOTO(saw_av1_dec == av1_ok,
                   "AV1 decode cap matches VTIsHardwareDecodeSupported(kCMVideoCodecType_AV1)", out);
        CHECK_GOTO(!saw_av1_enc, "AV1 encode is never advertised", out);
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
            CHECK_GOTO(codecs[i] != NULL, "allocate codec within VT_MAX_ACTIVE_CODECS", out);
        }
        CHECK_GOTO(virgl_video_create_codec(&cargs) == NULL,
                   "reject codec beyond VT_MAX_ACTIVE_CODECS", out);
        for (unsigned i = 0; i < VT_MAX_ACTIVE_CODECS; i++) {
            virgl_video_destroy_codec(codecs[i]);
            codecs[i] = NULL;
        }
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
            CHECK_GOTO(buffers[i] != NULL, "allocate buffer within VT_MAX_ACTIVE_BUFFERS", out);
        }
        CHECK_GOTO(virgl_video_create_buffer(&bargs) == NULL,
                   "reject buffer beyond VT_MAX_ACTIVE_BUFFERS", out);
        for (unsigned i = 0; i < VT_MAX_ACTIVE_BUFFERS; i++) {
            virgl_video_destroy_buffer(buffers[i]);
            buffers[i] = NULL;
        }

        bargs.format = PIPE_FORMAT_YV12;
        buffers[0] = virgl_video_create_buffer(&bargs);
        CHECK_GOTO(buffers[0] != NULL, "accept PIPE_FORMAT_YV12 3-plane video buffer", out);
        virgl_video_destroy_buffer(buffers[0]);
        buffers[0] = NULL;

        bargs.format = PIPE_FORMAT_IYUV;
        buffers[0] = virgl_video_create_buffer(&bargs);
        CHECK_GOTO(buffers[0] != NULL, "accept PIPE_FORMAT_IYUV 3-plane video buffer", out);
        virgl_video_destroy_buffer(buffers[0]);
        buffers[0] = NULL;
    }

    vrend_video_fini();
    memset(&caps, 0xff, sizeof(caps));
    vrend_renderer_fill_caps(VIRTGPU_DRM_CAPSET_VIRGL2,
                             VREND_CAPSET_VIRGL2_MAX_VERSION, &caps);
    CHECK_GOTO(caps.v2.num_video_caps == 0u,
               "num_video_caps resets to 0 after vrend_video_fini()", out);

    puts("PASS: vrend_renderer_fill_caps and codec/buffer cap limits verified");
    ok = true;
out:
    for (unsigned i = 0; i < VT_MAX_ACTIVE_CODECS; i++) {
        if (codecs[i])
            virgl_video_destroy_codec(codecs[i]);
    }
    for (unsigned i = 0; i < VT_MAX_ACTIVE_BUFFERS; i++) {
        if (buffers[i])
            virgl_video_destroy_buffer(buffers[i]);
    }
    vrend_video_fini();
    return ok;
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

        if (y_base && uv_base) {
            if (dmabuf->is_16bit) {
                for (size_t row = 0; row < y_h; row++) {
                    uint16_t *y_row = (uint16_t *)(y_base + row * y_bpr);
                    for (size_t col = 0; col < y_w; col++)
                        y_row[col] = (uint16_t)((col < y_w / 2u) ? (210u << 8) : (45u << 8));
                }
                for (size_t row = 0; row < uv_h; row++) {
                    uint16_t *uv_row = (uint16_t *)(uv_base + row * uv_bpr);
                    for (size_t col = 0; col < uv_w * 2u; col++)
                        uv_row[col] = (uint16_t)(128u << 8);
                }
            } else {
                for (size_t row = 0; row < y_h; row++) {
                    for (size_t col = 0; col < y_w; col++)
                        y_base[row * y_bpr + col] = (col < y_w / 2u) ? 210u : 45u;
                }
                for (size_t row = 0; row < uv_h; row++) {
                    for (size_t col = 0; col < uv_w * 2u; col++)
                        uv_base[row * uv_bpr + col] = 128u;
                }
            }
            rt_state.upload_called = true;
            if (dmabuf->upload_status)
                *dmabuf->upload_status = 0;
        }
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
            if (dmabuf->is_16bit) {
                const uint16_t *y_row = (const uint16_t *)(y_base + 64u * y_bpr);
                const uint16_t *uv_row = (const uint16_t *)(uv_base + 32u * uv_bpr);
                rt_state.left_luma = (uint8_t)(y_row[32u] >> 8);
                rt_state.right_luma = (uint8_t)(y_row[96u] >> 8);
                rt_state.mid_cb = (uint8_t)(uv_row[64u] >> 8);
                rt_state.mid_cr = (uint8_t)(uv_row[65u] >> 8);
            } else {
                rt_state.left_luma = y_base[64u * y_bpr + 32u];
                rt_state.right_luma = y_base[64u * y_bpr + 96u];
                rt_state.mid_cb = uv_base[32u * uv_bpr + 64u];
                rt_state.mid_cr = uv_base[32u * uv_bpr + 65u];
            }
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
    if (out_vcl_avcc)
        *out_vcl_avcc = lp_buf;
    else
        free(lp_buf);
    if (out_vcl_len)
        *out_vcl_len = lp_len;
}

static void skip_hevc_profile_tier_level(struct vt_ebsp_reader *r,
                                         unsigned max_sub_layers_minus1)
{
    bool sub_prof[8] = { false };
    bool sub_lvl[8] = { false };

    (void)vt_ebsp_get_u(r, 8u);
    (void)vt_ebsp_get_u(r, 32u);
    (void)vt_ebsp_get_u(r, 16u);
    (void)vt_ebsp_get_u(r, 32u);
    (void)vt_ebsp_get_u(r, 8u);
    for (unsigned i = 0; i < max_sub_layers_minus1 && i < 8u && !r->eof; i++) {
        sub_prof[i] = vt_ebsp_get_bit(r) != 0;
        sub_lvl[i] = vt_ebsp_get_bit(r) != 0;
    }
    if (max_sub_layers_minus1 > 0) {
        for (unsigned i = max_sub_layers_minus1; i < 8u && !r->eof; i++)
            (void)vt_ebsp_get_u(r, 2u);
    }
    for (unsigned i = 0; i < max_sub_layers_minus1 && i < 8u && !r->eof; i++) {
        if (sub_prof[i]) {
            (void)vt_ebsp_get_u(r, 8u);
            (void)vt_ebsp_get_u(r, 32u);
            (void)vt_ebsp_get_u(r, 16u);
            (void)vt_ebsp_get_u(r, 32u);
        }
        if (sub_lvl[i])
            (void)vt_ebsp_get_u(r, 8u);
    }
}

static void skip_hevc_scaling_list_data(struct vt_ebsp_reader *r)
{
    for (unsigned size_id = 0; size_id < 4u && !r->eof; size_id++) {
        unsigned num_matrices = (size_id == 3u) ? 2u : 6u;
        for (unsigned matrix_id = 0; matrix_id < num_matrices && !r->eof; matrix_id++) {
            if (!vt_ebsp_get_bit(r)) {
                (void)vt_ebsp_get_ue(r);
            } else {
                unsigned coef_num = (size_id == 0u) ? 16u : 64u;
                if (size_id > 1u)
                    (void)vt_ebsp_get_se(r);
                for (unsigned i = 0; i < coef_num && !r->eof; i++)
                    (void)vt_ebsp_get_se(r);
            }
        }
    }
}

static void populate_hevc_desc_from_encoded_annexb(const uint8_t *annexb,
                                                   size_t annexb_len,
                                                   enum pipe_video_profile profile,
                                                   struct virgl_h265_picture_desc *out_desc,
                                                   uint32_t *out_coded_w,
                                                   uint32_t *out_coded_h,
                                                   uint8_t **out_vcl_hvcc,
                                                   size_t *out_vcl_len)
{
    uint8_t *lp_buf = NULL;
    size_t lp_len = 0, lp_cap = 0;
    size_t off = 0;

    if (out_vcl_hvcc)
        *out_vcl_hvcc = NULL;
    if (out_vcl_len)
        *out_vcl_len = 0;

    memset(out_desc, 0, sizeof(*out_desc));
    out_desc->base.profile = profile;
    out_desc->IDRPicFlag = 1;
    out_desc->RAPPicFlag = 1;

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
        if (nlen < 2u || nlen > lp_len - off)
            break;
        off += nlen;
        ntype = (nalu[0] >> 1) & 0x3fu;

        if (ntype == 33u && nlen > 2u) {
            struct vt_ebsp_reader r;
            unsigned max_sub_layers;
            bool sub_layer_ordering;
            uint32_t cf, w, h, num_st_rps;
            unsigned rps_num_delta[64] = { 0 };

            vt_ebsp_reader_init(&r, nalu + 2u, nlen - 2u);
            (void)vt_ebsp_get_u(&r, 4u);
            max_sub_layers = vt_ebsp_get_u(&r, 3u);
            (void)vt_ebsp_get_bit(&r);
            skip_hevc_profile_tier_level(&r, max_sub_layers);
            (void)vt_ebsp_get_ue(&r);
            cf = vt_ebsp_get_ue(&r);
            out_desc->pps.sps.chroma_format_idc = (uint8_t)cf;
            if (cf == 3u)
                out_desc->pps.sps.separate_colour_plane_flag = (uint8_t)vt_ebsp_get_bit(&r);
            w = vt_ebsp_get_ue(&r);
            h = vt_ebsp_get_ue(&r);
            out_desc->pps.sps.pic_width_in_luma_samples = (uint16_t)w;
            out_desc->pps.sps.pic_height_in_luma_samples = (uint16_t)h;
            if (out_coded_w && w > 0)
                *out_coded_w = w;
            if (out_coded_h && h > 0)
                *out_coded_h = h;
            if (vt_ebsp_get_bit(&r)) {
                (void)vt_ebsp_get_ue(&r);
                (void)vt_ebsp_get_ue(&r);
                (void)vt_ebsp_get_ue(&r);
                (void)vt_ebsp_get_ue(&r);
            }
            out_desc->pps.sps.bit_depth_luma_minus8 = (uint8_t)vt_ebsp_get_ue(&r);
            out_desc->pps.sps.bit_depth_chroma_minus8 = (uint8_t)vt_ebsp_get_ue(&r);
            out_desc->pps.sps.log2_max_pic_order_cnt_lsb_minus4 = (uint8_t)vt_ebsp_get_ue(&r);
            sub_layer_ordering = vt_ebsp_get_bit(&r) != 0;
            for (unsigned i = sub_layer_ordering ? 0u : max_sub_layers;
                 i <= max_sub_layers && !r.eof; i++) {
                out_desc->pps.sps.sps_max_dec_pic_buffering_minus1 = (uint8_t)vt_ebsp_get_ue(&r);
                (void)vt_ebsp_get_ue(&r);
                (void)vt_ebsp_get_ue(&r);
            }
            out_desc->pps.sps.log2_min_luma_coding_block_size_minus3 = (uint8_t)vt_ebsp_get_ue(&r);
            out_desc->pps.sps.log2_diff_max_min_luma_coding_block_size = (uint8_t)vt_ebsp_get_ue(&r);
            out_desc->pps.sps.log2_min_transform_block_size_minus2 = (uint8_t)vt_ebsp_get_ue(&r);
            out_desc->pps.sps.log2_diff_max_min_transform_block_size = (uint8_t)vt_ebsp_get_ue(&r);
            out_desc->pps.sps.max_transform_hierarchy_depth_inter = (uint8_t)vt_ebsp_get_ue(&r);
            out_desc->pps.sps.max_transform_hierarchy_depth_intra = (uint8_t)vt_ebsp_get_ue(&r);
            if (vt_ebsp_get_bit(&r)) {
                if (vt_ebsp_get_bit(&r))
                    skip_hevc_scaling_list_data(&r);
            }
            out_desc->pps.sps.amp_enabled_flag = (uint8_t)vt_ebsp_get_bit(&r);
            out_desc->pps.sps.sample_adaptive_offset_enabled_flag = (uint8_t)vt_ebsp_get_bit(&r);
            out_desc->pps.sps.pcm_enabled_flag = (uint8_t)vt_ebsp_get_bit(&r);
            if (out_desc->pps.sps.pcm_enabled_flag) {
                out_desc->pps.sps.pcm_sample_bit_depth_luma_minus1 = (uint8_t)vt_ebsp_get_u(&r, 4u);
                out_desc->pps.sps.pcm_sample_bit_depth_chroma_minus1 = (uint8_t)vt_ebsp_get_u(&r, 4u);
                out_desc->pps.sps.log2_min_pcm_luma_coding_block_size_minus3 = (uint8_t)vt_ebsp_get_ue(&r);
                out_desc->pps.sps.log2_diff_max_min_pcm_luma_coding_block_size = (uint8_t)vt_ebsp_get_ue(&r);
                out_desc->pps.sps.pcm_loop_filter_disabled_flag = (uint8_t)vt_ebsp_get_bit(&r);
            }
            num_st_rps = vt_ebsp_get_ue(&r);
            out_desc->pps.sps.num_short_term_ref_pic_sets = (uint8_t)(num_st_rps > 64u ? 64u : num_st_rps);
            for (unsigned i = 0; i < num_st_rps && i < 64u && !r.eof; i++) {
                uint32_t inter_pred = (i > 0u) ? vt_ebsp_get_bit(&r) : 0u;
                if (inter_pred) {
                    unsigned ref_cnt = rps_num_delta[i - 1u];
                    unsigned cnt = 0;
                    (void)vt_ebsp_get_bit(&r);
                    (void)vt_ebsp_get_ue(&r);
                    for (unsigned j = 0; j <= ref_cnt && !r.eof; j++) {
                        uint32_t used = vt_ebsp_get_bit(&r);
                        uint32_t use_delta = used ? 1u : vt_ebsp_get_bit(&r);
                        if (used || use_delta)
                            cnt++;
                    }
                    rps_num_delta[i] = cnt;
                } else {
                    uint32_t neg = vt_ebsp_get_ue(&r);
                    uint32_t pos = vt_ebsp_get_ue(&r);
                    for (unsigned j = 0; j < neg && !r.eof; j++) {
                        (void)vt_ebsp_get_ue(&r);
                        (void)vt_ebsp_get_bit(&r);
                    }
                    for (unsigned j = 0; j < pos && !r.eof; j++) {
                        (void)vt_ebsp_get_ue(&r);
                        (void)vt_ebsp_get_bit(&r);
                    }
                    rps_num_delta[i] = neg + pos;
                }
            }
            out_desc->pps.sps.long_term_ref_pics_present_flag = (uint8_t)vt_ebsp_get_bit(&r);
            if (out_desc->pps.sps.long_term_ref_pics_present_flag) {
                uint32_t num_lt = vt_ebsp_get_ue(&r);
                unsigned poc_bits = out_desc->pps.sps.log2_max_pic_order_cnt_lsb_minus4 + 4u;
                out_desc->pps.sps.num_long_term_ref_pics_sps = (uint8_t)num_lt;
                for (unsigned i = 0; i < num_lt && !r.eof; i++) {
                    (void)vt_ebsp_get_u(&r, poc_bits);
                    (void)vt_ebsp_get_bit(&r);
                }
            }
            out_desc->pps.sps.sps_temporal_mvp_enabled_flag = (uint8_t)vt_ebsp_get_bit(&r);
            out_desc->pps.sps.strong_intra_smoothing_enabled_flag = (uint8_t)vt_ebsp_get_bit(&r);
        } else if (ntype == 34u && nlen > 2u) {
            struct vt_ebsp_reader r;

            vt_ebsp_reader_init(&r, nalu + 2u, nlen - 2u);
            (void)vt_ebsp_get_ue(&r);
            (void)vt_ebsp_get_ue(&r);
            out_desc->pps.dependent_slice_segments_enabled_flag = (uint8_t)vt_ebsp_get_bit(&r);
            out_desc->pps.output_flag_present_flag = (uint8_t)vt_ebsp_get_bit(&r);
            out_desc->pps.num_extra_slice_header_bits = (uint8_t)vt_ebsp_get_u(&r, 3u);
            out_desc->pps.sign_data_hiding_enabled_flag = (uint8_t)vt_ebsp_get_bit(&r);
            out_desc->pps.cabac_init_present_flag = (uint8_t)vt_ebsp_get_bit(&r);
            out_desc->pps.num_ref_idx_l0_default_active_minus1 = (uint8_t)vt_ebsp_get_ue(&r);
            out_desc->pps.num_ref_idx_l1_default_active_minus1 = (uint8_t)vt_ebsp_get_ue(&r);
            out_desc->pps.init_qp_minus26 = (int8_t)vt_ebsp_get_se(&r);
            out_desc->pps.constrained_intra_pred_flag = (uint8_t)vt_ebsp_get_bit(&r);
            out_desc->pps.transform_skip_enabled_flag = (uint8_t)vt_ebsp_get_bit(&r);
            out_desc->pps.cu_qp_delta_enabled_flag = (uint8_t)vt_ebsp_get_bit(&r);
            if (out_desc->pps.cu_qp_delta_enabled_flag)
                out_desc->pps.diff_cu_qp_delta_depth = (uint8_t)vt_ebsp_get_ue(&r);
            out_desc->pps.pps_cb_qp_offset = (int8_t)vt_ebsp_get_se(&r);
            out_desc->pps.pps_cr_qp_offset = (int8_t)vt_ebsp_get_se(&r);
            out_desc->pps.pps_slice_chroma_qp_offsets_present_flag = (uint8_t)vt_ebsp_get_bit(&r);
            out_desc->pps.weighted_pred_flag = (uint8_t)vt_ebsp_get_bit(&r);
            out_desc->pps.weighted_bipred_flag = (uint8_t)vt_ebsp_get_bit(&r);
            out_desc->pps.transquant_bypass_enabled_flag = (uint8_t)vt_ebsp_get_bit(&r);
            out_desc->pps.tiles_enabled_flag = (uint8_t)vt_ebsp_get_bit(&r);
            out_desc->pps.entropy_coding_sync_enabled_flag = (uint8_t)vt_ebsp_get_bit(&r);
            if (out_desc->pps.tiles_enabled_flag) {
                uint32_t cols = vt_ebsp_get_ue(&r);
                uint32_t rows = vt_ebsp_get_ue(&r);
                out_desc->pps.num_tile_columns_minus1 = (uint8_t)cols;
                out_desc->pps.num_tile_rows_minus1 = (uint8_t)rows;
                out_desc->pps.uniform_spacing_flag = (uint8_t)vt_ebsp_get_bit(&r);
                if (!out_desc->pps.uniform_spacing_flag) {
                    for (unsigned i = 0; i < cols && !r.eof; i++) {
                        uint32_t cw = vt_ebsp_get_ue(&r);
                        if (i < 19u)
                            out_desc->pps.column_width_minus1[i] = (uint16_t)cw;
                    }
                    for (unsigned i = 0; i < rows && !r.eof; i++) {
                        uint32_t rh = vt_ebsp_get_ue(&r);
                        if (i < 21u)
                            out_desc->pps.row_height_minus1[i] = (uint16_t)rh;
                    }
                }
                out_desc->pps.loop_filter_across_tiles_enabled_flag = (uint8_t)vt_ebsp_get_bit(&r);
            }
            out_desc->pps.pps_loop_filter_across_slices_enabled_flag = (uint8_t)vt_ebsp_get_bit(&r);
            out_desc->pps.deblocking_filter_control_present_flag = (uint8_t)vt_ebsp_get_bit(&r);
            if (out_desc->pps.deblocking_filter_control_present_flag) {
                out_desc->pps.deblocking_filter_override_enabled_flag = (uint8_t)vt_ebsp_get_bit(&r);
                out_desc->pps.pps_deblocking_filter_disabled_flag = (uint8_t)vt_ebsp_get_bit(&r);
                if (!out_desc->pps.pps_deblocking_filter_disabled_flag) {
                    out_desc->pps.pps_beta_offset_div2 = (int8_t)vt_ebsp_get_se(&r);
                    out_desc->pps.pps_tc_offset_div2 = (int8_t)vt_ebsp_get_se(&r);
                }
            }
            if (vt_ebsp_get_bit(&r))
                skip_hevc_scaling_list_data(&r);
            out_desc->pps.lists_modification_present_flag = (uint8_t)vt_ebsp_get_bit(&r);
            out_desc->pps.log2_parallel_merge_level_minus2 = (uint8_t)vt_ebsp_get_ue(&r);
            out_desc->pps.slice_segment_header_extension_present_flag = (uint8_t)vt_ebsp_get_bit(&r);
        }
    }

    (void)vt_strip_inband_param_sets(true, lp_buf, &lp_len);
    if (out_vcl_hvcc)
        *out_vcl_hvcc = lp_buf;
    else
        free(lp_buf);
    if (out_vcl_len)
        *out_vcl_len = lp_len;
}

static bool run_apple_roundtrip_case(enum pipe_video_profile profile,
                                     enum pipe_format pix_fmt,
                                     const char *label)
{
    bool ok = false;
    bool vt_inited = false;
    bool is_hevc = vt_profile_is_hevc(profile);
    CMVideoCodecType vt_codec = is_hevc ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264;
    struct virgl_video_callbacks cbs = {
        .decode_completed = rt_decode_completed_cb,
        .encode_upload_picture = rt_encode_upload_cb,
        .encode_completed = rt_encode_completed_cb,
    };
    struct virgl_video_create_codec_args enc_args = {
        .profile = profile,
        .entrypoint = PIPE_VIDEO_ENTRYPOINT_ENCODE,
        .chroma_format = PIPE_VIDEO_CHROMA_FORMAT_420,
        .level = is_hevc ? 153u : 41u,
        .width = 128u,
        .height = 128u,
        .max_references = 2u,
    };
    struct virgl_video_create_codec_args dec_args = enc_args;
    struct virgl_video_create_buffer_args buf_args = {
        .format = pix_fmt,
        .width = 128u,
        .height = 128u,
        .interlaced = false,
    };
    struct virgl_video_codec *enc_codec = NULL, *dec_codec = NULL;
    struct virgl_video_buffer *src_buf = NULL, *dst_buf = NULL;
    union virgl_picture_desc enc_desc, dec_desc;
    uint8_t *vcl_avcc = NULL;
    size_t vcl_avcc_len = 0;
    uint32_t dec_coded_w = 128u;
    uint32_t dec_coded_h = 128u;

    if (!VTIsHardwareDecodeSupported(vt_codec)) {
        CHECK_GOTO(!require_vt_hw(),
                   "OMARCHY_REQUIRE_VT=1 set but VTIsHardwareDecodeSupported returned false", out);
        printf("SKIP: VTIsHardwareDecodeSupported(%s) unavailable on headless VM runner\n", label);
        return true;
    }

    memset(&rt_state, 0, sizeof(rt_state));
    CHECK_GOTO(virgl_video_init(-1, &cbs, 0u) == 0, "init virgl_video_vt for roundtrip", out);
    vt_inited = true;

    enc_codec = virgl_video_create_codec(&enc_args);
    src_buf = virgl_video_create_buffer(&buf_args);
    CHECK_GOTO(enc_codec && src_buf, "create encoder and source buffer", out);

    memset(&enc_desc, 0, sizeof(enc_desc));
    if (!is_hevc) {
        enc_desc.h264_enc.base.profile = profile;
        enc_desc.h264_enc.base.entry_point = PIPE_VIDEO_ENTRYPOINT_ENCODE;
        enc_desc.h264_enc.rate_ctrl[0].rate_ctrl_method = PIPE_H2645_ENC_RATE_CONTROL_METHOD_CONSTANT;
        enc_desc.h264_enc.rate_ctrl[0].target_bitrate = 2000000u;
        enc_desc.h264_enc.rate_ctrl[0].frame_rate_num = 30u;
        enc_desc.h264_enc.rate_ctrl[0].frame_rate_den = 1u;
        enc_desc.h264_enc.pic_ctrl.enc_cabac_enable = 1u;
        enc_desc.h264_enc.intra_idr_period = 30u;
        enc_desc.h264_enc.quant_i_frames = 20u;
        enc_desc.h264_enc.picture_type = PIPE_H2645_ENC_PICTURE_TYPE_IDR;
    } else {
        enc_desc.h265_enc.base.profile = profile;
        enc_desc.h265_enc.base.entry_point = PIPE_VIDEO_ENTRYPOINT_ENCODE;
        enc_desc.h265_enc.seq.pic_width_in_luma_samples = 128u;
        enc_desc.h265_enc.seq.pic_height_in_luma_samples = 128u;
        enc_desc.h265_enc.seq.intra_period = 30u;
        enc_desc.h265_enc.rc.rate_ctrl_method = PIPE_H2645_ENC_RATE_CONTROL_METHOD_CONSTANT;
        enc_desc.h265_enc.rc.target_bitrate = 2000000u;
        enc_desc.h265_enc.rc.frame_rate_num = 30u;
        enc_desc.h265_enc.rc.frame_rate_den = 1u;
        enc_desc.h265_enc.rc.quant_i_frames = 20u;
        enc_desc.h265_enc.picture_type = PIPE_H2645_ENC_PICTURE_TYPE_IDR;
    }

    CHECK_GOTO(virgl_video_begin_frame(enc_codec, src_buf) == 0, "encode begin_frame", out);
    CHECK_GOTO(virgl_video_encode_bitstream(enc_codec, src_buf, &enc_desc) == 0, "encode_bitstream", out);
    CHECK_GOTO(virgl_video_end_frame(enc_codec, src_buf) == 0, "encode end_frame", out);
    CHECK_GOTO(rt_state.upload_called && rt_state.encoded_annexb && rt_state.encoded_len > 16u,
               "VTCompressionSession produced Annex-B bitstream", out);

    memset(&dec_desc, 0, sizeof(dec_desc));
    if (!is_hevc) {
        populate_h264_desc_from_encoded_annexb(rt_state.encoded_annexb, rt_state.encoded_len,
                                               &dec_desc.h264, &dec_coded_w, &dec_coded_h,
                                               &vcl_avcc, &vcl_avcc_len);
        dec_desc.h264.base.profile = profile;
    } else {
        populate_hevc_desc_from_encoded_annexb(rt_state.encoded_annexb, rt_state.encoded_len,
                                               profile, &dec_desc.h265,
                                               &dec_coded_w, &dec_coded_h,
                                               &vcl_avcc, &vcl_avcc_len);
    }
    CHECK_GOTO(vcl_avcc && vcl_avcc_len > 4u, "extracted VCL IDR slice without encoder parameter sets", out);

    dec_args.entrypoint = PIPE_VIDEO_ENTRYPOINT_BITSTREAM;
    dec_args.width = dec_coded_w;
    dec_args.height = dec_coded_h;
    dec_codec = virgl_video_create_codec(&dec_args);
    buf_args.width = dec_coded_w;
    buf_args.height = dec_coded_h;
    dst_buf = virgl_video_create_buffer(&buf_args);
    CHECK_GOTO(dec_codec && dst_buf, "create decoder and target buffer", out);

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
            bool is_vcl;

            off += 4u;
            if (nlen == 0 || nlen > vcl_avcc_len - off)
                break;
            off += nlen;
            if (!is_hevc)
                is_vcl = (nalu[0] & 0x1fu) >= 1u && (nalu[0] & 0x1fu) <= 5u;
            else
                is_vcl = nlen >= 2u && (((nalu[0] >> 1) & 0x3fu) <= 31u);
            if (is_vcl) {
                slice_ptrs[num_slices] = nalu;
                slice_sizes[num_slices] = nlen;
                num_slices++;
            }
        }

        CHECK_GOTO(num_slices > 0, "found at least one VCL IDR slice NALU", out);
        CHECK_GOTO(virgl_video_begin_frame(dec_codec, dst_buf) == 0, "decode begin_frame", out);
        CHECK_GOTO(virgl_video_decode_bitstream(dec_codec, dst_buf, &dec_desc,
                                                num_slices, slice_ptrs, slice_sizes) == 0,
                   "decode_bitstream raw VCL IDR slice", out);
        CHECK_GOTO(virgl_video_end_frame(dec_codec, dst_buf) == 0, "decode end_frame", out);
        CHECK_GOTO(virgl_video_end_frame(dec_codec, dst_buf) != 0,
                   "duplicate decode end_frame without begin_frame is rejected", out);
    }

    CHECK_GOTO(rt_state.decode_called &&
               rt_state.decoded_w == dec_coded_w && rt_state.decoded_h == dec_coded_h &&
               rt_state.left_luma > 170u && rt_state.right_luma < 85u &&
               rt_state.mid_cb >= 110u && rt_state.mid_cb <= 146u &&
               rt_state.mid_cr >= 110u && rt_state.mid_cr <= 146u,
               "VTDecompressionSession decoded synthesized param sets + IDR slice with accurate pixels", out);

    printf("PASS: hardware VTCompressionSession -> Annex-B -> synthesized param sets -> VTDecompressionSession 128x128 %s roundtrip\n",
           label);
    ok = true;
out:
    free(vcl_avcc);
    free(rt_state.encoded_annexb);
    rt_state.encoded_annexb = NULL;
    if (dec_codec)
        virgl_video_destroy_codec(dec_codec);
    if (dst_buf)
        virgl_video_destroy_buffer(dst_buf);
    if (enc_codec)
        virgl_video_destroy_codec(enc_codec);
    if (src_buf)
        virgl_video_destroy_buffer(src_buf);
    if (vt_inited)
        virgl_video_destroy();
    return ok;
}

static bool test_vrend_video_resource_validation(void)
{
    bool ok = false;
    struct vrend_context ctx;
    struct vrend_video_context *vctx = NULL;
    struct vrend_resource tex_res;
    struct vrend_resource bs_res;
    struct vrend_resource desc_res;
    struct vrend_resource dest_res;
    struct vrend_resource feed_res;
    struct vrend_resource short_feed_res;
    uint8_t bs_bytes[16] = { 0x00, 0x00, 0x00, 0x01, 0x65, 0x88, 0x84, 0x21 };
    uint8_t bogus_ptr_buf[32];
    union virgl_picture_desc desc_bytes;
    uint8_t dest_bytes[64];
    uint8_t feed_bytes[16];
    uint8_t short_feed_bytes[16];
    struct iovec bs_iov = { .iov_base = bs_bytes, .iov_len = sizeof(bs_bytes) };
    struct iovec desc_iov = { .iov_base = &desc_bytes, .iov_len = sizeof(desc_bytes) };
    struct iovec dest_iov = { .iov_base = dest_bytes, .iov_len = sizeof(dest_bytes) };
    struct iovec feed_iov = { .iov_base = feed_bytes, .iov_len = sizeof(feed_bytes) };
    struct iovec short_feed_iov = { .iov_base = short_feed_bytes, .iov_len = 2u };
    uint32_t plane_handles[2] = { 10u, 11u };
    uint32_t handle_val;
    uint32_t sz_val;

    memset(&ctx, 0, sizeof(ctx));
    memset(&tex_res, 0, sizeof(tex_res));
    memset(&bs_res, 0, sizeof(bs_res));
    memset(&desc_res, 0, sizeof(desc_res));
    memset(&dest_res, 0, sizeof(dest_res));
    memset(&feed_res, 0, sizeof(feed_res));
    memset(&short_feed_res, 0, sizeof(short_feed_res));
    memset(&desc_bytes, 0, sizeof(desc_bytes));
    memset(bogus_ptr_buf, 0x5au, sizeof(bogus_ptr_buf));
    memset(dest_bytes, 0, sizeof(dest_bytes));
    memset(feed_bytes, 0xeeu, sizeof(feed_bytes));
    memset(short_feed_bytes, 0xeeu, sizeof(short_feed_bytes));

    install_gl_stubs();
    CHECK_GOTO(vrend_video_init(-1) == 0, "vrend_video_init(-1) for resource validation", out);

    ctx.res_hash = vrend_ctx_resource_init_table();
    CHECK_GOTO(ctx.res_hash != NULL, "init ctx res_hash", out);
    vctx = vrend_video_create_context(&ctx);
    CHECK_GOTO(vctx != NULL, "create vrend_video_context", out);

    tex_res.base.target = PIPE_TEXTURE_2D;
    tex_res.base.width0 = 256u;
    tex_res.base.height0 = 256u;
    tex_res.base.format = PIPE_FORMAT_R8_UNORM;
    tex_res.target = GL_TEXTURE_2D;
    tex_res.gl_id = 42u;
    tex_res.storage_bits = VREND_STORAGE_GL_TEXTURE;
    tex_res.iov = &dest_iov;
    tex_res.num_iovs = 1u;

    bs_res.base.target = PIPE_BUFFER;
    bs_res.base.width0 = sizeof(bs_bytes);
    bs_res.iov = &bs_iov;
    bs_res.num_iovs = 1u;
    bs_res.ptr = (char *)bogus_ptr_buf;

    desc_bytes.h264.base.profile = PIPE_VIDEO_PROFILE_MPEG4_AVC_HIGH;
    desc_res.base.target = PIPE_BUFFER;
    desc_res.base.width0 = sizeof(desc_bytes);
    desc_res.iov = &desc_iov;
    desc_res.num_iovs = 1u;

    dest_res.base.target = PIPE_BUFFER;
    dest_res.base.width0 = sizeof(dest_bytes);
    dest_res.iov = &dest_iov;
    dest_res.num_iovs = 1u;

    feed_res.base.target = PIPE_BUFFER;
    feed_res.base.width0 = sizeof(feed_bytes);
    feed_res.iov = &feed_iov;
    feed_res.num_iovs = 1u;
    feed_res.ptr = (char *)bogus_ptr_buf;

    short_feed_res.base.target = PIPE_BUFFER;
    short_feed_res.base.width0 = sizeof(short_feed_bytes);
    short_feed_res.iov = &short_feed_iov;
    short_feed_res.num_iovs = 1u;

    vrend_ctx_resource_insert(ctx.res_hash, 10u, &tex_res);
    vrend_ctx_resource_insert(ctx.res_hash, 11u, &tex_res);
    vrend_ctx_resource_insert(ctx.res_hash, 20u, &bs_res);
    vrend_ctx_resource_insert(ctx.res_hash, 21u, &desc_res);
    vrend_ctx_resource_insert(ctx.res_hash, 22u, &dest_res);
    vrend_ctx_resource_insert(ctx.res_hash, 23u, &feed_res);
    vrend_ctx_resource_insert(ctx.res_hash, 24u, &short_feed_res);

    CHECK_GOTO(vrend_video_create_codec(vctx, 1u,
                                        PIPE_VIDEO_PROFILE_MPEG4_AVC_HIGH,
                                        PIPE_VIDEO_ENTRYPOINT_BITSTREAM,
                                        PIPE_VIDEO_CHROMA_FORMAT_420,
                                        41u, 128u, 128u, 2u, 0u) == 0,
               "create decode codec", out);
    CHECK_GOTO(vrend_video_create_codec(vctx, 2u,
                                        PIPE_VIDEO_PROFILE_MPEG4_AVC_HIGH,
                                        PIPE_VIDEO_ENTRYPOINT_ENCODE,
                                        PIPE_VIDEO_CHROMA_FORMAT_420,
                                        41u, 128u, 128u, 2u, 0u) == 0,
               "create encode codec", out);

#ifdef __APPLE__
    stub_fbo_gen_count = 0;
    stub_fbo_del_count = 0;
#endif
    CHECK_GOTO(vrend_video_create_buffer(vctx, 100u, PIPE_FORMAT_NV12,
                                         128u, 128u, plane_handles, 2u) == 0,
               "create video buffer", out);
#ifdef __APPLE__
    CHECK_GOTO(stub_fbo_gen_count == 0u,
               "vrend_video_create_buffer on Apple does not allocate persistent context FBOs", out);
#endif

    CHECK_GOTO(vrend_video_begin_frame(vctx, 1u, 100u) == 0, "begin decode frame", out);

    handle_val = 10u;
    sz_val = 8u;
    CHECK_GOTO(vrend_video_decode_bitstream(vctx, 1u, 100u, 21u, 1u, &handle_val, &sz_val) != 0,
               "reject non-PIPE_BUFFER bitstream handle", out);

    handle_val = 20u;
    sz_val = sizeof(bs_bytes) + 1u;
    CHECK_GOTO(vrend_video_decode_bitstream(vctx, 1u, 100u, 21u, 1u, &handle_val, &sz_val) != 0,
               "reject bitstream size exceeding iov/width0", out);

    handle_val = 20u;
    sz_val = 8u;
    CHECK_GOTO(vrend_video_decode_bitstream(vctx, 1u, 100u, 10u, 1u, &handle_val, &sz_val) != 0,
               "reject non-PIPE_BUFFER decode descriptor handle", out);

    handle_val = 20u;
    sz_val = 8u;
    CHECK_GOTO(vrend_video_decode_bitstream(vctx, 1u, 100u, 21u, 1u, &handle_val, &sz_val) == 0,
               "accept valid PIPE_BUFFER bitstream and descriptor", out);
    CHECK_GOTO(bogus_ptr_buf[0] == 0x5au && bogus_ptr_buf[7] == 0x5au,
               "decode does not write into res->ptr without VREND_STORAGE_HOST_SYSTEM_MEMORY", out);

    bs_res.iov = NULL;
    bs_res.num_iovs = 0u;
    CHECK_GOTO(vrend_video_decode_bitstream(vctx, 1u, 100u, 21u, 1u, &handle_val, &sz_val) != 0,
               "reject PIPE_BUFFER bitstream without iov or VREND_STORAGE_HOST_SYSTEM_MEMORY", out);

    CHECK_GOTO(vrend_video_begin_frame(vctx, 2u, 100u) == 0, "begin encode frame", out);

    CHECK_GOTO(vrend_video_encode_bitstream(vctx, 2u, 100u, 22u, 21u, 10u) != 0,
               "reject non-PIPE_BUFFER encode feedback handle", out);

    memset(feed_bytes, 0xeeu, sizeof(feed_bytes));
    CHECK_GOTO(vrend_video_encode_bitstream(vctx, 2u, 100u, 10u, 21u, 23u) != 0,
               "reject non-PIPE_BUFFER encode dest handle", out);
    CHECK_GOTO(feed_bytes[0] == VIRGL_VIDEO_ENCODE_STAT_FAILURE &&
               feed_bytes[4] == 0u && feed_bytes[5] == 0u &&
               feed_bytes[6] == 0u && feed_bytes[7] == 0u,
               "rejected non-PIPE_BUFFER dest writes FAILURE feedback", out);
    CHECK_GOTO(bogus_ptr_buf[0] == 0x5au,
               "feedback write does not touch res->ptr without VREND_STORAGE_HOST_SYSTEM_MEMORY", out);

    memset(short_feed_bytes, 0xeeu, sizeof(short_feed_bytes));
    CHECK_GOTO(vrend_video_encode_bitstream(vctx, 2u, 100u, 22u, 10u, 24u) != 0,
               "reject non-PIPE_BUFFER encode descriptor handle", out);
    CHECK_GOTO(short_feed_bytes[0] == VIRGL_VIDEO_ENCODE_STAT_FAILURE &&
               short_feed_bytes[1] == 0u &&
               short_feed_bytes[2] == 0xeeu &&
               short_feed_bytes[3] == 0xeeu,
               "short feed_res iov clamps feedback write without overflow", out);

    vrend_video_destroy_context(vctx);
    vctx = NULL;
#ifdef __APPLE__
    CHECK_GOTO(stub_fbo_del_count == 0u,
               "vrend_video_destroy_context on Apple does not delete FBO IDs from ctx0", out);
#endif

    puts("PASS: vrend_video validates PIPE_BUFFER targets, iov bounds, host_ptr bits, and Apple FBO lifecycle");
    ok = true;
out:
    if (vctx)
        vrend_video_destroy_context(vctx);
    if (ctx.res_hash)
        vrend_ctx_resource_fini_table(ctx.res_hash);
    vrend_video_fini();
    return ok;
}

static bool test_apple_vrend_encode_completed_hardening(void)
{
    bool ok = false;
    CGLPixelFormatAttribute attrs[] = {
        kCGLPFAOpenGLProfile, (CGLPixelFormatAttribute)kCGLOGLPVersion_3_2_Core,
        (CGLPixelFormatAttribute)0
    };
    CGLPixelFormatObj pix = NULL;
    GLint npix = 0;
    CGLContextObj cgl_ctx = NULL;
    struct vrend_context ctx = { 0 };
    struct vrend_video_context *vctx = NULL;
    struct vrend_resource y_tex, uv_tex, fake_tex, desc_res, dest_res, feed_res;
    union virgl_picture_desc enc_desc;
    uint8_t dest_bytes[65536];
    uint8_t fake_tex_bytes[64];
    uint8_t feed_bytes[16];
    struct iovec desc_iov = { .iov_base = &enc_desc, .iov_len = sizeof(enc_desc) };
    struct iovec dest_iov = { .iov_base = dest_bytes, .iov_len = sizeof(dest_bytes) };
    struct iovec fake_tex_iov = { .iov_base = fake_tex_bytes, .iov_len = sizeof(fake_tex_bytes) };
    struct iovec feed_iov = { .iov_base = feed_bytes, .iov_len = sizeof(feed_bytes) };
    uint32_t plane_handles[2] = { 30u, 31u };

    if (!VTIsHardwareDecodeSupported(kCMVideoCodecType_H264)) {
        CHECK_GOTO(!require_vt_hw(),
                   "OMARCHY_REQUIRE_VT=1 set but VideoToolbox hardware decode unavailable", out);
        puts("SKIP: VideoToolbox unavailable; skipping encode_completed hardening test");
        return true;
    }

    if (CGLChoosePixelFormat(attrs, &pix, &npix) != kCGLNoError || !pix ||
        CGLCreateContext(pix, NULL, &cgl_ctx) != kCGLNoError || !cgl_ctx) {
        if (pix)
            CGLReleasePixelFormat(pix);
        CHECK_GOTO(!require_vt_hw(),
                   "OMARCHY_REQUIRE_VT=1 set but CGL context creation failed", out);
        puts("SKIP: headless CGL context unavailable; skipping encode_completed hardening test");
        return true;
    }
    CGLReleasePixelFormat(pix);
    CGLSetCurrentContext(cgl_ctx);

    memset(&ctx, 0, sizeof(ctx));
    memset(&y_tex, 0, sizeof(y_tex));
    memset(&uv_tex, 0, sizeof(uv_tex));
    memset(&fake_tex, 0, sizeof(fake_tex));
    memset(&desc_res, 0, sizeof(desc_res));
    memset(&dest_res, 0, sizeof(dest_res));
    memset(&feed_res, 0, sizeof(feed_res));
    memset(&enc_desc, 0, sizeof(enc_desc));
    memset(dest_bytes, 0, sizeof(dest_bytes));
    memset(fake_tex_bytes, 0xa5u, sizeof(fake_tex_bytes));
    memset(feed_bytes, 0xeeu, sizeof(feed_bytes));

    install_gl_stubs();
    stub_get_tex_active = true;
    CHECK_GOTO(vrend_video_init(-1) == 0, "vrend_video_init(-1) for encode_completed hardening", out);

    ctx.res_hash = vrend_ctx_resource_init_table();
    CHECK_GOTO(ctx.res_hash != NULL, "init ctx res_hash", out);
    vctx = vrend_video_create_context(&ctx);
    CHECK_GOTO(vctx != NULL, "create vrend_video_context", out);

    /* Deliberately smaller 64x64 / 32x32 textures than the 128x128 encoder IOSurface. */
    y_tex.base.target = PIPE_TEXTURE_2D;
    y_tex.base.width0 = 64u;
    y_tex.base.height0 = 64u;
    y_tex.base.format = PIPE_FORMAT_R8_UNORM;
    y_tex.target = GL_TEXTURE_2D;
    y_tex.gl_id = 101u;
    y_tex.storage_bits = VREND_STORAGE_GL_TEXTURE;

    uv_tex.base.target = PIPE_TEXTURE_2D;
    uv_tex.base.width0 = 32u;
    uv_tex.base.height0 = 32u;
    uv_tex.base.format = PIPE_FORMAT_R8G8_UNORM;
    uv_tex.target = GL_TEXTURE_2D;
    uv_tex.gl_id = 102u;
    uv_tex.storage_bits = VREND_STORAGE_GL_TEXTURE;

    fake_tex.base.target = PIPE_TEXTURE_2D;
    fake_tex.base.width0 = sizeof(fake_tex_bytes);
    fake_tex.base.height0 = 1u;
    fake_tex.base.format = PIPE_FORMAT_R8_UNORM;
    fake_tex.target = GL_TEXTURE_2D;
    fake_tex.gl_id = 103u;
    fake_tex.storage_bits = VREND_STORAGE_GL_TEXTURE;
    fake_tex.iov = &fake_tex_iov;
    fake_tex.num_iovs = 1u;

    enc_desc.h264_enc.base.profile = PIPE_VIDEO_PROFILE_MPEG4_AVC_MAIN;
    enc_desc.h264_enc.base.entry_point = PIPE_VIDEO_ENTRYPOINT_ENCODE;
    enc_desc.h264_enc.rate_ctrl[0].rate_ctrl_method = PIPE_H2645_ENC_RATE_CONTROL_METHOD_CONSTANT;
    enc_desc.h264_enc.rate_ctrl[0].target_bitrate = 1000000u;
    enc_desc.h264_enc.rate_ctrl[0].frame_rate_num = 30u;
    enc_desc.h264_enc.rate_ctrl[0].frame_rate_den = 1u;
    enc_desc.h264_enc.intra_idr_period = 30u;
    enc_desc.h264_enc.quant_i_frames = 24u;
    enc_desc.h264_enc.picture_type = PIPE_H2645_ENC_PICTURE_TYPE_IDR;

    desc_res.base.target = PIPE_BUFFER;
    desc_res.base.width0 = sizeof(enc_desc);
    desc_res.iov = &desc_iov;
    desc_res.num_iovs = 1u;

    dest_res.base.target = PIPE_BUFFER;
    dest_res.base.width0 = sizeof(dest_bytes);
    dest_res.iov = &dest_iov;
    dest_res.num_iovs = 1u;

    feed_res.base.target = PIPE_BUFFER;
    feed_res.base.width0 = sizeof(feed_bytes);
    feed_res.iov = &feed_iov;
    feed_res.num_iovs = 1u;

    vrend_ctx_resource_insert(ctx.res_hash, 30u, &y_tex);
    vrend_ctx_resource_insert(ctx.res_hash, 31u, &uv_tex);
    vrend_ctx_resource_insert(ctx.res_hash, 32u, &desc_res);
    vrend_ctx_resource_insert(ctx.res_hash, 33u, &dest_res);
    vrend_ctx_resource_insert(ctx.res_hash, 34u, &feed_res);

    CHECK_GOTO(vrend_video_create_codec(vctx, 3u,
                                        PIPE_VIDEO_PROFILE_MPEG4_AVC_MAIN,
                                        PIPE_VIDEO_ENTRYPOINT_ENCODE,
                                        PIPE_VIDEO_CHROMA_FORMAT_420,
                                        41u, 128u, 128u, 2u, 0u) == 0,
               "create encode codec for encode_completed hardening", out);
    CHECK_GOTO(vrend_video_create_buffer(vctx, 101u, PIPE_FORMAT_NV12,
                                         128u, 128u, plane_handles, 2u) == 0,
               "create encode buffer for encode_completed hardening", out);

    /* Case 1: swap dest handle to a PIPE_TEXTURE_2D before end_frame. */
    CHECK_GOTO(vrend_video_begin_frame(vctx, 3u, 101u) == 0, "begin encode frame 1", out);
    CHECK_GOTO(vrend_video_encode_bitstream(vctx, 3u, 101u, 33u, 32u, 34u) == 0,
               "encode_bitstream with partial 64x64 source texture succeeds", out);
    vrend_ctx_resource_remove(ctx.res_hash, 33u);
    vrend_ctx_resource_insert(ctx.res_hash, 33u, &fake_tex);
    CHECK_GOTO(vrend_video_end_frame(vctx, 3u, 101u) == 0, "end encode frame 1", out);
    CHECK_GOTO(feed_bytes[0] == VIRGL_VIDEO_ENCODE_STAT_FAILURE &&
               fake_tex_bytes[0] == 0xa5u && fake_tex_bytes[63] == 0xa5u,
               "encode_completed rejects swapped non-PIPE_BUFFER dest and writes FAILURE feedback", out);

    /* Case 2: valid dest_res with short feed_res iov (2 bytes) clamps feedback safely. */
    vrend_ctx_resource_remove(ctx.res_hash, 33u);
    vrend_ctx_resource_insert(ctx.res_hash, 33u, &dest_res);
    feed_iov.iov_len = 2u;
    memset(feed_bytes, 0xeeu, sizeof(feed_bytes));
    CHECK_GOTO(vrend_video_begin_frame(vctx, 3u, 101u) == 0, "begin encode frame 2", out);
    CHECK_GOTO(vrend_video_encode_bitstream(vctx, 3u, 101u, 33u, 32u, 34u) == 0,
               "encode_bitstream frame 2", out);
    CHECK_GOTO(vrend_video_end_frame(vctx, 3u, 101u) == 0, "end encode frame 2", out);
    CHECK_GOTO(feed_bytes[0] == VIRGL_VIDEO_ENCODE_STAT_SUCCESS &&
               feed_bytes[1] == 0u &&
               feed_bytes[2] == 0xeeu &&
               dest_bytes[0] == 0u && dest_bytes[1] == 0u &&
               dest_bytes[2] == 0u && dest_bytes[3] == 1u,
               "encode_completed writes Annex-B to dest and clamps short feed_res iov safely", out);

    puts("PASS: vrend_video_encode_completed rejects swapped non-PIPE_BUFFER dest, handles partial textures, and clamps feed_res iov");
    ok = true;
out:
    stub_get_tex_active = false;
    if (vctx)
        vrend_video_destroy_context(vctx);
    if (ctx.res_hash)
        vrend_ctx_resource_fini_table(ctx.res_hash);
    vrend_video_fini();
    if (cgl_ctx) {
        CGLSetCurrentContext(NULL);
        CGLReleaseContext(cgl_ctx);
    }
    return ok;
}

static struct {
    unsigned pending_on;
    unsigned pending_off;
    unsigned completed_count;
    struct virgl_video_buffer *completed_order[8];
    uint32_t last_w;
    uint32_t last_h;
    uint8_t last_left_luma;
    uint8_t last_right_luma;
} async_dec_state;

static void async_decode_pending_cb(struct virgl_video_codec *codec,
                                    struct virgl_video_buffer *target,
                                    bool pending)
{
    (void)codec;
    (void)target;
    if (pending)
        async_dec_state.pending_on++;
    else
        async_dec_state.pending_off++;
}

static void async_decode_completed_cb(struct virgl_video_codec *codec,
                                      const struct virgl_video_dma_buf *dmabuf)
{
    IOSurfaceRef ios;

    (void)codec;
    if (!dmabuf || !dmabuf->iosurface)
        return;

    if (async_dec_state.completed_count < 8u)
        async_dec_state.completed_order[async_dec_state.completed_count] = dmabuf->buf;
    async_dec_state.completed_count++;
    async_dec_state.last_w = dmabuf->width;
    async_dec_state.last_h = dmabuf->height;

    ios = (IOSurfaceRef)dmabuf->iosurface;
    if (IOSurfaceLock(ios, kIOSurfaceLockReadOnly, NULL) == kIOReturnSuccess) {
        const uint8_t *y_base = (const uint8_t *)IOSurfaceGetBaseAddressOfPlane(ios, 0);
        size_t y_bpr = IOSurfaceGetBytesPerRowOfPlane(ios, 0);
        size_t y_h = IOSurfaceGetHeightOfPlane(ios, 0);
        size_t y_w = IOSurfaceGetWidthOfPlane(ios, 0);
        if (y_base && y_w >= 128u && y_h >= 128u && y_bpr >= y_w) {
            async_dec_state.last_left_luma = y_base[64u * y_bpr + 32u];
            async_dec_state.last_right_luma = y_base[64u * y_bpr + 96u];
        }
        IOSurfaceUnlock(ios, kIOSurfaceLockReadOnly, NULL);
    }
}

static bool async_match_buffer(struct virgl_video_buffer *target, void *arg)
{
    return target == arg;
}

static bool test_apple_videotoolbox_async_decode(void)
{
    bool ok = false;
    bool vt_inited = false;
    struct virgl_video_callbacks cbs = {
        .decode_completed = async_decode_completed_cb,
        .decode_pending = async_decode_pending_cb,
        .encode_upload_picture = rt_encode_upload_cb,
        .encode_completed = rt_encode_completed_cb,
    };
    struct virgl_video_create_codec_args enc_args = {
        .profile = PIPE_VIDEO_PROFILE_MPEG4_AVC_MAIN,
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
    struct virgl_video_codec *enc_codec = NULL, *dec_codec = NULL;
    struct virgl_video_buffer *src_buf = NULL;
    struct virgl_video_buffer *dst_bufs[4] = { NULL, NULL, NULL, NULL };
    union virgl_picture_desc enc_desc, dec_desc;
    uint8_t *vcl_avcc = NULL;
    size_t vcl_avcc_len = 0;
    uint32_t dec_coded_w = 128u;
    uint32_t dec_coded_h = 128u;
    const void *slice_ptrs[16];
    unsigned slice_sizes[16];
    unsigned num_slices = 0;
    size_t off = 0;

    if (!VTIsHardwareDecodeSupported(kCMVideoCodecType_H264)) {
        CHECK_GOTO(!require_vt_hw(),
                   "OMARCHY_REQUIRE_VT=1 set but VTIsHardwareDecodeSupported(H.264) returned false", out);
        puts("SKIP: async VideoToolbox decode test skipped on headless VM runner");
        return true;
    }

    memset(&rt_state, 0, sizeof(rt_state));
    memset(&async_dec_state, 0, sizeof(async_dec_state));
    CHECK_GOTO(virgl_video_init(-1, &cbs, 0u) == 0, "init virgl_video_vt for async decode", out);
    vt_inited = true;

    enc_codec = virgl_video_create_codec(&enc_args);
    src_buf = virgl_video_create_buffer(&buf_args);
    CHECK_GOTO(enc_codec && src_buf, "create encoder for async decode test", out);

    memset(&enc_desc, 0, sizeof(enc_desc));
    enc_desc.h264_enc.base.profile = PIPE_VIDEO_PROFILE_MPEG4_AVC_MAIN;
    enc_desc.h264_enc.base.entry_point = PIPE_VIDEO_ENTRYPOINT_ENCODE;
    enc_desc.h264_enc.rate_ctrl[0].rate_ctrl_method = PIPE_H2645_ENC_RATE_CONTROL_METHOD_CONSTANT;
    enc_desc.h264_enc.rate_ctrl[0].target_bitrate = 2000000u;
    enc_desc.h264_enc.rate_ctrl[0].frame_rate_num = 30u;
    enc_desc.h264_enc.rate_ctrl[0].frame_rate_den = 1u;
    enc_desc.h264_enc.pic_ctrl.enc_cabac_enable = 1u;
    enc_desc.h264_enc.intra_idr_period = 30u;
    enc_desc.h264_enc.quant_i_frames = 20u;
    enc_desc.h264_enc.picture_type = PIPE_H2645_ENC_PICTURE_TYPE_IDR;

    CHECK_GOTO(virgl_video_begin_frame(enc_codec, src_buf) == 0, "async test encode begin", out);
    CHECK_GOTO(virgl_video_encode_bitstream(enc_codec, src_buf, &enc_desc) == 0, "async test encode bitstream", out);
    CHECK_GOTO(virgl_video_end_frame(enc_codec, src_buf) == 0, "async test encode end", out);
    CHECK_GOTO(rt_state.encoded_annexb && rt_state.encoded_len > 16u, "async test got IDR bitstream", out);

    memset(&dec_desc, 0, sizeof(dec_desc));
    populate_h264_desc_from_encoded_annexb(rt_state.encoded_annexb, rt_state.encoded_len,
                                           &dec_desc.h264, &dec_coded_w, &dec_coded_h,
                                           &vcl_avcc, &vcl_avcc_len);
    dec_desc.h264.base.profile = PIPE_VIDEO_PROFILE_MPEG4_AVC_MAIN;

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
    CHECK_GOTO(num_slices > 0, "async test extracted VCL IDR slice", out);

    dec_args.entrypoint = PIPE_VIDEO_ENTRYPOINT_BITSTREAM;
    dec_args.width = dec_coded_w;
    dec_args.height = dec_coded_h;
    dec_codec = virgl_video_create_codec(&dec_args);
    buf_args.width = dec_coded_w;
    buf_args.height = dec_coded_h;
    for (unsigned i = 0; i < 4u; i++) {
        dst_bufs[i] = virgl_video_create_buffer(&buf_args);
        CHECK_GOTO(dst_bufs[i] != NULL, "create async decode target buffer", out);
    }
    CHECK_GOTO(dec_codec != NULL, "create async decoder", out);

    /* Submit 3 frames back-to-back asynchronously and verify order + sync barrier. */
    uint64_t seqs[3];
    for (unsigned i = 0; i < 3u; i++) {
        CHECK_GOTO(virgl_video_begin_frame(dec_codec, dst_bufs[i]) == 0, "async begin_frame", out);
        CHECK_GOTO(virgl_video_decode_bitstream(dec_codec, dst_bufs[i], &dec_desc,
                                                num_slices, slice_ptrs, slice_sizes) == 0,
                   "async decode_bitstream", out);
        CHECK_GOTO(virgl_video_end_frame(dec_codec, dst_bufs[i]) == 0, "async end_frame", out);
        seqs[i] = virgl_video_decode_seq();
    }
    CHECK_GOTO(async_dec_state.pending_on == 3u, "async decode notified decode_pending(true) for all 3 frames", out);
    CHECK_GOTO(seqs[0] < seqs[1] && seqs[1] < seqs[2], "async decode sequence numbers advance strictly", out);

    /* Finish only up to buffer 1 via target-scoped barrier, then finish buffer 2. */
    virgl_video_decode_finish(async_match_buffer, dst_bufs[1]);
    CHECK_GOTO(virgl_video_decode_done(seqs[1]), "target barrier retired frames through seq[1]", out);
    virgl_video_decode_finish(async_match_buffer, dst_bufs[2]);
    CHECK_GOTO(virgl_video_decode_done(seqs[2]), "target barrier retired all 3 frames", out);
    if (!(async_dec_state.completed_count == 3u &&
          async_dec_state.pending_off == 3u &&
          async_dec_state.completed_order[0] == dst_bufs[0] &&
          async_dec_state.completed_order[1] == dst_bufs[1] &&
          async_dec_state.completed_order[2] == dst_bufs[2] &&
          async_dec_state.last_w == dec_coded_w &&
          async_dec_state.last_h == dec_coded_h &&
          async_dec_state.last_left_luma > 170u &&
          async_dec_state.last_right_luma < 85u)) {
        fprintf(stderr,
                "async_dec_state: completed=%u pending_on=%u pending_off=%u order_ok=%d "
                "last=%ux%u (want %ux%u) luma=(%u,%u)\n",
                async_dec_state.completed_count,
                async_dec_state.pending_on,
                async_dec_state.pending_off,
                (async_dec_state.completed_order[0] == dst_bufs[0] &&
                 async_dec_state.completed_order[1] == dst_bufs[1] &&
                 async_dec_state.completed_order[2] == dst_bufs[2]) ? 1 : 0,
                async_dec_state.last_w, async_dec_state.last_h,
                dec_coded_w, dec_coded_h,
                async_dec_state.last_left_luma, async_dec_state.last_right_luma);
    }
    CHECK_GOTO(async_dec_state.completed_count == 3u &&
               async_dec_state.pending_off == 3u &&
               async_dec_state.completed_order[0] == dst_bufs[0] &&
               async_dec_state.completed_order[1] == dst_bufs[1] &&
               async_dec_state.completed_order[2] == dst_bufs[2] &&
               async_dec_state.last_w == dec_coded_w &&
               async_dec_state.last_h == dec_coded_h &&
               async_dec_state.last_left_luma > 170u &&
               async_dec_state.last_right_luma < 85u,
               "async decode delivered all 3 frames in FIFO order with accurate pixels and balanced pending hooks", out);

    /* Destroy buffer and codec while a 4th frame is in flight: must cancel cleanly without leaks/UAF. */
    CHECK_GOTO(virgl_video_begin_frame(dec_codec, dst_bufs[3]) == 0, "inflight cancel begin_frame", out);
    CHECK_GOTO(virgl_video_decode_bitstream(dec_codec, dst_bufs[3], &dec_desc,
                                            num_slices, slice_ptrs, slice_sizes) == 0,
               "inflight cancel decode_bitstream", out);
    CHECK_GOTO(virgl_video_end_frame(dec_codec, dst_bufs[3]) == 0, "inflight cancel end_frame", out);
    virgl_video_destroy_buffer(dst_bufs[3]);
    dst_bufs[3] = NULL;
    CHECK_GOTO(async_dec_state.pending_off == 4u, "destroying in-flight target clears pending state before free", out);
    virgl_video_destroy_codec(dec_codec);
    dec_codec = NULL;

    puts("PASS: asynchronous VideoToolbox decode retires frames in order and cancels in-flight buffer/codec destruction safely");
    ok = true;
out:
    free(vcl_avcc);
    free(rt_state.encoded_annexb);
    rt_state.encoded_annexb = NULL;
    if (dec_codec)
        virgl_video_destroy_codec(dec_codec);
    for (unsigned i = 0; i < 4u; i++) {
        if (dst_bufs[i])
            virgl_video_destroy_buffer(dst_bufs[i]);
    }
    if (enc_codec)
        virgl_video_destroy_codec(enc_codec);
    if (src_buf)
        virgl_video_destroy_buffer(src_buf);
    if (vt_inited)
        virgl_video_destroy();
    return ok;
}

static bool test_vrend_video_async_integration(void)
{
    bool ok = false;
    CGLPixelFormatAttribute attrs[] = {
        kCGLPFAOpenGLProfile, (CGLPixelFormatAttribute)kCGLOGLPVersion_3_2_Core,
        (CGLPixelFormatAttribute)0
    };
    CGLPixelFormatObj pix = NULL;
    GLint npix = 0;
    CGLContextObj cgl_ctx = NULL;
    CGLContextObj cgl_ctx2 = NULL;
    struct vrend_context ctx = { 0 };
    struct vrend_video_context *vctx = NULL;
    struct vrend_resource y_tex, uv_tex, swap_y_tex;
    struct vrend_resource enc_desc_res, dec_desc_res, bs_res, dest_res, feed_res;
    union virgl_picture_desc enc_desc, dec_desc;
    uint8_t dest_bytes[65536];
    uint8_t feed_bytes[16];
    uint8_t *vcl_avcc = NULL;
    size_t vcl_avcc_len = 0;
    uint32_t dec_coded_w = 128u, dec_coded_h = 128u;
    uint32_t plane_handles[2] = { 60u, 61u };
    struct iovec enc_desc_iov = { .iov_base = &enc_desc, .iov_len = sizeof(enc_desc) };
    struct iovec dec_desc_iov = { .iov_base = &dec_desc, .iov_len = sizeof(dec_desc) };
    struct iovec dest_iov = { .iov_base = dest_bytes, .iov_len = sizeof(dest_bytes) };
    struct iovec feed_iov = { .iov_base = feed_bytes, .iov_len = sizeof(feed_bytes) };
    struct iovec bs_iov;
    uint32_t slice_handle = 64u;
    uint32_t slice_size = 0;

    if (!VTIsHardwareDecodeSupported(kCMVideoCodecType_H264)) {
        CHECK_GOTO(!require_vt_hw(),
                   "OMARCHY_REQUIRE_VT=1 set but VideoToolbox hardware decode unavailable", out);
        puts("SKIP: VideoToolbox unavailable; skipping vrend_video async integration test");
        return true;
    }

    if (CGLChoosePixelFormat(attrs, &pix, &npix) != kCGLNoError || !pix ||
        CGLCreateContext(pix, NULL, &cgl_ctx) != kCGLNoError || !cgl_ctx ||
        CGLCreateContext(pix, cgl_ctx, &cgl_ctx2) != kCGLNoError || !cgl_ctx2) {
        if (cgl_ctx) {
            CGLReleaseContext(cgl_ctx);
            cgl_ctx = NULL;
        }
        if (pix)
            CGLReleasePixelFormat(pix);
        CHECK_GOTO(!require_vt_hw(),
                   "OMARCHY_REQUIRE_VT=1 set but CGL context creation failed", out);
        puts("SKIP: headless CGL context unavailable; skipping vrend_video async integration test");
        return true;
    }
    CGLReleasePixelFormat(pix);
    CGLSetCurrentContext(cgl_ctx);

    memset(&ctx, 0, sizeof(ctx));
    memset(&y_tex, 0, sizeof(y_tex));
    memset(&uv_tex, 0, sizeof(uv_tex));
    memset(&swap_y_tex, 0, sizeof(swap_y_tex));
    memset(&enc_desc_res, 0, sizeof(enc_desc_res));
    memset(&dec_desc_res, 0, sizeof(dec_desc_res));
    memset(&bs_res, 0, sizeof(bs_res));
    memset(&dest_res, 0, sizeof(dest_res));
    memset(&feed_res, 0, sizeof(feed_res));
    memset(&enc_desc, 0, sizeof(enc_desc));
    memset(&dec_desc, 0, sizeof(dec_desc));
    memset(dest_bytes, 0, sizeof(dest_bytes));
    memset(feed_bytes, 0, sizeof(feed_bytes));

    install_gl_stubs();
    stub_get_tex_active = true;
    stub_tex_upload_count = 0;
    stub_color_mask_global_calls = 0;
    stub_color_maski_other_idx = 0;
    stub_color_maski_zero_calls = 0;

    CHECK_GOTO(vrend_video_init(-1) == 0, "vrend_video_init(-1) for async integration", out);
    ctx.res_hash = vrend_ctx_resource_init_table();
    CHECK_GOTO(ctx.res_hash != NULL, "init ctx res_hash for async integration", out);
    vctx = vrend_video_create_context(&ctx);
    CHECK_GOTO(vctx != NULL, "create vrend_video_context for async integration", out);

    pipe_reference_init(&y_tex.base.reference, 1);
    y_tex.base.target = PIPE_TEXTURE_2D;
    y_tex.base.width0 = 128u;
    y_tex.base.height0 = 128u;
    y_tex.base.format = PIPE_FORMAT_R8_UNORM;
    y_tex.target = GL_TEXTURE_2D;
    y_tex.gl_id = 501u;
    y_tex.storage_bits = VREND_STORAGE_GL_TEXTURE;

    pipe_reference_init(&uv_tex.base.reference, 1);
    uv_tex.base.target = PIPE_TEXTURE_2D;
    uv_tex.base.width0 = 64u;
    uv_tex.base.height0 = 64u;
    uv_tex.base.format = PIPE_FORMAT_R8G8_UNORM;
    uv_tex.target = GL_TEXTURE_2D;
    uv_tex.gl_id = 502u;
    uv_tex.storage_bits = VREND_STORAGE_GL_TEXTURE;

    pipe_reference_init(&swap_y_tex.base.reference, 1);
    swap_y_tex.base.target = PIPE_TEXTURE_2D;
    swap_y_tex.base.width0 = 128u;
    swap_y_tex.base.height0 = 128u;
    swap_y_tex.base.format = PIPE_FORMAT_R8_UNORM;
    swap_y_tex.target = GL_TEXTURE_2D;
    swap_y_tex.gl_id = 999u;
    swap_y_tex.storage_bits = VREND_STORAGE_GL_TEXTURE;

    enc_desc.h264_enc.base.profile = PIPE_VIDEO_PROFILE_MPEG4_AVC_MAIN;
    enc_desc.h264_enc.base.entry_point = PIPE_VIDEO_ENTRYPOINT_ENCODE;
    enc_desc.h264_enc.rate_ctrl[0].rate_ctrl_method = PIPE_H2645_ENC_RATE_CONTROL_METHOD_CONSTANT;
    enc_desc.h264_enc.rate_ctrl[0].target_bitrate = 1000000u;
    enc_desc.h264_enc.rate_ctrl[0].frame_rate_num = 30u;
    enc_desc.h264_enc.rate_ctrl[0].frame_rate_den = 1u;
    enc_desc.h264_enc.pic_ctrl.enc_cabac_enable = 1u;
    enc_desc.h264_enc.intra_idr_period = 30u;
    enc_desc.h264_enc.quant_i_frames = 24u;
    enc_desc.h264_enc.picture_type = PIPE_H2645_ENC_PICTURE_TYPE_IDR;

    enc_desc_res.base.target = PIPE_BUFFER;
    enc_desc_res.base.width0 = sizeof(enc_desc);
    enc_desc_res.iov = &enc_desc_iov;
    enc_desc_res.num_iovs = 1u;

    dest_res.base.target = PIPE_BUFFER;
    dest_res.base.width0 = sizeof(dest_bytes);
    dest_res.iov = &dest_iov;
    dest_res.num_iovs = 1u;

    feed_res.base.target = PIPE_BUFFER;
    feed_res.base.width0 = sizeof(feed_bytes);
    feed_res.iov = &feed_iov;
    feed_res.num_iovs = 1u;

    vrend_ctx_resource_insert(ctx.res_hash, 60u, &y_tex);
    vrend_ctx_resource_insert(ctx.res_hash, 61u, &uv_tex);
    vrend_ctx_resource_insert(ctx.res_hash, 62u, &enc_desc_res);
    vrend_ctx_resource_insert(ctx.res_hash, 63u, &dest_res);
    vrend_ctx_resource_insert(ctx.res_hash, 65u, &feed_res);

    /* Produce a real H.264 IDR bitstream via production vrend_video encode. */
    CHECK_GOTO(vrend_video_create_codec(vctx, 10u,
                                        PIPE_VIDEO_PROFILE_MPEG4_AVC_MAIN,
                                        PIPE_VIDEO_ENTRYPOINT_ENCODE,
                                        PIPE_VIDEO_CHROMA_FORMAT_420,
                                        41u, 128u, 128u, 2u, 0u) == 0,
               "create production encode codec", out);
    CHECK_GOTO(vrend_video_create_buffer(vctx, 200u, PIPE_FORMAT_NV12,
                                         128u, 128u, plane_handles, 2u) == 0,
               "create buffer 200 sharing Y/UV planes", out);
    CHECK_GOTO(vrend_video_create_buffer(vctx, 201u, PIPE_FORMAT_NV12,
                                         128u, 128u, plane_handles, 2u) == 0,
               "create second buffer 201 sharing same Y/UV planes", out);
    CHECK_GOTO(vrend_video_begin_frame(vctx, 10u, 200u) == 0, "seed encode begin", out);
    CHECK_GOTO(vrend_video_encode_bitstream(vctx, 10u, 200u, 63u, 62u, 65u) == 0, "seed encode bitstream", out);
    CHECK_GOTO(vrend_video_end_frame(vctx, 10u, 200u) == 0, "seed encode end", out);
    {
        uint32_t coded_sz = 0;
        memcpy(&coded_sz, feed_bytes + 4, sizeof(coded_sz));
        CHECK_GOTO(feed_bytes[0] == VIRGL_VIDEO_ENCODE_STAT_SUCCESS && coded_sz > 16u,
                   "seed encode produced valid IDR", out);
        populate_h264_desc_from_encoded_annexb(dest_bytes, coded_sz,
                                               &dec_desc.h264, &dec_coded_w, &dec_coded_h,
                                               &vcl_avcc, &vcl_avcc_len);
    }
    dec_desc.h264.base.profile = PIPE_VIDEO_PROFILE_MPEG4_AVC_MAIN;
    CHECK_GOTO(vcl_avcc && vcl_avcc_len > 4u, "extracted VCL IDR for production async test", out);
    {
        size_t off = 0;
        const uint8_t *first_vcl = NULL;
        while (off + 4u <= vcl_avcc_len) {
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
                first_vcl = nalu;
                slice_size = nlen;
                break;
            }
        }
        CHECK_GOTO(first_vcl && slice_size > 0, "found first VCL slice for production async test", out);
        bs_iov.iov_base = (void *)first_vcl;
        bs_iov.iov_len = slice_size;
    }
    bs_res.base.target = PIPE_BUFFER;
    bs_res.base.width0 = slice_size;
    bs_res.iov = &bs_iov;
    bs_res.num_iovs = 1u;

    dec_desc_res.base.target = PIPE_BUFFER;
    dec_desc_res.base.width0 = sizeof(dec_desc);
    dec_desc_res.iov = &dec_desc_iov;
    dec_desc_res.num_iovs = 1u;

    vrend_ctx_resource_insert(ctx.res_hash, 64u, &bs_res);
    vrend_ctx_resource_insert(ctx.res_hash, 66u, &dec_desc_res);

    CHECK_GOTO(vrend_video_create_codec(vctx, 11u,
                                        PIPE_VIDEO_PROFILE_MPEG4_AVC_MAIN,
                                        PIPE_VIDEO_ENTRYPOINT_BITSTREAM,
                                        PIPE_VIDEO_CHROMA_FORMAT_420,
                                        41u, dec_coded_w, dec_coded_h, 2u, 0u) == 0,
               "create production decode codec", out);

    /* Case 1: async decode + swap handle 60 while in flight -> upload MUST hit snapshotted gl_id 501, not 999. */
    stub_tex_upload_count = 0;
    stub_color_mask_global_calls = 0;
    stub_color_maski_other_idx = 0;
    stub_color_maski_zero_calls = 0;
    stub_fence_sync_fail = false;
    stub_fence_sync_created = 0;
    stub_fence_sync_deleted = 0;
    stub_wait_sync_calls = 0;
    stub_finish_calls = 0;
    stub_client_wait_sync_result = GL_TIMEOUT_EXPIRED;
    CHECK_GOTO(vrend_video_begin_frame(vctx, 11u, 200u) == 0, "prod async begin 1", out);
    CHECK_GOTO(vrend_video_decode_bitstream(vctx, 11u, 200u, 66u, 1u, &slice_handle, &slice_size) == 0,
               "prod async decode 1", out);
    CHECK_GOTO(vrend_video_end_frame(vctx, 11u, 200u) == 0, "prod async end 1", out);
    uint64_t async_seq1 = vrend_video_decode_seq();
    CHECK_GOTO(y_tex.video_pending == 1u && uv_tex.video_pending == 1u && vrend_video_pending_total == 2u,
               "plane resources marked pending while async decode is in flight", out);
    vrend_ctx_resource_remove(ctx.res_hash, 60u);
    vrend_ctx_resource_insert(ctx.res_hash, 60u, &swap_y_tex);
    vrend_video_finish_pending(&y_tex);
    CHECK_GOTO(y_tex.video_pending == 0u && uv_tex.video_pending == 0u && vrend_video_pending_total == 0u,
               "finish_pending cleared plane markers", out);
    CHECK_GOTO(stub_fence_sync_created == 1u && !vrend_video_uploads_done(async_seq1),
               "pending upload GLsync holds dependent guest fence until GPU signals", out);
    /* Cross-context texture use before upload GLsync signals must emit GPU glWaitSync. */
    CGLSetCurrentContext(cgl_ctx2);
    vrend_video_finish_pending(&y_tex);
    CHECK_GOTO(stub_wait_sync_calls == 1u,
               "cross-context texture use issues glWaitSync on un-signaled upload", out);
    CGLSetCurrentContext(cgl_ctx);
    /* Blocking wait timeout must not retire or delete the fence. */
    CHECK_GOTO(!vrend_video_uploads_wait(async_seq1) &&
               stub_fence_sync_deleted == 0u && vrend_video_upload_sync_count == 1u,
               "blocking upload wait timeout preserves fence", out);
    /* GL_WAIT_FAILED must not retire or delete the fence in any helper. */
    stub_client_wait_sync_result = GL_WAIT_FAILED;
    vrend_video_decode_poll();
    CHECK_GOTO(stub_fence_sync_deleted == 0u && vrend_video_upload_sync_count == 1u,
               "GL_WAIT_FAILED during poll pruning preserves fence", out);
    CHECK_GOTO(!vrend_video_uploads_done(async_seq1) &&
               !vrend_video_uploads_wait(async_seq1) &&
               stub_fence_sync_deleted == 0u && vrend_video_upload_sync_count == 1u,
               "GL_WAIT_FAILED in uploads_done/wait preserves fence", out);
    CGLSetCurrentContext(cgl_ctx2);
    vrend_video_finish_pending(&y_tex);
    CHECK_GOTO(stub_wait_sync_calls == 2u &&
               stub_fence_sync_deleted == 0u && vrend_video_upload_sync_count == 1u &&
               y_tex.video_upload_seq == async_seq1,
               "GL_WAIT_FAILED on cross-context read preserves fence and emits glWaitSync", out);
    CGLSetCurrentContext(cgl_ctx);
    /* GL_CONDITION_SATISFIED on blocking wait retires and deletes the fence cleanly. */
    stub_client_wait_sync_result = GL_CONDITION_SATISFIED;
    CHECK_GOTO(vrend_video_uploads_wait(async_seq1) && stub_fence_sync_deleted == 1u &&
               vrend_video_upload_sync_count == 0u,
               "GL_CONDITION_SATISFIED on blocking wait retires and deletes sync object", out);
    stub_client_wait_sync_result = GL_ALREADY_SIGNALED;
    CHECK_GOTO(stub_tex_upload_count == 2u &&
               stub_tex_upload_ids[0] == 501u && stub_tex_upload_ids[1] == 502u,
               "async completion wrote snapshotted original textures despite handle swap", out);
    CHECK_GOTO(stub_color_mask_global_calls == 0u &&
               stub_color_maski_other_idx == 0u &&
               stub_color_maski_zero_calls >= 2u,
               "async completion preserved independent MRT color masks via glColorMaski(0)", out);

    /* Restore handle 60 to y_tex. */
    vrend_ctx_resource_remove(ctx.res_hash, 60u);
    vrend_ctx_resource_insert(ctx.res_hash, 60u, &y_tex);

    /* Case 2: same-target back-to-back reuse flushes cleanly without reentrancy corruption. */
    stub_tex_upload_count = 0;
    CHECK_GOTO(vrend_video_begin_frame(vctx, 11u, 200u) == 0, "prod reuse begin 1", out);
    CHECK_GOTO(vrend_video_decode_bitstream(vctx, 11u, 200u, 66u, 1u, &slice_handle, &slice_size) == 0,
               "prod reuse decode 1", out);
    CHECK_GOTO(vrend_video_end_frame(vctx, 11u, 200u) == 0, "prod reuse end 1", out);
    CHECK_GOTO(vrend_video_begin_frame(vctx, 11u, 200u) == 0, "prod reuse begin 2", out);
    CHECK_GOTO(vrend_video_decode_bitstream(vctx, 11u, 200u, 66u, 1u, &slice_handle, &slice_size) == 0,
               "prod reuse decode 2", out);
    CHECK_GOTO(vrend_video_end_frame(vctx, 11u, 200u) == 0, "prod reuse end 2", out);
    /* Case 3: immediate encode from a DIFFERENT buffer (201) sharing the same planes flushes decode 2 first. */
    memset(feed_bytes, 0, sizeof(feed_bytes));
    CHECK_GOTO(vrend_video_begin_frame(vctx, 10u, 201u) == 0, "shared-plane encode begin", out);
    CHECK_GOTO(vrend_video_encode_bitstream(vctx, 10u, 201u, 63u, 62u, 65u) == 0,
               "shared-plane encode flushes pending decode on buffer 200 first", out);
    CHECK_GOTO(y_tex.video_pending == 0u && vrend_video_pending_total == 0u,
               "shared-plane encode cleared pending decode before uploading", out);
    CHECK_GOTO(vrend_video_end_frame(vctx, 10u, 201u) == 0, "shared-plane encode end", out);
    CHECK_GOTO(feed_bytes[0] == VIRGL_VIDEO_ENCODE_STAT_SUCCESS && stub_tex_upload_count == 4u,
               "same-target reuse + shared-plane encode completed all uploads and succeeded", out);

    /* Case 4: TRYOMARCHY_VIDEO_DECODE_SYNC=1 must not allocate or leak upload GLsyncs. */
    {
        CHECK_GOTO(vrend_video_uploads_done(vrend_video_decode_seq()) &&
                   vrend_video_upload_sync_count == 0u,
                   "prior async upload syncs drained before sync-mode check", out);
        unsigned created_before = stub_fence_sync_created;
        setenv("TRYOMARCHY_VIDEO_DECODE_SYNC", "1", 1);
        CHECK_GOTO(vrend_video_begin_frame(vctx, 11u, 200u) == 0, "sync mode begin", out);
        CHECK_GOTO(vrend_video_decode_bitstream(vctx, 11u, 200u, 66u, 1u, &slice_handle, &slice_size) == 0,
                   "sync mode decode", out);
        CHECK_GOTO(vrend_video_end_frame(vctx, 11u, 200u) == 0, "sync mode end", out);
        unsetenv("TRYOMARCHY_VIDEO_DECODE_SYNC");
        CHECK_GOTO(stub_fence_sync_created == created_before && vrend_video_upload_sync_count == 0u,
                   "synchronous diagnostic decode allocates no upload GLsyncs", out);
    }

    /* Case 4b: failed glFenceSync finishes synchronously in the issuing context. */
    {
        unsigned finish_before = stub_finish_calls;
        unsigned created_before = stub_fence_sync_created;
        stub_fence_sync_fail = true;
        CHECK_GOTO(vrend_video_begin_frame(vctx, 11u, 200u) == 0, "fence fail begin", out);
        CHECK_GOTO(vrend_video_decode_bitstream(vctx, 11u, 200u, 66u, 1u, &slice_handle, &slice_size) == 0,
                   "fence fail decode", out);
        CHECK_GOTO(vrend_video_end_frame(vctx, 11u, 200u) == 0, "fence fail end", out);
        vrend_video_finish_pending(&y_tex);
        stub_fence_sync_fail = false;
        CHECK_GOTO(stub_fence_sync_created == created_before &&
                   stub_finish_calls == finish_before + 1u &&
                   vrend_video_upload_sync_count == 0u &&
                   y_tex.video_upload_seq == 0u,
                   "failed glFenceSync calls glFinish synchronously instead of leaving upload untracked", out);
    }

    /* Case 5: destroy context while a decode is in flight -> releases all refs and clears pending counters. */
    CHECK_GOTO(vrend_video_begin_frame(vctx, 11u, 200u) == 0, "inflight ctx destroy begin", out);
    CHECK_GOTO(vrend_video_decode_bitstream(vctx, 11u, 200u, 66u, 1u, &slice_handle, &slice_size) == 0,
               "inflight ctx destroy decode", out);
    CHECK_GOTO(vrend_video_end_frame(vctx, 11u, 200u) == 0, "inflight ctx destroy end", out);
    vrend_video_destroy_context(vctx);
    vctx = NULL;
    CHECK_GOTO(y_tex.video_pending == 0u && uv_tex.video_pending == 0u &&
               vrend_video_pending_total == 0u &&
               y_tex.base.reference.count == 1 && uv_tex.base.reference.count == 1,
               "in-flight context teardown cleared pending markers without leaking resource refs", out);

    puts("PASS: vrend_video async integration snapshots planes, preserves MRT masks, serializes reuse/encode, and cleans up refs");
    ok = true;
out:
    stub_fence_sync_fail = false;
    stub_client_wait_sync_result = GL_ALREADY_SIGNALED;
    unsetenv("TRYOMARCHY_VIDEO_DECODE_SYNC");
    stub_get_tex_active = false;
    free(vcl_avcc);
    if (vctx)
        vrend_video_destroy_context(vctx);
    if (ctx.res_hash)
        vrend_ctx_resource_fini_table(ctx.res_hash);
    vrend_video_fini();
    if (cgl_ctx2)
        CGLReleaseContext(cgl_ctx2);
    if (cgl_ctx) {
        CGLSetCurrentContext(NULL);
        CGLReleaseContext(cgl_ctx);
    }
    return ok;
}

static bool test_apple_videotoolbox_roundtrip(void)
{
    return run_apple_roundtrip_case(PIPE_VIDEO_PROFILE_MPEG4_AVC_MAIN,
                                    PIPE_FORMAT_NV12, "H.264 Main NV12") &&
           run_apple_roundtrip_case(PIPE_VIDEO_PROFILE_HEVC_MAIN,
                                    PIPE_FORMAT_NV12, "HEVC Main NV12") &&
           run_apple_roundtrip_case(PIPE_VIDEO_PROFILE_HEVC_MAIN_10,
                                    PIPE_FORMAT_P010, "HEVC Main10 P010") &&
           test_apple_videotoolbox_async_decode() &&
           test_vrend_video_async_integration();
}

struct av1_decode_test_state {
    bool decode_called;
    bool is_16bit;
    uint32_t y_w;
    uint32_t y_h;
    uint64_t y_mean;
    uint64_t uv_mean;
};

static struct av1_decode_test_state av1_dec_state;

static void av1_decode_completed_cb(UNUSED struct virgl_video_codec *codec,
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
        size_t uv_w = IOSurfaceGetWidthOfPlane(ios, 1);
        size_t uv_h = IOSurfaceGetHeightOfPlane(ios, 1);

        if (y_base && uv_base && y_w == 128u && y_h == 128u && uv_w == 64u && uv_h == 64u) {
            uint64_t y_sum = 0;
            uint64_t uv_sum = 0;

            if (dmabuf->is_16bit) {
                for (size_t r = 0; r < y_h; r++) {
                    const uint16_t *row = (const uint16_t *)(y_base + r * y_bpr);
                    for (size_t c = 0; c < y_w; c++)
                        y_sum += row[c];
                }
                for (size_t r = 0; r < uv_h; r++) {
                    const uint16_t *row = (const uint16_t *)(uv_base + r * uv_bpr);
                    for (size_t c = 0; c < uv_w * 2u; c++)
                        uv_sum += row[c];
                }
            } else {
                for (size_t r = 0; r < y_h; r++) {
                    const uint8_t *row = y_base + r * y_bpr;
                    for (size_t c = 0; c < y_w; c++)
                        y_sum += row[c];
                }
                for (size_t r = 0; r < uv_h; r++) {
                    const uint8_t *row = uv_base + r * uv_bpr;
                    for (size_t c = 0; c < uv_w * 2u; c++)
                        uv_sum += row[c];
                }
            }
            av1_dec_state.decode_called = true;
            av1_dec_state.is_16bit = dmabuf->is_16bit;
            av1_dec_state.y_w = (uint32_t)y_w;
            av1_dec_state.y_h = (uint32_t)y_h;
            av1_dec_state.y_mean = y_sum / (y_w * y_h);
            av1_dec_state.uv_mean = uv_sum / (uv_w * uv_h * 2u);
        }
        IOSurfaceUnlock(ios, kIOSurfaceLockReadOnly, NULL);
    }
}

static bool run_apple_av1_decode_case(bool is_10bit, const char *label)
{
    bool ok = false;
    bool vt_inited = false;
    const uint8_t *bs = is_10bit ? av1_keyframe_10bit_bs : av1_keyframe_8bit_bs;
    const size_t bs_len = is_10bit ? sizeof(av1_keyframe_10bit_bs) : sizeof(av1_keyframe_8bit_bs);
    const void *bs_ptr = bs;
    const unsigned bs_size = (unsigned)bs_len;
    struct virgl_video_callbacks cbs = {
        .decode_completed = av1_decode_completed_cb,
    };
    struct virgl_video_create_codec_args dec_args = {
        .profile = PIPE_VIDEO_PROFILE_AV1_MAIN,
        .entrypoint = PIPE_VIDEO_ENTRYPOINT_BITSTREAM,
        .chroma_format = PIPE_VIDEO_CHROMA_FORMAT_420,
        .level = 17u,
        .width = 128u,
        .height = 128u,
        .max_references = 8u,
    };
    struct virgl_video_create_buffer_args buf_args = {
        .format = is_10bit ? PIPE_FORMAT_P010 : PIPE_FORMAT_NV12,
        .width = 128u,
        .height = 128u,
        .interlaced = false,
    };
    struct virgl_video_codec *dec_codec = NULL;
    struct virgl_video_buffer *dst_buf = NULL;
    union virgl_picture_desc dec_desc;

    memset(&av1_dec_state, 0, sizeof(av1_dec_state));
    CHECK_GOTO(virgl_video_init(-1, &cbs, 0u) == 0, "init virgl_video_vt for AV1 decode", out);
    vt_inited = true;

    dec_codec = virgl_video_create_codec(&dec_args);
    dst_buf = virgl_video_create_buffer(&buf_args);
    CHECK_GOTO(dec_codec && dst_buf, "create AV1 decoder and target buffer", out);

    memset(&dec_desc, 0, sizeof(dec_desc));
    init_av1_keyframe_desc(&dec_desc.av1, is_10bit, bs_len);

    CHECK_GOTO(virgl_video_begin_frame(dec_codec, dst_buf) == 0, "AV1 decode begin_frame", out);
    CHECK_GOTO(virgl_video_decode_bitstream(dec_codec, dst_buf, &dec_desc,
                                            1u, &bs_ptr, &bs_size) == 0,
               "AV1 decode_bitstream", out);
    CHECK_GOTO(virgl_video_end_frame(dec_codec, dst_buf) == 0, "AV1 decode end_frame", out);

    CHECK_GOTO(av1_dec_state.decode_called &&
               av1_dec_state.is_16bit == is_10bit &&
               av1_dec_state.y_w == 128u && av1_dec_state.y_h == 128u &&
               av1_dec_state.y_mean > 0u && av1_dec_state.uv_mean > 0u,
               "virgl_video_vt AV1 decode produced non-zero luma and chroma planes", out);
    printf("PASS: hardware virgl_video_vt 128x128 %s decode (y_mean=%llu uv_mean=%llu)\n",
           label, (unsigned long long)av1_dec_state.y_mean, (unsigned long long)av1_dec_state.uv_mean);
    ok = true;
out:
    if (dec_codec)
        virgl_video_destroy_codec(dec_codec);
    if (dst_buf)
        virgl_video_destroy_buffer(dst_buf);
    if (vt_inited)
        virgl_video_destroy();
    return ok;
}

static struct {
    unsigned pending_on;
    unsigned pending_off;
    unsigned pending_null_on;
    unsigned pending_null_off;
    struct virgl_video_buffer *last_pending_on_target;
    unsigned completed_count;
    struct virgl_video_buffer *completed_order[16];
    bool completed_is_16bit[16];
    uint64_t completed_y_mean[16];
    uint64_t completed_uv_mean[16];
} av1_async_state;

static void av1_async_decode_pending_cb(UNUSED struct virgl_video_codec *codec,
                                        struct virgl_video_buffer *target,
                                        bool pending)
{
    if (pending) {
        av1_async_state.pending_on++;
        av1_async_state.last_pending_on_target = target;
        if (!target)
            av1_async_state.pending_null_on++;
    } else {
        av1_async_state.pending_off++;
        if (!target)
            av1_async_state.pending_null_off++;
    }
}

static void av1_async_decode_completed_cb(UNUSED struct virgl_video_codec *codec,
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
        size_t uv_w = IOSurfaceGetWidthOfPlane(ios, 1);
        size_t uv_h = IOSurfaceGetHeightOfPlane(ios, 1);

        if (y_base && uv_base && y_w == 128u && y_h == 128u && uv_w == 64u && uv_h == 64u) {
            uint64_t y_sum = 0;
            uint64_t uv_sum = 0;

            if (dmabuf->is_16bit) {
                for (size_t r = 0; r < y_h; r++) {
                    const uint16_t *row = (const uint16_t *)(y_base + r * y_bpr);
                    for (size_t c = 0; c < y_w; c++)
                        y_sum += row[c];
                }
                for (size_t r = 0; r < uv_h; r++) {
                    const uint16_t *row = (const uint16_t *)(uv_base + r * uv_bpr);
                    for (size_t c = 0; c < uv_w * 2u; c++)
                        uv_sum += row[c];
                }
            } else {
                for (size_t r = 0; r < y_h; r++) {
                    const uint8_t *row = y_base + r * y_bpr;
                    for (size_t c = 0; c < y_w; c++)
                        y_sum += row[c];
                }
                for (size_t r = 0; r < uv_h; r++) {
                    const uint8_t *row = uv_base + r * uv_bpr;
                    for (size_t c = 0; c < uv_w * 2u; c++)
                        uv_sum += row[c];
                }
            }
            if (av1_async_state.completed_count < 16u) {
                unsigned idx = av1_async_state.completed_count;
                av1_async_state.completed_order[idx] = dmabuf->buf;
                av1_async_state.completed_is_16bit[idx] = dmabuf->is_16bit;
                av1_async_state.completed_y_mean[idx] = y_sum / (y_w * y_h);
                av1_async_state.completed_uv_mean[idx] = uv_sum / (uv_w * uv_h * 2u);
            }
            av1_async_state.completed_count++;
        }
        IOSurfaceUnlock(ios, kIOSurfaceLockReadOnly, NULL);
    }
}

static bool test_apple_av1_async_decode(void)
{
    bool ok = false;
    bool vt_inited = false;
    static const uint8_t corrupt_bs[64] = {
        0xffu, 0x00u, 0xffu, 0x00u, 0xdeu, 0xadu, 0xbeu, 0xefu,
        0xffu, 0xffu, 0xffu, 0xffu, 0x00u, 0x00u, 0x00u, 0x00u,
    };
    const void *bs8_ptr = av1_keyframe_8bit_bs;
    const unsigned bs8_size = (unsigned)sizeof(av1_keyframe_8bit_bs);
    const void *bs10_ptr = av1_keyframe_10bit_bs;
    const unsigned bs10_size = (unsigned)sizeof(av1_keyframe_10bit_bs);
    const void *corrupt_ptr = corrupt_bs;
    const unsigned corrupt_size = (unsigned)sizeof(corrupt_bs);
    struct virgl_video_callbacks cbs = {
        .decode_completed = av1_async_decode_completed_cb,
        .decode_pending = av1_async_decode_pending_cb,
    };
    struct virgl_video_create_codec_args dec_args = {
        .profile = PIPE_VIDEO_PROFILE_AV1_MAIN,
        .entrypoint = PIPE_VIDEO_ENTRYPOINT_BITSTREAM,
        .chroma_format = PIPE_VIDEO_CHROMA_FORMAT_420,
        .level = 17u,
        .width = 128u,
        .height = 128u,
        .max_references = 8u,
    };
    struct virgl_video_create_buffer_args buf8_args = {
        .format = PIPE_FORMAT_NV12,
        .width = 128u,
        .height = 128u,
        .interlaced = false,
    };
    struct virgl_video_create_buffer_args buf10_args = {
        .format = PIPE_FORMAT_P010,
        .width = 128u,
        .height = 128u,
        .interlaced = false,
    };
    struct virgl_video_codec *dec_codec = NULL;
    struct virgl_video_buffer *dst8[3] = { NULL, NULL, NULL };
    struct virgl_video_buffer *hidden_buf = NULL;
    struct virgl_video_buffer *dst10 = NULL;
    struct virgl_video_buffer *fg_buf = NULL;
    struct virgl_video_buffer *cancel_buf = NULL;
    union virgl_picture_desc desc8, desc_hidden, desc_altref, desc10, desc_fg;
    union virgl_picture_desc desc_corrupt, desc_corrupt_hidden, desc_inter;
    uint64_t seqs[4];

    memset(&av1_async_state, 0, sizeof(av1_async_state));
    unsetenv("TRYOMARCHY_VIDEO_DECODE_SYNC");
    CHECK_GOTO(virgl_video_init(-1, &cbs, 0u) == 0, "init virgl_video_vt for async AV1", out);
    vt_inited = true;

    dec_codec = virgl_video_create_codec(&dec_args);
    for (unsigned i = 0; i < 3u; i++)
        dst8[i] = virgl_video_create_buffer(&buf8_args);
    hidden_buf = virgl_video_create_buffer(&buf8_args);
    dst10 = virgl_video_create_buffer(&buf10_args);
    fg_buf = virgl_video_create_buffer(&buf8_args);
    cancel_buf = virgl_video_create_buffer(&buf10_args);
    CHECK_GOTO(dec_codec && dst8[0] && dst8[1] && dst8[2] &&
               hidden_buf && dst10 && fg_buf && cancel_buf,
               "create async AV1 decoder and buffers", out);

    memset(&desc8, 0, sizeof(desc8));
    init_av1_keyframe_desc(&desc8.av1, false, sizeof(av1_keyframe_8bit_bs));

    desc_hidden = desc8;
    desc_hidden.av1.picture_parameter.pic_info_fields.frame_type = 2;
    desc_hidden.av1.picture_parameter.pic_info_fields.show_frame = 0;
    desc_hidden.av1.picture_parameter.pic_info_fields.showable_frame = 0;
    desc_hidden.av1.picture_parameter.order_hint = 2;

    desc_altref = desc8;
    desc_altref.av1.picture_parameter.pic_info_fields.frame_type = 0;
    desc_altref.av1.picture_parameter.pic_info_fields.show_frame = 0;
    desc_altref.av1.picture_parameter.pic_info_fields.showable_frame = 1;
    desc_altref.av1.picture_parameter.order_hint = 4;

    memset(&desc10, 0, sizeof(desc10));
    init_av1_keyframe_desc(&desc10.av1, true, sizeof(av1_keyframe_10bit_bs));

    desc_fg = desc8;
    desc_fg.av1.film_grain_target = virgl_video_buffer_id(fg_buf);
    desc_fg.av1.picture_parameter.seq_info_fields.film_grain_params_present = 1;
    desc_fg.av1.picture_parameter.film_grain_info.film_grain_info_fields.apply_grain = 1;
    desc_fg.av1.picture_parameter.film_grain_info.grain_seed = 1234u;
    desc_fg.av1.picture_parameter.film_grain_info.num_y_points = 2u;
    desc_fg.av1.picture_parameter.film_grain_info.point_y_value[0] = 16u;
    desc_fg.av1.picture_parameter.film_grain_info.point_y_scaling[0] = 10u;
    desc_fg.av1.picture_parameter.film_grain_info.point_y_value[1] = 235u;
    desc_fg.av1.picture_parameter.film_grain_info.point_y_scaling[1] = 10u;

    desc_corrupt = desc8;
    desc_corrupt.av1.picture_parameter.frame_width = 4u;
    desc_corrupt.av1.picture_parameter.frame_height = 4u;
    desc_corrupt.av1.picture_parameter.width_in_sbs[0] = 1u;
    desc_corrupt.av1.picture_parameter.height_in_sbs[0] = 1u;
    desc_corrupt.av1.slice_parameter.slice_data_size[0] = corrupt_size;

    desc_corrupt_hidden = desc_corrupt;
    desc_corrupt_hidden.av1.picture_parameter.pic_info_fields.frame_type = 2;
    desc_corrupt_hidden.av1.picture_parameter.pic_info_fields.show_frame = 0;
    desc_corrupt_hidden.av1.picture_parameter.pic_info_fields.showable_frame = 0;
    desc_corrupt_hidden.av1.picture_parameter.order_hint = 5;

    desc_inter = desc8;
    desc_inter.av1.picture_parameter.pic_info_fields.frame_type = 1;
    desc_inter.av1.picture_parameter.order_hint = 6;
    desc_inter.av1.ref[0] = virgl_video_buffer_id(dst8[0]);

    /* Frame 0: visible 8-bit keyframe. */
    CHECK_GOTO(virgl_video_begin_frame(dec_codec, dst8[0]) == 0, "async AV1 f0 begin", out);
    CHECK_GOTO(virgl_video_decode_bitstream(dec_codec, dst8[0], &desc8, 1u, &bs8_ptr, &bs8_size) == 0,
               "async AV1 f0 decode", out);
    CHECK_GOTO(virgl_video_end_frame(dec_codec, dst8[0]) == 0, "async AV1 f0 end", out);
    seqs[0] = virgl_video_decode_seq();

    /* Frame 1: hidden non-showable intra-only frame. Destroying hidden_buf must not cancel it. */
    CHECK_GOTO(virgl_video_begin_frame(dec_codec, hidden_buf) == 0, "async AV1 f1 hidden begin", out);
    CHECK_GOTO(virgl_video_decode_bitstream(dec_codec, hidden_buf, &desc_hidden, 1u, &bs8_ptr, &bs8_size) == 0,
               "async AV1 f1 hidden decode", out);
    CHECK_GOTO(virgl_video_end_frame(dec_codec, hidden_buf) == 0, "async AV1 f1 hidden end", out);
    seqs[1] = virgl_video_decode_seq();
    virgl_video_destroy_buffer(hidden_buf);
    hidden_buf = NULL;

    /* Frame 2: hidden showable alt-ref (emits show_existing_frame). */
    CHECK_GOTO(virgl_video_begin_frame(dec_codec, dst8[1]) == 0, "async AV1 f2 altref begin", out);
    CHECK_GOTO(virgl_video_decode_bitstream(dec_codec, dst8[1], &desc_altref, 1u, &bs8_ptr, &bs8_size) == 0,
               "async AV1 f2 altref decode", out);
    CHECK_GOTO(virgl_video_end_frame(dec_codec, dst8[1]) == 0, "async AV1 f2 altref end", out);
    seqs[2] = virgl_video_decode_seq();

    /* Frame 3: visible 8-bit keyframe. */
    CHECK_GOTO(virgl_video_begin_frame(dec_codec, dst8[2]) == 0, "async AV1 f3 begin", out);
    CHECK_GOTO(virgl_video_decode_bitstream(dec_codec, dst8[2], &desc8, 1u, &bs8_ptr, &bs8_size) == 0,
               "async AV1 f3 decode", out);
    CHECK_GOTO(virgl_video_end_frame(dec_codec, dst8[2]) == 0, "async AV1 f3 end", out);
    seqs[3] = virgl_video_decode_seq();

    CHECK_GOTO(seqs[0] < seqs[1] && seqs[1] < seqs[2] && seqs[2] < seqs[3],
               "async AV1 sequence numbers advance strictly", out);
    CHECK_GOTO(av1_async_state.pending_on == 4u && av1_async_state.pending_null_on == 1u,
               "async AV1 notified decode_pending for visible and hidden frames", out);

    virgl_video_decode_finish(async_match_buffer, dst8[2]);
    CHECK_GOTO(virgl_video_decode_done(seqs[3]), "async AV1 target barrier retired all 4 frames", out);
    CHECK_GOTO(av1_async_state.completed_count == 3u &&
               av1_async_state.pending_off == 4u &&
               av1_async_state.pending_null_off == 1u &&
               av1_async_state.completed_order[0] == dst8[0] &&
               av1_async_state.completed_order[1] == dst8[1] &&
               av1_async_state.completed_order[2] == dst8[2] &&
               !av1_async_state.completed_is_16bit[0] &&
               !av1_async_state.completed_is_16bit[1] &&
               !av1_async_state.completed_is_16bit[2] &&
               av1_async_state.completed_y_mean[0] > 0u && av1_async_state.completed_uv_mean[0] > 0u &&
               av1_async_state.completed_y_mean[1] > 0u && av1_async_state.completed_uv_mean[1] > 0u &&
               av1_async_state.completed_y_mean[2] > 0u && av1_async_state.completed_uv_mean[2] > 0u,
               "async AV1 delivered visible/alt-ref frames in FIFO order and skipped hidden output", out);

    /* Film-grain output routing: target=dst8[0] (reference), film_grain_target=fg_buf (display). */
    CHECK_GOTO(virgl_video_begin_frame(dec_codec, dst8[0]) == 0, "async AV1 film grain begin", out);
    CHECK_GOTO(virgl_video_decode_bitstream(dec_codec, dst8[0], &desc_fg, 1u, &bs8_ptr, &bs8_size) == 0,
               "async AV1 film grain decode", out);
    CHECK_GOTO(virgl_video_end_frame(dec_codec, dst8[0]) == 0, "async AV1 film grain end", out);
    CHECK_GOTO(av1_async_state.last_pending_on_target == fg_buf,
               "async AV1 film grain marks decode_pending on film_grain_target, not reference surface", out);
    virgl_video_decode_finish(async_match_buffer, fg_buf);
    CHECK_GOTO(av1_async_state.completed_count == 4u &&
               av1_async_state.completed_order[3] == fg_buf &&
               av1_async_state.completed_y_mean[3] > 0u &&
               av1_async_state.completed_uv_mean[3] > 0u,
               "async AV1 film grain delivers decoded pixels to film_grain_target", out);

    /* Sequence/bit-depth switch (8-bit -> 10-bit): must drain in-flight 8-bit frame before recreating session. */
    CHECK_GOTO(virgl_video_begin_frame(dec_codec, dst8[0]) == 0, "async AV1 switch 8-bit begin", out);
    CHECK_GOTO(virgl_video_decode_bitstream(dec_codec, dst8[0], &desc8, 1u, &bs8_ptr, &bs8_size) == 0,
               "async AV1 switch 8-bit decode", out);
    CHECK_GOTO(virgl_video_end_frame(dec_codec, dst8[0]) == 0, "async AV1 switch 8-bit end", out);

    CHECK_GOTO(virgl_video_begin_frame(dec_codec, dst10) == 0, "async AV1 switch 10-bit begin", out);
    CHECK_GOTO(virgl_video_decode_bitstream(dec_codec, dst10, &desc10, 1u, &bs10_ptr, &bs10_size) == 0,
               "async AV1 switch 10-bit decode", out);
    CHECK_GOTO(virgl_video_end_frame(dec_codec, dst10) == 0, "async AV1 switch 10-bit end", out);

    virgl_video_decode_finish(async_match_buffer, dst10);
    CHECK_GOTO(av1_async_state.completed_count == 6u &&
               av1_async_state.pending_on == 7u &&
               av1_async_state.pending_off == 7u &&
               av1_async_state.completed_order[4] == dst8[0] &&
               !av1_async_state.completed_is_16bit[4] &&
               av1_async_state.completed_order[5] == dst10 &&
               av1_async_state.completed_is_16bit[5] &&
               av1_async_state.completed_y_mean[5] > 0u &&
               av1_async_state.completed_uv_mean[5] > 0u,
               "async AV1 drained 8-bit frame before switching to 10-bit P010 session", out);

    /* TRYOMARCHY_VIDEO_DECODE_SYNC=1 fallback for AV1 10-bit, film grain, and hidden frame. */
    setenv("TRYOMARCHY_VIDEO_DECODE_SYNC", "1", 1);
    CHECK_GOTO(virgl_video_begin_frame(dec_codec, dst10) == 0, "sync AV1 10-bit begin", out);
    CHECK_GOTO(virgl_video_decode_bitstream(dec_codec, dst10, &desc10, 1u, &bs10_ptr, &bs10_size) == 0,
               "sync AV1 10-bit decode", out);
    CHECK_GOTO(virgl_video_end_frame(dec_codec, dst10) == 0, "sync AV1 10-bit end", out);
    CHECK_GOTO(av1_async_state.completed_count == 7u &&
               av1_async_state.pending_on == 7u &&
               av1_async_state.completed_is_16bit[6] &&
               av1_async_state.completed_y_mean[6] > 0u,
               "TRYOMARCHY_VIDEO_DECODE_SYNC=1 decodes AV1 10-bit synchronously without pending hooks", out);

    CHECK_GOTO(virgl_video_begin_frame(dec_codec, dst8[0]) == 0, "sync AV1 film grain begin", out);
    CHECK_GOTO(virgl_video_decode_bitstream(dec_codec, dst8[0], &desc_fg, 1u, &bs8_ptr, &bs8_size) == 0,
               "sync AV1 film grain decode", out);
    CHECK_GOTO(virgl_video_end_frame(dec_codec, dst8[0]) == 0, "sync AV1 film grain end", out);
    CHECK_GOTO(av1_async_state.completed_count == 8u &&
               av1_async_state.completed_order[7] == fg_buf &&
               av1_async_state.completed_y_mean[7] > 0u,
               "TRYOMARCHY_VIDEO_DECODE_SYNC=1 routes film grain output to film_grain_target", out);

    CHECK_GOTO(virgl_video_begin_frame(dec_codec, dst8[0]) == 0, "sync AV1 hidden begin", out);
    CHECK_GOTO(virgl_video_decode_bitstream(dec_codec, dst8[0], &desc_hidden, 1u, &bs8_ptr, &bs8_size) == 0,
               "sync AV1 hidden decode", out);
    CHECK_GOTO(virgl_video_end_frame(dec_codec, dst8[0]) == 0, "sync AV1 hidden end", out);
    CHECK_GOTO(av1_async_state.completed_count == 8u && av1_async_state.pending_on == 7u,
               "TRYOMARCHY_VIDEO_DECODE_SYNC=1 decodes hidden AV1 frame without calling decode_completed", out);
    unsetenv("TRYOMARCHY_VIDEO_DECODE_SYNC");

    /* Worker error recovery: valid frame A + corrupt frame B -> A retires before reset,
     * empty-DPB inter frame C is skipped cleanly, and keyframe D recovers on a fresh session. */
    {
        unsigned completed_before = av1_async_state.completed_count;
        uint64_t seq_b;

        CHECK_GOTO(virgl_video_begin_frame(dec_codec, dst8[0]) == 0, "recovery A begin", out);
        CHECK_GOTO(virgl_video_decode_bitstream(dec_codec, dst8[0], &desc8, 1u, &bs8_ptr, &bs8_size) == 0,
                   "recovery A decode", out);
        CHECK_GOTO(virgl_video_end_frame(dec_codec, dst8[0]) == 0, "recovery A end", out);

        CHECK_GOTO(virgl_video_begin_frame(dec_codec, dst8[1]) == 0, "recovery B corrupt begin", out);
        CHECK_GOTO(virgl_video_decode_bitstream(dec_codec, dst8[1], &desc_corrupt, 1u, &corrupt_ptr, &corrupt_size) == 0,
                   "recovery B corrupt decode", out);
        CHECK_GOTO(virgl_video_end_frame(dec_codec, dst8[1]) == 0, "recovery B corrupt end", out);
        seq_b = virgl_video_decode_seq();
        CHECK_GOTO(virgl_video_decode_wait(seq_b, 2000u), "worker finished A and failed B", out);

        CHECK_GOTO(virgl_video_begin_frame(dec_codec, dst8[2]) == 0, "recovery C inter begin", out);
        CHECK_GOTO(virgl_video_decode_bitstream(dec_codec, dst8[2], &desc_inter, 1u, &bs8_ptr, &bs8_size) == 0,
                   "recovery C inter decode", out);
        CHECK_GOTO(virgl_video_end_frame(dec_codec, dst8[2]) == 0, "recovery C inter skips on broken runner", out);
        CHECK_GOTO(av1_async_state.completed_count == completed_before + 1u &&
                   av1_async_state.completed_order[completed_before] == dst8[0] &&
                   av1_async_state.pending_off == av1_async_state.pending_on,
                   "broken AV1 runner recovery retired completed frame A before detaching", out);

        CHECK_GOTO(virgl_video_begin_frame(dec_codec, dst8[2]) == 0, "recovery D keyframe begin", out);
        CHECK_GOTO(virgl_video_decode_bitstream(dec_codec, dst8[2], &desc8, 1u, &bs8_ptr, &bs8_size) == 0,
                   "recovery D keyframe decode", out);
        CHECK_GOTO(virgl_video_end_frame(dec_codec, dst8[2]) == 0, "recovery D keyframe end", out);
        virgl_video_decode_finish(async_match_buffer, dst8[2]);
        CHECK_GOTO(av1_async_state.completed_count == completed_before + 2u &&
                   av1_async_state.completed_order[completed_before + 1u] == dst8[2] &&
                   av1_async_state.completed_y_mean[completed_before + 1u] > 0u,
                   "AV1 recovered cleanly on keyframe after broken runner reset", out);

        /* Failed hidden reference frame also invalidates the AV1 runner so dependent inter frames
         * cannot consume a phantom DPB slot, then recovers on the next keyframe. */
        {
            unsigned pending_before_hidden = av1_async_state.pending_on;
            unsigned null_before_hidden = av1_async_state.pending_null_on;
            uint64_t seq_hidden;

            CHECK_GOTO(virgl_video_begin_frame(dec_codec, dst8[0]) == 0, "hidden fail begin", out);
            CHECK_GOTO(virgl_video_decode_bitstream(dec_codec, dst8[0], &desc_corrupt_hidden, 1u, &corrupt_ptr, &corrupt_size) == 0,
                       "hidden fail decode", out);
            CHECK_GOTO(virgl_video_end_frame(dec_codec, dst8[0]) == 0, "hidden fail end", out);
            seq_hidden = virgl_video_decode_seq();
            CHECK_GOTO(virgl_video_decode_wait(seq_hidden, 2000u), "worker finished failed hidden frame", out);

            CHECK_GOTO(virgl_video_begin_frame(dec_codec, dst8[1]) == 0, "hidden fail inter begin", out);
            CHECK_GOTO(virgl_video_decode_bitstream(dec_codec, dst8[1], &desc_inter, 1u, &bs8_ptr, &bs8_size) == 0,
                       "hidden fail inter decode", out);
            CHECK_GOTO(virgl_video_end_frame(dec_codec, dst8[1]) == 0, "hidden fail inter skips on broken runner", out);
            CHECK_GOTO(av1_async_state.pending_on == pending_before_hidden + 1u &&
                       av1_async_state.pending_off == av1_async_state.pending_on &&
                       av1_async_state.pending_null_on == null_before_hidden + 1u &&
                       av1_async_state.pending_null_off == av1_async_state.pending_null_on &&
                       av1_async_state.completed_count == completed_before + 2u,
                       "failed hidden AV1 frame invalidated runner and skipped dependent inter frame", out);

            CHECK_GOTO(virgl_video_begin_frame(dec_codec, dst8[1]) == 0, "hidden fail recover begin", out);
            CHECK_GOTO(virgl_video_decode_bitstream(dec_codec, dst8[1], &desc8, 1u, &bs8_ptr, &bs8_size) == 0,
                       "hidden fail recover decode", out);
            CHECK_GOTO(virgl_video_end_frame(dec_codec, dst8[1]) == 0, "hidden fail recover end", out);
            virgl_video_decode_finish(async_match_buffer, dst8[1]);
            CHECK_GOTO(av1_async_state.completed_count == completed_before + 3u &&
                       av1_async_state.completed_order[completed_before + 2u] == dst8[1] &&
                       av1_async_state.completed_y_mean[completed_before + 2u] > 0u,
                       "AV1 recovered cleanly on keyframe after failed hidden reference", out);
        }
    }

    /* Destroying visible target cancels output upload deterministically before polling,
     * while keeping a subsequent frame on the same session healthy. */
    {
        unsigned completed_before = av1_async_state.completed_count;
        unsigned pending_before = av1_async_state.pending_on;
        unsigned null_before = av1_async_state.pending_null_off;

        CHECK_GOTO(virgl_video_begin_frame(dec_codec, cancel_buf) == 0, "async AV1 cancel begin", out);
        CHECK_GOTO(virgl_video_decode_bitstream(dec_codec, cancel_buf, &desc10, 1u, &bs10_ptr, &bs10_size) == 0,
                   "async AV1 cancel decode", out);
        CHECK_GOTO(virgl_video_end_frame(dec_codec, cancel_buf) == 0, "async AV1 cancel end", out);
        virgl_video_destroy_buffer(cancel_buf);
        cancel_buf = NULL;
        CHECK_GOTO(av1_async_state.pending_on == pending_before + 1u &&
                   av1_async_state.pending_off == pending_before + 1u &&
                   av1_async_state.completed_count == completed_before,
                   "destroying in-flight AV1 buffer immediately clears its decode_pending without upload", out);
        CHECK_GOTO(virgl_video_begin_frame(dec_codec, dst10) == 0, "async AV1 post-cancel begin", out);
        CHECK_GOTO(virgl_video_decode_bitstream(dec_codec, dst10, &desc10, 1u, &bs10_ptr, &bs10_size) == 0,
                   "async AV1 post-cancel decode", out);
        CHECK_GOTO(virgl_video_end_frame(dec_codec, dst10) == 0, "async AV1 post-cancel end", out);
        virgl_video_decode_finish(async_match_buffer, dst10);
        CHECK_GOTO(av1_async_state.completed_count == completed_before + 1u &&
                   av1_async_state.completed_order[completed_before] == dst10 &&
                   av1_async_state.pending_off == av1_async_state.pending_on &&
                   av1_async_state.pending_null_off == null_before,
                   "subsequent AV1 frame after destroyed target retires cleanly without extra NULL decrement", out);
    }

    CHECK_GOTO(virgl_video_begin_frame(dec_codec, dst8[0]) == 0, "async AV1 hidden cancel begin", out);
    CHECK_GOTO(virgl_video_decode_bitstream(dec_codec, dst8[0], &desc_hidden, 1u, &bs8_ptr, &bs8_size) == 0,
               "async AV1 hidden cancel decode", out);
    CHECK_GOTO(virgl_video_end_frame(dec_codec, dst8[0]) == 0, "async AV1 hidden cancel end", out);
    virgl_video_destroy_codec(dec_codec);
    dec_codec = NULL;
    CHECK_GOTO(av1_async_state.pending_off == av1_async_state.pending_on &&
               av1_async_state.pending_null_off == av1_async_state.pending_null_on,
               "destroying codec with in-flight hidden AV1 job balances decode_pending", out);

    puts("PASS: asynchronous AV1 VideoToolbox decode handles 8-bit/10-bit, film grain, hidden frames, session switches, error recovery, sync fallback, and cancellation");
    ok = true;
out:
    unsetenv("TRYOMARCHY_VIDEO_DECODE_SYNC");
    if (dec_codec)
        virgl_video_destroy_codec(dec_codec);
    for (unsigned i = 0; i < 3u; i++) {
        if (dst8[i])
            virgl_video_destroy_buffer(dst8[i]);
    }
    if (hidden_buf)
        virgl_video_destroy_buffer(hidden_buf);
    if (dst10)
        virgl_video_destroy_buffer(dst10);
    if (fg_buf)
        virgl_video_destroy_buffer(fg_buf);
    if (cancel_buf)
        virgl_video_destroy_buffer(cancel_buf);
    if (vt_inited)
        virgl_video_destroy();
    return ok;
}

static bool test_vrend_video_async_av1_hidden_pending(void)
{
    bool ok = false;
    struct vrend_context ctx = { 0 };
    struct vrend_video_context *vctx = NULL;
    struct vrend_resource y_tex, uv_tex, desc_res, bs_res;
    union virgl_picture_desc desc_hidden;
    struct iovec desc_iov = { .iov_base = &desc_hidden, .iov_len = sizeof(desc_hidden) };
    struct iovec bs_iov = { .iov_base = (void *)av1_keyframe_8bit_bs, .iov_len = sizeof(av1_keyframe_8bit_bs) };
    uint32_t plane_handles[2] = { 70u, 71u };
    uint32_t slice_handle = 73u;
    uint32_t slice_size = (uint32_t)sizeof(av1_keyframe_8bit_bs);

    memset(&y_tex, 0, sizeof(y_tex));
    memset(&uv_tex, 0, sizeof(uv_tex));
    memset(&desc_res, 0, sizeof(desc_res));
    memset(&bs_res, 0, sizeof(bs_res));
    memset(&desc_hidden, 0, sizeof(desc_hidden));
    init_av1_keyframe_desc(&desc_hidden.av1, false, sizeof(av1_keyframe_8bit_bs));
    desc_hidden.av1.picture_parameter.pic_info_fields.frame_type = 2;
    desc_hidden.av1.picture_parameter.pic_info_fields.show_frame = 0;
    desc_hidden.av1.picture_parameter.pic_info_fields.showable_frame = 0;

    install_gl_stubs();
    CHECK_GOTO(vrend_video_init(-1) == 0, "vrend_video_init for hidden AV1 check", out);
    ctx.res_hash = vrend_ctx_resource_init_table();
    CHECK_GOTO(ctx.res_hash != NULL, "init ctx res_hash for hidden AV1 check", out);
    vctx = vrend_video_create_context(&ctx);
    CHECK_GOTO(vctx != NULL, "create vctx for hidden AV1 check", out);

    pipe_reference_init(&y_tex.base.reference, 1);
    y_tex.base.target = PIPE_TEXTURE_2D;
    y_tex.base.width0 = 128u;
    y_tex.base.height0 = 128u;
    y_tex.base.format = PIPE_FORMAT_R8_UNORM;
    y_tex.target = GL_TEXTURE_2D;
    y_tex.gl_id = 701u;
    y_tex.storage_bits = VREND_STORAGE_GL_TEXTURE;

    pipe_reference_init(&uv_tex.base.reference, 1);
    uv_tex.base.target = PIPE_TEXTURE_2D;
    uv_tex.base.width0 = 64u;
    uv_tex.base.height0 = 64u;
    uv_tex.base.format = PIPE_FORMAT_R8G8_UNORM;
    uv_tex.target = GL_TEXTURE_2D;
    uv_tex.gl_id = 702u;
    uv_tex.storage_bits = VREND_STORAGE_GL_TEXTURE;

    desc_res.base.target = PIPE_BUFFER;
    desc_res.base.width0 = sizeof(desc_hidden);
    desc_res.iov = &desc_iov;
    desc_res.num_iovs = 1u;

    bs_res.base.target = PIPE_BUFFER;
    bs_res.base.width0 = slice_size;
    bs_res.iov = &bs_iov;
    bs_res.num_iovs = 1u;

    vrend_ctx_resource_insert(ctx.res_hash, 70u, &y_tex);
    vrend_ctx_resource_insert(ctx.res_hash, 71u, &uv_tex);
    vrend_ctx_resource_insert(ctx.res_hash, 72u, &desc_res);
    vrend_ctx_resource_insert(ctx.res_hash, 73u, &bs_res);

    CHECK_GOTO(vrend_video_create_codec(vctx, 20u,
                                        PIPE_VIDEO_PROFILE_AV1_MAIN,
                                        PIPE_VIDEO_ENTRYPOINT_BITSTREAM,
                                        PIPE_VIDEO_CHROMA_FORMAT_420,
                                        17u, 128u, 128u, 8u, 0u) == 0,
               "create vrend AV1 decode codec", out);
    CHECK_GOTO(vrend_video_create_buffer(vctx, 220u, PIPE_FORMAT_NV12,
                                         128u, 128u, plane_handles, 2u) == 0,
               "create vrend AV1 target buffer", out);

    CHECK_GOTO(vrend_video_begin_frame(vctx, 20u, 220u) == 0, "vrend hidden AV1 begin", out);
    CHECK_GOTO(vrend_video_decode_bitstream(vctx, 20u, 220u, 72u, 1u, &slice_handle, &slice_size) == 0,
               "vrend hidden AV1 decode", out);
    CHECK_GOTO(vrend_video_end_frame(vctx, 20u, 220u) == 0, "vrend hidden AV1 end", out);
    {
        uint64_t seq = vrend_video_decode_seq();
        CHECK_GOTO(vrend_video_has_pending_work() &&
                   vrend_video_pending_total == 1u &&
                   y_tex.video_pending == 0u && uv_tex.video_pending == 0u,
                   "hidden AV1 frame tracks vrend_video_pending_total without marking plane resources", out);
        CHECK_GOTO(vrend_video_decode_wait(seq, 2000u),
                   "hidden AV1 worker completes within timeout", out);
        CHECK_GOTO(vrend_video_has_pending_work() && !vrend_video_decode_done(seq),
                   "vrend_video_has_pending_work stays true until renderer fence poll retires hidden job", out);
        vrend_video_decode_poll();
        CHECK_GOTO(vrend_video_decode_done(seq) &&
                   vrend_video_pending_total == 0u &&
                   !vrend_video_has_pending_work(),
                   "vrend_video_decode_poll retires hidden AV1 job and clears pending state", out);
    }

    puts("PASS: vrend_video polls and retires hidden AV1 async jobs cleanly for guest fences");
    ok = true;
out:
    if (vctx)
        vrend_video_destroy_context(vctx);
    if (ctx.res_hash)
        vrend_ctx_resource_fini_table(ctx.res_hash);
    vrend_video_fini();
    return ok;
}

static bool test_apple_av1_decode(void)
{
    if (!VTIsHardwareDecodeSupported(kCMVideoCodecType_AV1)) {
        puts("SKIP: VTIsHardwareDecodeSupported(AV1) unavailable on this Mac");
        return true;
    }
    return run_apple_av1_decode_case(false, "AV1 Main 8-bit NV12") &&
           run_apple_av1_decode_case(true, "AV1 Main 10-bit P010") &&
           test_apple_av1_async_decode() &&
           test_vrend_video_async_av1_hidden_pending();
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
    ok = ok && test_hevc_inter_rps_reconstruction();
    ok = ok && test_framing_and_untrusted_bounds();
    ok = ok && test_av1_syntax_and_dpb();
#ifndef VT_SYNTAX_TEST_ONLY
    ok = ok && test_caps_and_resource_limits();
#ifdef __APPLE__
    ok = ok && test_vrend_video_resource_validation();
    ok = ok && test_apple_vrend_encode_completed_hardening();
    ok = ok && test_apple_videotoolbox_roundtrip();
    ok = ok && test_apple_av1_decode();
#endif
#endif
    return ok ? 0 : 1;
}
