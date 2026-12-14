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
BUILDER = ROOT / "macos/build-qemu-gpu-runtime.sh"
PREPARER = ROOT / "macos/prepare-qemu-gpu-runtime.sh"
LAUNCHER = ROOT / "macos/run-qemu-gpu.sh"
REGRESSIONS = ROOT / "macos/Tests/virgl/run-regressions.py"
VT_C_TEST = ROOT / "macos/Tests/virgl/test-videotoolbox-video.c"
HELPERS = ROOT / "macos/Sources/OmarchyVMHelper"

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

#endif
"""


def patch_section(patch_text: str, relative_path: str) -> str:
    marker = f"diff --git c/{relative_path} i/{relative_path}\n"
    if marker not in patch_text:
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
        builder = BUILDER.read_text(encoding="utf-8")

        for variable, patch_file, target_dir in (
            ("virgl_video_patch", QEMU_VIDEO_PATCH, "$source_dir"),
            ("virgl_videotoolbox_patch", VIRGL_VT_PATCH, "$virgl_source"),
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
        self.assertEqual(virgl_applied[-2:], ["virgl_core_profile_bit_patch", "virgl_videotoolbox_patch"])

        self.assertIn("-Dvideo=true", builder)
        self.assertNotIn("-Dvideo=false", builder)

        vt_patch_text = VIRGL_VT_PATCH.read_text(encoding="utf-8")
        vt_renderer_section = patch_section(vt_patch_text, "src/vrend/vrend_renderer.c")
        vt_renderer_added = "\n".join(
            line[1:]
            for line in vt_renderer_section.splitlines()
            if line.startswith("+") and not line.startswith("+++")
        )
        self.assertIn("vrend_state.video_available = true;", vt_renderer_added)
        self.assertIn("vrend_state.video_available = false;", vt_renderer_added)

        vt_format_table_section = patch_section(vt_patch_text, "src/gallium/auxiliary/util/u_format_table.py")
        vt_format_table_added = "\n".join(
            line[1:]
            for line in vt_format_table_section.splitlines()
            if line.startswith("+") and not line.startswith("+++")
        )
        self.assertIn("CHROMA_SUBSAMP = ['400', '420', '422', '440', '444']", vt_format_table_added)
        self.assertIn("PIPE_VIDEO_CHROMA_FORMAT_NONE = 0,", vt_format_table_added)

        vt_video_section = patch_section(vt_patch_text, "src/vrend/vrend_video.c")
        vt_video_added = "\n".join(
            line[1:]
            for line in vt_video_section.splitlines()
            if line.startswith("+") and not line.startswith("+++")
        )
        self.assertIn("if (chroma_format > PIPE_VIDEO_CHROMA_FORMAT_444)", vt_video_added)
        self.assertIn("upload_iosurface_uv_to_planar", vt_video_added)
        self.assertIn("read_planar_uv_to_iosurface", vt_video_added)

        vt_backend_text = extract_new_file(vt_patch_text, "src/vrend/virgl_video_vt.c")
        self.assertIn("args->format != PIPE_FORMAT_YV12", vt_backend_text)
        self.assertIn("args->format != PIPE_FORMAT_IYUV", vt_backend_text)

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

        launcher = LAUNCHER.read_text(encoding="utf-8")
        self.assertIn("case ${OMARCHY_QEMU_GPU_VIDEO:-0} in", launcher)
        self.assertIn('0) gpu_video="" ;;', launcher)
        self.assertIn('1) gpu_video=",video=on" ;;', launcher)
        self.assertIn("grep -aFq 'virgl video acceleration' \"$qemu_bin\"", launcher)
        self.assertIn(
            '-device "virtio-gpu-gl-pci,id=omarchy-gpu,max_outputs=$display_count,xres=$gpu_xres,yres=$gpu_yres,romfile=$gpu_video"',
            launcher,
        )

    def test_swift_and_shell_layers_agree_on_preferences_and_environment(self) -> None:
        preferences = (HELPERS / "VideoAccelerationPreferences.swift").read_text(encoding="utf-8")
        self.assertIn("static let defaults = Self(isEnabled: false)", preferences)
        self.assertIn('static let key = "videoAccelerationPreferences"', preferences)
        self.assertIn("static let schemaVersion = 1", preferences)
        self.assertIn('static let environmentKey = "OMARCHY_QEMU_GPU_VIDEO"', preferences)
        self.assertIn('environment[environmentKey] = preferences.isEnabled ? "1" : "0"', preferences)

        settings_file = (HELPERS / "LauncherSettingsFile.swift").read_text(encoding="utf-8")
        self.assertIn("static let schemaVersion = 1", settings_file)
        keys_block = settings_file[
            settings_file.index("static let vmSettingKeys = [") : settings_file.index("]", settings_file.index("static let vmSettingKeys = ["))
        ]
        self.assertIn("VideoAccelerationPreferenceStore.key", keys_block)

        launcher_view = (HELPERS / "LauncherView.swift").read_text(encoding="utf-8")
        self.assertIn('title: "Video Acceleration"', launcher_view)
        self.assertIn('badge: "Beta"', launcher_view)

        run_settings = (HELPERS / "VMRunSettings.swift").read_text(encoding="utf-8")
        overrides_block = run_settings[
            run_settings.index("static let environmentOverrides = [") : run_settings.index("]", run_settings.index("static let environmentOverrides = ["))
        ]
        self.assertIn("VideoAccelerationLaunchConfiguration.environmentKey", overrides_block)
        self.assertIn("VideoAccelerationLaunchConfiguration.make(", run_settings)
        self.assertIn("VideoAccelerationPreferenceStore(storage: settings).save(.defaults)", run_settings)

        qemu_launcher = (HELPERS / "QEMUGPULauncher.swift").read_text(encoding="utf-8")
        reset_block = qemu_launcher[
            qemu_launcher.index("static func sanitizedForReset") : qemu_launcher.index("enum QEMUGPUStorageSpaceEstimate")
        ]
        self.assertIn("VideoAccelerationLaunchConfiguration.environmentKey", reset_block)

        app_controller = (HELPERS / "VMApplicationController.swift").read_text(encoding="utf-8")
        self.assertIn("VideoAccelerationLaunchConfiguration.make(", app_controller)
        self.assertIn("videoAccelerationPreferenceStore.save(.defaults)", app_controller)

    def test_extracted_syntax_and_bounds_pass_live_c_verification(self) -> None:
        patch_text = VIRGL_VT_PATCH.read_text(encoding="utf-8")
        enums_diff = patch_section(patch_text, "src/gallium/include/pipe/p_video_enums.h")
        syntax_h = extract_new_file(patch_text, "src/vrend/virgl_video_vt_syntax.h")
        syntax_c = extract_new_file(patch_text, "src/vrend/virgl_video_vt_syntax.c")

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
                "PASS: Annex-B <-> AVCC converters and untrusted-guest dimension/length validators",
            ):
                self.assertIn(expected, result.stdout)


if __name__ == "__main__":
    unittest.main()
