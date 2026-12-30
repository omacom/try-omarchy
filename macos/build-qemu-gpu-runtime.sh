#!/bin/bash

set -euo pipefail

usage() {
  cat <<'EOF'
Usage: macos/build-qemu-gpu-runtime.sh [--archive-dir DIR]

Build the pinned QEMU/VirGL source stack for macOS 15.0 with Try Omarchy's Cocoa identity,
dynamic-display, immersive-mode, notch, pause-ownership, pinch-zoom, touch-scroll, multi-display, and ISO
keyboard patches, then relocate, sign, validate, and
atomically stage it at:
  macos/.build/qemu-gpu-runtime

The build is Apple-Silicon/HVF-only. It enables Cocoa+VirGL, SLIRP user
networking, SDL duplex audio, and virtio-9p folder sharing. All downloaded source archives and wheels are
immutable and checksum-pinned; scratch sources are removed on every exit.

Set OMARCHY_RUNTIME_BUILD_JOBS to a positive integer to bound compilation.
With --archive-dir, reuse already-downloaded pinned archives from DIR. Every
archive is copied into private scratch space and checksum-verified before use.
EOF
}

# Use the guarded array expansions below: Bash 3.2 treats an empty array as
# unbound under nounset, even when it has been initialized.
ninja_jobs=()
if [[ -n ${OMARCHY_RUNTIME_BUILD_JOBS:-} ]]; then
  [[ $OMARCHY_RUNTIME_BUILD_JOBS =~ ^[1-9][0-9]{0,5}$ ]] || {
    echo 'qemu-source-build: OMARCHY_RUNTIME_BUILD_JOBS must be a positive integer' >&2
    exit 64
  }
  ninja_jobs=(-j "$OMARCHY_RUNTIME_BUILD_JOBS")
fi

archive_cache=
while (($#)); do
  case "$1" in
    --archive-dir)
      (($# >= 2)) || { usage >&2; exit 64; }
      [[ -z $archive_cache ]] || { usage >&2; exit 64; }
      archive_cache=$2
      shift 2
      ;;
    --help)
      usage
      exit 0
      ;;
    *)
      usage >&2
      exit 64
      ;;
  esac
done

native_dir=$(cd "$(dirname "$0")" && pwd -P)
texture_patch="$native_dir/patches/qemu-texture-borrowing-11.1.patch"
gpu_fix_patch="$native_dir/patches/qemu-gpu-spike-resolution-fix.patch"
identity_patch="$native_dir/patches/qemu-cocoa-product-identity.patch"
display_patch="$native_dir/patches/qemu-cocoa-dynamic-display.patch"
immersive_patch="$native_dir/patches/qemu-cocoa-immersive-mode.patch"
full_grab_patch="$native_dir/patches/qemu-cocoa-full-grab-focus.patch"
reenable_patch="$native_dir/patches/qemu-cocoa-full-grab-reenable.patch"
host_keys_patch="$native_dir/patches/qemu-cocoa-host-keys.patch"
media_keys_patch="$native_dir/patches/qemu-cocoa-media-keys.patch"
pause_ownership_patch="$native_dir/patches/qemu-cocoa-pause-ownership.patch"
pinch_patch="$native_dir/patches/qemu-cocoa-pinch-zoom.patch"
precise_scroll_patch="$native_dir/patches/qemu-cocoa-precise-scroll.patch"
touch_scroll_patch="$native_dir/patches/qemu-cocoa-touch-scroll.patch"
iso_swap_patch="$native_dir/patches/qemu-cocoa-iso-section-grave-swap.patch"
injected_text_patch="$native_dir/patches/qemu-cocoa-injected-text.patch"
command_chord_patch="$native_dir/patches/qemu-cocoa-command-chord-hold.patch"
korean_caps_lock_patch="$native_dir/patches/qemu-cocoa-korean-caps-lock.patch"
pointer_mapping_patch="$native_dir/patches/qemu-cocoa-pointer-mapping.patch"
pointer_modifiers_patch="$native_dir/patches/qemu-cocoa-pointer-keeps-modifiers.patch"
audio_device_patch="$native_dir/patches/qemu-sdl-audio-device-selection.patch"
audio_recovery_patch="$native_dir/patches/qemu-hda-full-ring-recovery.patch"
shared_folder_patch="$native_dir/patches/qemu-9p-guest-owner.patch"
virtio_fs_patch="$native_dir/patches/qemu-virtio-fs-local.patch"
memory_reclaim_patch="$native_dir/patches/qemu-hvf-free-page-reclaim.patch"
mapped_sections_patch="$native_dir/patches/qemu-hvf-mapped-sections.patch"
strchrnul_patch="$native_dir/patches/qemu-darwin-strchrnul-compat.patch"
usb_exact_bus_patch="$native_dir/patches/qemu-usb-host-exact-bus.patch"
minimum_guest_size_patch="$native_dir/patches/qemu-cocoa-minimum-guest-size.patch"
no_app_nap_patch="$native_dir/patches/qemu-cocoa-no-app-nap.patch"
notch_patch="$native_dir/patches/qemu-cocoa-notch.patch"
hda_no_catch_up_patch="$native_dir/patches/qemu-hda-no-catch-up.patch"
audio_capture_thread_patch="$native_dir/patches/qemu-sdl-audio-capture-thread.patch"
audio_playback_thread_patch="$native_dir/patches/qemu-sdl-audio-playback-thread.patch"
main_loop_qos_patch="$native_dir/patches/qemu-darwin-main-loop-qos.patch"
blk_iothread_patch="$native_dir/patches/qemu-darwin-blk-iothread.patch"
slirp_patch="$native_dir/patches/libslirp-darwin-icmp-matching.patch"
udp_patch="$native_dir/patches/libslirp-ipv4-udp-translation.patch"
close_patch="$native_dir/patches/libslirp-darwin-async-close.patch"
slirp_fast_tcp_patch="$native_dir/patches/libslirp-fast-tcp.patch"
qemu_slirp_fast_tcp_patch="$native_dir/patches/qemu-slirp-fast-tcp.patch"
fence_poll_patch="$native_dir/patches/qemu-darwin-gpu-fence-poll.patch"
multi_display_patch="$native_dir/patches/qemu-cocoa-multi-display.patch"
guest_layout_patch="$native_dir/patches/qemu-cocoa-guest-layout.patch"
host_shortcuts_patch="$native_dir/patches/qemu-cocoa-host-shortcuts.patch"
release_key_patch="$native_dir/patches/qemu-cocoa-release-key.patch"
virgl_video_patch="$native_dir/patches/qemu-virgl-video.patch"
hvf_blob_subregion_patch="$native_dir/patches/qemu-hvf-virgl-blob-subregion.patch"
virtio_gpu_blob_alignment_patch="$native_dir/patches/qemu-virtio-gpu-blob-alignment.patch"
virtio_gpu_mapping_entries_patch="$native_dir/patches/qemu-virtio-gpu-mapping-entries.patch"
virt_small_high_window_patch="$native_dir/patches/qemu-virt-small-high-window.patch"
side_buttons_patch="$native_dir/patches/qemu-cocoa-side-buttons.patch"
fullscreen_launch_patch="$native_dir/patches/qemu-cocoa-fullscreen-launch.patch"
virgl_native_patch="$native_dir/patches/virgl-native-opengl.patch"
virgl_upload_flush_patch="$native_dir/patches/virgl-ctx0-upload-flush.patch"
virgl_core_profile_bit_patch="$native_dir/patches/virgl-core-profile-bit.patch"
virgl_videotoolbox_patch="$native_dir/patches/virgl-videotoolbox.patch"
virgl_videotoolbox_async_decode_patch="$native_dir/patches/virgl-videotoolbox-async-decode.patch"
virgl_tex_swizzle_writemask_patch="$native_dir/patches/virgl-tex-swizzle-writemask.patch"
virgl_2d_view_array_sampler_patch="$native_dir/patches/virgl-2d-view-array-sampler.patch"
virgl_fast_graphics_patch="$native_dir/patches/virgl-fast-graphics.patch"
virgl_venus_in_process_patch="$native_dir/patches/virgl-darwin-venus-in-process.patch"
virgl_stream_sockets_patch="$native_dir/patches/virgl-darwin-stream-sockets.patch"
virgl_thread_sync_patch="$native_dir/patches/virgl-darwin-thread-sync.patch"
virgl_venus_metal_patch="$native_dir/patches/virgl-darwin-venus-metal.patch"
virgl_vulkan_beside_patch="$native_dir/patches/virgl-darwin-vulkan-beside.patch"
virgl_lost_context_fences_patch="$native_dir/patches/virgl-venus-lost-context-fences.patch"
virgl_set_type_without_egl_patch="$native_dir/patches/virgl-set-type-without-egl.patch"
virgl_venus_guest_safety_patch="$native_dir/patches/virgl-venus-guest-safety.patch"
mesa_kosmickrisp_align_patch="$native_dir/patches/mesa-kosmickrisp-shared-align.patch"
prepare_runtime="$native_dir/prepare-qemu-gpu-runtime.sh"
pinned_bottles="$native_dir/pinned-runtime-bottles.sh"
verify_tar_tree="$native_dir/verify-tar-tree.py"

qemu_commit=c3d48b7d1e89604920e5b81b91140c2ad39a1943
qemu_root="qemu-$qemu_commit"
qemu_archive_name="$qemu_root.tar.gz"
qemu_url="https://gitlab.com/qemu-project/qemu/-/archive/$qemu_commit/$qemu_archive_name"
qemu_sha256=7563781d7dec46f11509801e027f852597235d29ca7afa44a07ed9d8b108b8cd

texture_patch_sha256=b8e107ecd82813854bac7f6bb110722f52937d64b6f98611c4dd02842977fc2f
gpu_fix_patch_sha256=b554e1ef9910d0891d69ee0fe84e479559c057dc28291e36e1524031808fc69f
identity_patch_sha256=85eaafda1d0f71b8cb8348cdc8135b42cd719b6e62847734b0004ca4b511df8d
display_patch_sha256=1ce59350b6b8e6842bc0c9ca34c97f54cb75e85e2d7b35e5b483858654c4d693
immersive_patch_sha256=2462463932f7db0d659f754f7f9c182884564dbcd7d4b8e523f1b57f0bd9fe5b
full_grab_patch_sha256=4da9a9fd3017b2a9abcdacd449ad6907fd1cd415328598f3a35b895b15b0b072
reenable_patch_sha256=e331f329afd45d61b130037119bd4099e0f618b42313f0f712ca40ab251b3de7
host_keys_patch_sha256=c069aeee434ad7e21862fd8ede341b622a5e0235a174c39e095ed5175c5fe921
media_keys_patch_sha256=eb26c8ea01f8a7dcd1508e73a326aa6dcc440afae51e77e38acaf5c04ab2fecf
pause_ownership_patch_sha256=1a5729b36eb3e437395d41883a10c3c652df71d289d5df84d95aebd49c78a8f0
pinch_patch_sha256=618c17eef1c2ab97d48ed82b58d9fa2b727ea3f26a0d30225199ac97985a9f06
precise_scroll_patch_sha256=93d53d93d9764ebc09d9bce51801f0533fedab90f4cee6b4c5675ab4790a29c8
touch_scroll_patch_sha256=e4aa6c3661ee9265724a6236153630ed3870ef5e6f21e5cfe7af3023b6c870e4
iso_swap_patch_sha256=57f33a5fb08fb90a7813b13bb7037a13198e4d7db230085b1faa28b284cf2387
injected_text_patch_sha256=18d64d52f715d0cf1b2b6d1761059371e1859ee61faf3cc4800e2effc1ed4dd1
command_chord_patch_sha256=d2a6cc3827ddac15f5baa063b36ab857b9571221ca1ce4ef25896cae914ff9f6
korean_caps_lock_patch_sha256=8dcab44182560fd075112699182f4daec88636d5fd4797744d7154989351672d
pointer_mapping_patch_sha256=1c6980ae5f57b23214cfce48780ffef12d18404790ab293307b3ca888ed04547
pointer_modifiers_patch_sha256=26da2f6937cd36f79cb2b94ef273009cce95140a1fd825917ac57b98ea13edec
audio_device_patch_sha256=03aca71c26163c337338cc3b2013c35430690fc0e8b66c5ce92a42f59a9b3334
audio_recovery_patch_sha256=d1e93fd303777f424d7b11522fcf44bf726058901e85de3920c33e9083f301ea
shared_folder_patch_sha256=41247692501655393ae3a40f56915472ab29b6e89c5173e33db1f62cca56632f
virtio_fs_patch_sha256=8b3f8c7b3fabc330c545787e9eede8972f43c3d7db24fac39d0f01e95766fdde
memory_reclaim_patch_sha256=5d422130996b99145d017d4429df660a07c757388ef7d52cba389766c18b0acf
mapped_sections_patch_sha256=2991378d565faeaf114bb5948bfa9ad05c39b078e4e1f4c2a674c3283800fab0
fence_poll_patch_sha256=9b80ce5ec8b787274304703bee27aee846e36ffe21bdbdb6beafd061ea83dfd1
virgl_video_patch_sha256=d7682253994826b551cf840f66f7eca67d24feffde71a7379c9b44a1b8327911
hvf_blob_subregion_patch_sha256=653bad60c29d33f7c5fa31ea22fb1f611193426f22d3cf4c59eb3059c3e36dd2
virtio_gpu_blob_alignment_patch_sha256=1356a5c63f9da68d4790ab8dc20cbef35137608af71407e5fed0172d0010c03b
virtio_gpu_mapping_entries_patch_sha256=f25c18452662c96fdeac17e862f7bb1cd4c3324ffd79c11255dc5385ae02d803
virt_small_high_window_patch_sha256=bdb0b61b58ef9546a10a6b38f8a223d820b6c79695a960bf37efc96bbb27d8c0
virgl_native_patch_sha256=692ed73cf88780b4c0e04c56e3cfb21cec761768dea909d755624e07d82fc60c
virgl_upload_flush_patch_sha256=e5de1617bfeeb2e0ea0fa5cc5c4192f34c896c86efc51e0f68cfa14057afcac0
virgl_core_profile_bit_patch_sha256=4a701285eaa7c1139167369bd9574d8cbb9ed477c165ec420d5f431f03dc672d
virgl_videotoolbox_patch_sha256=1bd8c112f066c090c6a99f36ed3db55024969afb1e63028954fc8cf583ab3933
virgl_videotoolbox_async_decode_patch_sha256=c1ac34b861302901261e192604b15894a363bfba09fbad845ee7956e39e4de54
virgl_tex_swizzle_writemask_patch_sha256=61cf6727b69e9ccd59ecbea41542980052e9ac82bb8acfdc4c096d839f232852
virgl_2d_view_array_sampler_patch_sha256=2422b4e93420163df8e8e11047b950bbfae58bdd81a73946aff80fb592ae3984
virgl_fast_graphics_patch_sha256=376a1e2592296e218fc22d81ef5288d4e66279e066a8cafdde8883da3a468715
virgl_venus_in_process_patch_sha256=f4fbc16fecfc7d092112b3a5c53cbfe9fb22ebbc36719acd1e6a2dca361fff05
virgl_stream_sockets_patch_sha256=1a9d153af03d8fd503a72ce9f78ee1b887ba3161038d603a07d67f536a24a92a
virgl_thread_sync_patch_sha256=860e033b583ce4e89ec1ff5e45e928a7903c937fcea4bc67ce7e586b4d0c692a
virgl_venus_metal_patch_sha256=44701d9ad3b85ccb2f92c0dcb12b3afd9867bf42379b3db7d9640b4b5141dff3
virgl_vulkan_beside_patch_sha256=505d6fea29d6bdd5fa80b9284b8a0d37ee2dd1c2a268744b251b5ba6e7cef296
virgl_lost_context_fences_patch_sha256=16768a284c55e86910b9843618349c6a9ca9ca2585a3bc8370e821453485839f
virgl_set_type_without_egl_patch_sha256=4591af72a32bedce1085354c88c2aa5ebcc1a475de775ce600e000bfba32b627
virgl_venus_guest_safety_patch_sha256=a5620ffa7c724a0f8cd20f12f632f3ae34e2178c077f00ad1d9c7bd6e00da0ed
mesa_kosmickrisp_align_patch_sha256=759e0537647320e5ef9ee456e17bc13b6dd1a8e58800d23b23554eea3eab19ba
strchrnul_patch_sha256=ec1048dd0e8ebe53bf7e8a3bca9bf2f5f4336cd607d4cd077437470e9a32094a
usb_exact_bus_patch_sha256=5e39159171295c566d014a1ef2744130f80fa02b742c349fa47373b00ae697ec
minimum_guest_size_patch_sha256=f01e20999bf87821639c93f3489eb093b292c48b107a14ba4fbdad5cbf5840a5
no_app_nap_patch_sha256=af5f7c5c04da1293dcfcd752c60bfd258357bd72427492ea81c834ededa39967
notch_patch_sha256=6b66cd1110dd497db93163ac888d8fbf0cf34d517ea0f1022c99d0629bc3c52f
hda_no_catch_up_patch_sha256=fe6b5e270081feffbc42e7faa9fad206ce170f14f2df69dce7ea8494dee69dba
audio_capture_thread_patch_sha256=1e8c71480829985091a583cba2da7eb4cb5137e21632a5f20811d40c0080d3ce
audio_playback_thread_patch_sha256=66792195f69c517854970688172b7cc87bc6cfb0f4ad13334ec274db12eac473
multi_display_patch_sha256=9cf821bbc00ee9ae94c67e68bd5b6bd50b8448c83e67ca3d1840987e09bb06e5
guest_layout_patch_sha256=db7a452e8c473ddd9885c892acd995dac790bea7af5f826cfa613d88cc5ab295
host_shortcuts_patch_sha256=68d9d68869c2ae5e3e9bef8a171edc11ebe6e108eca87abf67b8045563217e1f
release_key_patch_sha256=d82f09081a86a4cc653db64bc50be5554576b92c77ff22bccae5b95e1498b16d
side_buttons_patch_sha256=fe80fd783c7a283895944a822828bb6cd570d3c2015d724eee032f4e728f025e
fullscreen_launch_patch_sha256=22d30d47bca5d3dddf5c08ae084dfe552f390b70d90d9f65221e27ee84c9e4b2
main_loop_qos_patch_sha256=a8e7dbdf602b9451123fe55a6a714c816dbcc5c94811d85dbbaedda473647e49
blk_iothread_patch_sha256=cc95b3db627f0b975a19a844a2446e962e8e0f037c3c7c3e27d165020068609d
udp_patch_sha256=0a9fc08ad2da35009ba2ff5447b00dadf02f18b17941509c6b2b96e73acda4bc
slirp_patch_sha256=6f950af012259578bbabef29531cfded3e2426314519509e6902e24531289a0e
close_patch_sha256=f9e456afb54f50dbc5dafe5d5215b4e5848b8fab70eacab1e1931f7de39951b1
slirp_fast_tcp_patch_sha256=cff72ba7fd492f554f348c4e5ea425d7decd32950993e9773680e86929d4a694
qemu_slirp_fast_tcp_patch_sha256=667b4a094fc4ba7b8be97ad832f73acac71273adf9d3a21a9cb4322ced6789ab
# Pin the commit behind v4.9.7 so a moved tag cannot change the source archive.
slirp_commit=ce12dcddf710a71dc0de6450ec95edbadf8e9f66
slirp_source_root="libslirp-$slirp_commit"
slirp_archive_name="$slirp_source_root.tar.gz"
slirp_url="https://gitlab.com/qemu-project/libslirp/-/archive/$slirp_commit/$slirp_archive_name"
slirp_sha256=8980b037e16d9964b87945298568d4266bf6b8b7ea5a6eb28ce1b09112a38056
meson_root=meson-1.9.0
meson_archive_name="$meson_root.tar.gz"
meson_url="https://github.com/mesonbuild/meson/releases/download/1.9.0/$meson_archive_name"
meson_sha256=cd27277649b5ed50d19875031de516e270b22e890d9db65ed9af57d18ebc498d
macos_deployment_target=15.0

keycodemap_commit=f5772a62ec52591ff6870b7e8ef32482371f22c6
keycodemap_root="keycodemapdb-$keycodemap_commit"
keycodemap_archive_name="$keycodemap_root.tar.gz"
keycodemap_url="https://gitlab.com/qemu-project/keycodemapdb/-/archive/$keycodemap_commit/$keycodemap_archive_name"
keycodemap_sha256=d014b53382dbb17b8196ad12f50de7f20d0ef1b9f7d54b0be51a6cbb14209195

dtc_commit=b6910bec11614980a21e46fbccc35934b671bd81
dtc_root="dtc-$dtc_commit"
dtc_archive_name="$dtc_root.tar.gz"
dtc_url="https://git.kernel.org/pub/scm/utils/dtc/dtc.git/snapshot/$dtc_archive_name"
dtc_sha256=e115f987eec23a1ba25150a46ced1675de3716072d3b4905afb3a9cda0f007c7

ninja_version=1.13.0
ninja_archive_name=ninja-1.13.0-py3-none-macosx_10_9_universal2.whl
ninja_url="https://files.pythonhosted.org/packages/3c/74/d02409ed2aa865e051b7edda22ad416a39d81a84980f544f8de717cab133/$ninja_archive_name"
ninja_sha256=fa2a8bfc62e31b08f83127d1613d10821775a0eb334197154c4d6067b7068ff1

virgl_version=1.0.42
setuptools_archive_name=setuptools-84.0.0-py3-none-any.whl
setuptools_url="https://files.pythonhosted.org/packages/95/9c/c510029fc6ef33a6275cd2c5d3cecd6613dfd6aa401d57c54f1c18852ccf/$setuptools_archive_name"
setuptools_sha256=51a52592b3b99e102b609654876bd65f19f999935166d1352678931132b0c670

# wheel 0.48 resolves `packaging` at install time and mkvenv runs offline, so
# the vendored set must carry it; no Mac ships it with the system Python.
packaging_archive_name=packaging-26.3-py3-none-any.whl
packaging_url="https://files.pythonhosted.org/packages/63/34/ba1c580383c9eada3711951fef0795c80b829a078d72188184bcab9dd527/$packaging_archive_name"
packaging_sha256=d7193f7c8e4e93f444fde0262bf90af30e16fa0ad0ad44cb553c87339b23cd1c

wheel_archive_name=wheel-0.48.0-py3-none-any.whl
wheel_url="https://files.pythonhosted.org/packages/2e/29/69cfbb602cd91690c55d38ba9fe53e6a7e76a6fa647bf38f19c138d25449/$wheel_archive_name"
wheel_sha256=3217dcc807155e45db462d7ef2431f5ddda0d7273b700d05a67b271ceb1287ab

pip_archive_name=pip-26.2.1-py3-none-any.whl
pip_url="https://files.pythonhosted.org/packages/f3/6e/1736e5b4ae2b778ef2f81c47d797de9f891d4d8acb047a24ca37a60294dd/$pip_archive_name"
pip_sha256=71138adf1f4ca900cdb7d289c21b7494329f2332b6d85f0e1c42108c0384ed3e

# Build the same renderer and patches as the 1.0.42 bottle, targeting 15.0.
# The published bottle targets Tahoe; lowering only QEMU's target is insufficient.
# Pin the commit behind 1.3.0 and verify the canonical source tree SHA-256 so
# GitLab archive re-packing (prefix or compression changes) cannot break builds.
virgl_commit=ca50e008863837e094747a69974dde3ae148aeaa
virgl_source_root="virglrenderer-$virgl_commit"
virgl_archive_name="$virgl_source_root.tar.gz"
virgl_url="https://gitlab.freedesktop.org/virgl/virglrenderer/-/archive/$virgl_commit/$virgl_archive_name"
virgl_tree_sha256=0e362edfbd98dde028966cd637979b12f59a69d7b722cc8edd9e2c72e07436fc
# The tap's v1.0.42 tag moves when its CI changes, so pin the commit.
virgl_tap_commit=e7daef144d249a38d6206153e6146539f893eae2
virgl_tap_root="homebrew-virglrenderer-$virgl_tap_commit"
virgl_tap_archive_name="$virgl_tap_root.tar.gz"
virgl_tap_url="https://codeload.github.com/startergo/homebrew-virglrenderer/tar.gz/$virgl_tap_commit"
virgl_tap_sha256=6954b95a223b31dad4a08583f2d0d17c5e8daa87ff3be43ba84aee6c359d8ea2
pyyaml_root=pyyaml-6.0.3
pyyaml_archive_name="$pyyaml_root.tar.gz"
pyyaml_url="https://files.pythonhosted.org/packages/05/8e/961c0007c59b8dd7729d542c61a4d537767a59645b82a0b521206e1e25c2/$pyyaml_archive_name"
pyyaml_sha256=d76623373421df22fb4cf8817020cbb7ef15c725b9d5e45f17e189bfc384190f

angle_version=1.0.16
angle_archive_name=angle-1.0.16.arm64_sequoia.bottle.tar.gz
angle_url="https://github.com/startergo/homebrew-angle/releases/download/v1.0.16/$angle_archive_name"
angle_sha256=29fe2175b157a65f12879f9a12b5c8f94d0a76fafdf41ff009a2fdb4e9df525c

epoxy_version=1.0.5
epoxy_archive_name=libepoxy-1.0.5.arm64_sequoia.bottle.tar.gz
epoxy_url="https://github.com/startergo/homebrew-libepoxy/releases/download/v1.0.5/$epoxy_archive_name"
epoxy_sha256=109384a1d37edf207a9b9f3d8950710c00767635b3c7ff295e3af83611876ef2

# Mesa 26.3.2 KosmicKrisp Vulkan driver (Metal 4, built when SDK >= 26).
mesa_version=26.3.2
mesa_root="mesa-$mesa_version"
mesa_archive_name="$mesa_root.tar.xz"
mesa_url="https://archive.mesa3d.org/$mesa_archive_name"
mesa_sha256=a517285df253e605b5f5cb3ed600c2b2d44540e32ce46aa118d244bec89b103d
mako_archive_name=mako-1.4.3-py3-none-any.whl
mako_url="https://files.pythonhosted.org/packages/6d/a0/053d6af3e8f871e0073b4a36732d9e65be77a72e5434c31b94f6af78a6bb/$mako_archive_name"
mako_sha256=723296007c870bfd6b3f0c3230dba7198096e5269297ebf5e4eff9e7ffa39d4f
markupsafe_root=markupsafe-3.0.4
markupsafe_archive_name="$markupsafe_root.tar.gz"
markupsafe_url="https://files.pythonhosted.org/packages/38/9b/e422a865e1d5d57d0e509b4e0bf1c1a70a7f6382c29a5aa428df994c8bc8/$markupsafe_archive_name"
markupsafe_sha256=2e9ad7dd851bf45fab9f75cbff4cb493fee9979e8d8c7c9c3ee119022518edd6
kosmickrisp_deployment_target=26.0

die() {
  echo "qemu-source-build: $*" >&2
  exit 1
}

log() {
  echo "[qemu-source-build] $*"
}

[[ -f $pinned_bottles && ! -L $pinned_bottles ]] || {
  echo "qemu-source-build: missing pinned bottle manifest: $pinned_bottles" >&2
  exit 1
}
# shellcheck source=macos/pinned-runtime-bottles.sh
source "$pinned_bottles"

for tool in awk bash chmod codesign curl ditto file grep install install_name_tool mkdir mktemp otool patch \
  pkg-config python3 rm sed shasum sw_vers tar uname xcrun; do
  command -v "$tool" >/dev/null 2>&1 || die "required tool is unavailable: $tool"
done

[[ $(uname -s) == Darwin ]] || die "this source build requires macOS"
[[ $(uname -m) == arm64 ]] || die "this source build requires Apple Silicon (arm64)"
macos_major=$(sw_vers -productVersion | awk -F. '{ print $1 }')
[[ $macos_major =~ ^[0-9]+$ ]] || die "could not determine the macOS version"
((macos_major >= 15)) || die "the pinned GPU bottles require macOS 15 or newer"
sdk_version=$(xcrun --sdk macosx --show-sdk-version) || die "could not determine the macOS SDK version"
sdk_major=${sdk_version%%.*}
[[ $sdk_major =~ ^[0-9]+$ ]] || die "could not parse macOS SDK version: $sdk_version"
build_kosmickrisp=0
if ((sdk_major >= 26)); then
  build_kosmickrisp=1
fi
[[ -f $identity_patch && ! -L $identity_patch ]] || \
  die "missing Cocoa product-identity patch: $identity_patch"
[[ -f $display_patch && ! -L $display_patch ]] || \
  die "missing dynamic-display patch: $display_patch"
[[ -f $immersive_patch && ! -L $immersive_patch ]] || \
  die "missing immersive-mode patch: $immersive_patch"
[[ -f $full_grab_patch && ! -L $full_grab_patch ]] || \
  die "missing Cocoa full-grab patch: $full_grab_patch"
[[ -f $reenable_patch && ! -L $reenable_patch ]] || \
  die "missing Cocoa full-grab re-enable patch: $reenable_patch"
[[ -f $host_keys_patch && ! -L $host_keys_patch ]] || \
  die "missing Cocoa host-keys patch: $host_keys_patch"
[[ -f $media_keys_patch && ! -L $media_keys_patch ]] || \
  die "missing Cocoa media-keys patch: $media_keys_patch"
[[ -f $pause_ownership_patch && ! -L $pause_ownership_patch ]] || \
  die "missing Cocoa pause-ownership patch: $pause_ownership_patch"
[[ -f $pinch_patch && ! -L $pinch_patch ]] || \
  die "missing Cocoa pinch-zoom patch: $pinch_patch"
[[ -f $precise_scroll_patch && ! -L $precise_scroll_patch ]] || \
  die "missing Cocoa precise-scroll patch: $precise_scroll_patch"
[[ -f $touch_scroll_patch && ! -L $touch_scroll_patch ]] || \
  die "missing Cocoa touch-scroll patch: $touch_scroll_patch"
[[ -f $iso_swap_patch && ! -L $iso_swap_patch ]] || \
  die "missing Cocoa ISO Section/Grave swap patch: $iso_swap_patch"
[[ -f $korean_caps_lock_patch && ! -L $korean_caps_lock_patch ]] || \
  die "missing Cocoa Korean Caps Lock patch: $korean_caps_lock_patch"
[[ -f $pointer_mapping_patch && ! -L $pointer_mapping_patch ]] || \
  die "missing Cocoa pointer-mapping patch: $pointer_mapping_patch"
[[ -f $pointer_modifiers_patch && ! -L $pointer_modifiers_patch ]] || \
  die "missing Cocoa pointer modifier patch: $pointer_modifiers_patch"
[[ -f $audio_device_patch && ! -L $audio_device_patch ]] || \
  die "missing SDL audio-device patch: $audio_device_patch"
[[ -f $texture_patch && ! -L $texture_patch ]] || \
  die "missing texture-borrowing patch: $texture_patch"
[[ -f $shared_folder_patch && ! -L $shared_folder_patch ]] || \
  die "missing 9p shared-folder patch: $shared_folder_patch"
[[ -f $virtio_fs_patch && ! -L $virtio_fs_patch ]] || \
  die "missing virtio-fs shared-folder patch: $virtio_fs_patch"
[[ -f $memory_reclaim_patch && ! -L $memory_reclaim_patch ]] || \
  die "missing HVF free-page reclaim patch: $memory_reclaim_patch"
[[ -f $mapped_sections_patch && ! -L $mapped_sections_patch ]] || \
  die "missing HVF mapped-sections patch: $mapped_sections_patch"
[[ -f $strchrnul_patch && ! -L $strchrnul_patch ]] || \
  die "missing Darwin strchrnul compatibility patch: $strchrnul_patch"
[[ -f $usb_exact_bus_patch && ! -L $usb_exact_bus_patch ]] || \
  die "missing USB exact-bus patch: $usb_exact_bus_patch"
[[ -f $minimum_guest_size_patch && ! -L $minimum_guest_size_patch ]] || \
  die "missing Cocoa minimum guest size patch: $minimum_guest_size_patch"
[[ -f $no_app_nap_patch && ! -L $no_app_nap_patch ]] || \
  die "missing Cocoa App Nap patch: $no_app_nap_patch"
[[ -f $notch_patch && ! -L $notch_patch ]] || \
  die "missing Cocoa notch patch: $notch_patch"
[[ -f $hda_no_catch_up_patch && ! -L $hda_no_catch_up_patch ]] || \
  die "missing HDA no-catch-up pacing patch: $hda_no_catch_up_patch"
[[ -f $audio_capture_thread_patch && ! -L $audio_capture_thread_patch ]] || \
  die "missing SDL audio capture-thread patch: $audio_capture_thread_patch"
[[ -f $audio_playback_thread_patch && ! -L $audio_playback_thread_patch ]] || \
  die "missing SDL audio playback-thread patch: $audio_playback_thread_patch"
[[ -f $main_loop_qos_patch && ! -L $main_loop_qos_patch ]] || \
  die "missing Darwin main-loop QoS patch: $main_loop_qos_patch"
[[ -f $blk_iothread_patch && ! -L $blk_iothread_patch ]] || \
  die "missing Darwin block IOThread patch: $blk_iothread_patch"
[[ -f $multi_display_patch && ! -L $multi_display_patch ]] || \
  die "missing Cocoa multi-display patch: $multi_display_patch"
[[ -f $guest_layout_patch && ! -L $guest_layout_patch ]] || \
  die "missing Cocoa guest-layout patch: $guest_layout_patch"
[[ -f $host_shortcuts_patch && ! -L $host_shortcuts_patch ]] || \
  die "missing Cocoa host-shortcuts patch: $host_shortcuts_patch"
[[ -f $release_key_patch && ! -L $release_key_patch ]] || \
  die "missing Cocoa release-key patch: $release_key_patch"
[[ -f $virgl_video_patch && ! -L $virgl_video_patch ]] || \
  die "missing VirGL video acceleration patch: $virgl_video_patch"
[[ -f $hvf_blob_subregion_patch && ! -L $hvf_blob_subregion_patch ]] || \
  die "missing HVF VirGL blob subregion patch: $hvf_blob_subregion_patch"
[[ -f $virtio_gpu_blob_alignment_patch && ! -L $virtio_gpu_blob_alignment_patch ]] || \
  die "missing virtio-gpu blob alignment patch: $virtio_gpu_blob_alignment_patch"
[[ -f $virtio_gpu_mapping_entries_patch && ! -L $virtio_gpu_mapping_entries_patch ]] || \
  die "missing virtio-gpu mapping entries patch: $virtio_gpu_mapping_entries_patch"
[[ -f $virt_small_high_window_patch && ! -L $virt_small_high_window_patch ]] || \
  die "missing ARM virt small high-window patch: $virt_small_high_window_patch"
[[ -f $virgl_videotoolbox_patch && ! -L $virgl_videotoolbox_patch ]] || \
  die "missing VideoToolbox video acceleration patch: $virgl_videotoolbox_patch"
[[ -f $virgl_videotoolbox_async_decode_patch && ! -L $virgl_videotoolbox_async_decode_patch ]] || \
  die "missing VideoToolbox async decode patch: $virgl_videotoolbox_async_decode_patch"
[[ -f $virgl_tex_swizzle_writemask_patch && ! -L $virgl_tex_swizzle_writemask_patch ]] || \
  die "missing TEX swizzle writemask patch: $virgl_tex_swizzle_writemask_patch"
[[ -f $virgl_2d_view_array_sampler_patch && ! -L $virgl_2d_view_array_sampler_patch ]] || \
  die "missing 2D view array sampler patch: $virgl_2d_view_array_sampler_patch"
[[ -f $virgl_fast_graphics_patch && ! -L $virgl_fast_graphics_patch ]] || \
  die "missing VirGL fast-graphics patch: $virgl_fast_graphics_patch"
[[ -f $virgl_venus_in_process_patch && ! -L $virgl_venus_in_process_patch ]] || \
  die "missing VirGL Darwin Venus in-process patch: $virgl_venus_in_process_patch"
[[ -f $virgl_stream_sockets_patch && ! -L $virgl_stream_sockets_patch ]] || \
  die "missing VirGL Darwin stream-sockets patch: $virgl_stream_sockets_patch"
[[ -f $virgl_thread_sync_patch && ! -L $virgl_thread_sync_patch ]] || \
  die "missing VirGL Darwin thread-sync patch: $virgl_thread_sync_patch"
[[ -f $virgl_venus_metal_patch && ! -L $virgl_venus_metal_patch ]] || \
  die "missing VirGL Darwin Venus Metal patch: $virgl_venus_metal_patch"
[[ -f $virgl_vulkan_beside_patch && ! -L $virgl_vulkan_beside_patch ]] || \
  die "missing VirGL Darwin Vulkan loader patch: $virgl_vulkan_beside_patch"
[[ -f $virgl_lost_context_fences_patch && ! -L $virgl_lost_context_fences_patch ]] || \
  die "missing VirGL Venus lost-context fence patch: $virgl_lost_context_fences_patch"
[[ -f $virgl_set_type_without_egl_patch && ! -L $virgl_set_type_without_egl_patch ]] || \
  die "missing VirGL set-type without EGL patch: $virgl_set_type_without_egl_patch"
[[ -f $virgl_venus_guest_safety_patch && ! -L $virgl_venus_guest_safety_patch ]] || \
  die "missing VirGL Venus guest safety patch: $virgl_venus_guest_safety_patch"
[[ -f $mesa_kosmickrisp_align_patch && ! -L $mesa_kosmickrisp_align_patch ]] || \
  die "missing Mesa KosmicKrisp shared-memory alignment patch: $mesa_kosmickrisp_align_patch"
[[ -f $side_buttons_patch && ! -L $side_buttons_patch ]] || \
  die "missing Cocoa side-buttons patch: $side_buttons_patch"
[[ -f $fullscreen_launch_patch && ! -L $fullscreen_launch_patch ]] || \
  die "missing Cocoa full-screen launch patch: $fullscreen_launch_patch"
[[ -f $slirp_fast_tcp_patch && ! -L $slirp_fast_tcp_patch ]] || \
  die "missing libslirp fast-TCP patch: $slirp_fast_tcp_patch"
[[ -f $qemu_slirp_fast_tcp_patch && ! -L $qemu_slirp_fast_tcp_patch ]] || \
  die "missing QEMU slirp fast-TCP patch: $qemu_slirp_fast_tcp_patch"
[[ -x $prepare_runtime && ! -L $prepare_runtime ]] || \
  die "missing runtime preparation script: $prepare_runtime"
[[ -f $verify_tar_tree && ! -L $verify_tar_tree ]] || \
  die "missing archive tree verifier: $verify_tar_tree"
if [[ -n $archive_cache ]]; then
  [[ $archive_cache == /* ]] || die "--archive-dir must be an absolute path"
  [[ -d $archive_cache && ! -L $archive_cache ]] || \
    die "--archive-dir must name a regular directory: $archive_cache"
fi

work_dir=
remove_work_dir() {
  local path=$1
  [[ -n $path && ( -e $path || -L $path ) ]] || return 0
  [[ $path == /private/tmp/omarchy-qemu-source-build.* ]] || \
    die "refusing to remove unexpected scratch path: $path"
  rm -rf -- "$path"
}

cleanup() {
  local exit_status=$?
  trap - EXIT HUP INT TERM
  [[ -z $work_dir ]] || remove_work_dir "$work_dir" || true
  exit "$exit_status"
}

trap cleanup EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

work_dir=$(mktemp -d /private/tmp/omarchy-qemu-source-build.XXXXXX)
archive_dir="$work_dir/archives"
listing_dir="$work_dir/listings"
source_parent="$work_dir/source"
dependency_root="$work_dir/dependencies"
tool_root="$work_dir/tools"
mkdir -p "$archive_dir" "$listing_dir" "$source_parent" "$dependency_root" "$tool_root"

download_and_verify() {
  local label=$1
  local url=$2
  local expected_sha=$3
  local output=$4
  local actual_sha

  if pinned_download_from_cache "$expected_sha" "$output"; then
    log "Using the downloaded $label"
    return
  fi
  log "Downloading $label"
  curl --fail --location --silent --show-error \
    --proto '=https' --tlsv1.2 --retry 3 --retry-all-errors --connect-timeout 20 \
    --output "$output" "$url"
  actual_sha=$(shasum -a 256 "$output" | awk '{ print $1 }')
  [[ $actual_sha == "$expected_sha" ]] || \
    die "$label checksum mismatch: expected $expected_sha, got $actual_sha"
  pinned_download_to_cache "$output"
}

obtain_and_verify() {
  local label=$1
  local url=$2
  local expected_sha=$3
  local output=$4
  local cached
  local actual_sha

  if [[ -z $archive_cache ]]; then
    download_and_verify "$label" "$url" "$expected_sha" "$output"
    return
  fi

  cached="$archive_cache/${output##*/}"
  [[ -f $cached && ! -L $cached ]] || \
    die "archive cache is missing a regular ${output##*/}"
  actual_sha=$(shasum -a 256 "$cached" | awk '{ print $1 }')
  [[ $actual_sha == "$expected_sha" ]] || \
    die "$label cache checksum mismatch: expected $expected_sha, got $actual_sha"
  log "Using cached $label"
  install -m 0644 "$cached" "$output"
}

obtain_and_verify_tree() {
  local label=$1
  local url=$2
  local expected_tree_sha=$3
  local output=$4
  local cached

  if [[ -n $archive_cache ]]; then
    cached="$archive_cache/${output##*/}"
    [[ -f $cached && ! -L $cached ]] || \
      die "archive cache is missing a regular ${output##*/}"
    python3 "$verify_tar_tree" "$cached" "$expected_tree_sha" || \
      die "$label cache tree verification failed"
    log "Using cached $label"
    install -m 0644 "$cached" "$output"
    return
  fi

  if [[ -n ${OMARCHY_DOWNLOAD_CACHE:-} ]]; then
    cached="$OMARCHY_DOWNLOAD_CACHE/${output##*/}"
    if [[ -f $cached && ! -L $cached ]] && \
      python3 "$verify_tar_tree" "$cached" "$expected_tree_sha" >/dev/null 2>&1; then
      log "Using the downloaded $label"
      install -m 0644 "$cached" "$output"
      return
    fi
  fi

  log "Downloading $label"
  curl --fail --location --silent --show-error \
    --proto '=https' --tlsv1.2 --retry 3 --retry-all-errors --connect-timeout 20 \
    --output "$output" "$url"
  python3 "$verify_tar_tree" "$output" "$expected_tree_sha" || \
    die "$label tree verification failed"
  pinned_download_to_cache "$output"
}

verify_file_sha() {
  local label=$1
  local path=$2
  local expected=$3
  local actual

  actual=$(shasum -a 256 "$path" | awk '{ print $1 }') || \
    die "could not hash $label"
  [[ $actual == "$expected" ]] || \
    die "$label checksum mismatch: expected $expected, got $actual"
}

validate_tar_root() {
  local label=$1
  local archive=$2
  local expected_root=$3
  local listing=$4
  local tar_flag=-tzf
  local member

  if [[ $archive == *.tar.xz ]]; then
    tar_flag=-tJf
  fi
  tar "$tar_flag" "$archive" >"$listing" || die "$label is not a readable tar archive"
  [[ -s $listing ]] || die "$label archive is empty"
  while IFS= read -r member; do
    member=${member#./}
    case "$member" in
      ""|/*|..|../*|*/..|*/../*) die "$label contains an unsafe path: $member" ;;
    esac
    case "$member" in
      "$expected_root"|"$expected_root/"|"$expected_root/"*) ;;
      *) die "$label contains a path outside $expected_root: $member" ;;
    esac
  done <"$listing"
}

slirp_archive="$archive_dir/$slirp_archive_name"
meson_archive="$archive_dir/$meson_archive_name"
qemu_archive="$archive_dir/$qemu_archive_name"
keycodemap_archive="$archive_dir/$keycodemap_archive_name"
dtc_archive="$archive_dir/$dtc_archive_name"
ninja_archive="$archive_dir/$ninja_archive_name"
virgl_archive="$archive_dir/$virgl_archive_name"
virgl_tap_archive="$archive_dir/$virgl_tap_archive_name"
pyyaml_archive="$archive_dir/$pyyaml_archive_name"
angle_archive="$archive_dir/$angle_archive_name"
epoxy_archive="$archive_dir/$epoxy_archive_name"
setuptools_archive="$archive_dir/$setuptools_archive_name"
wheel_archive="$archive_dir/$wheel_archive_name"
packaging_archive="$archive_dir/$packaging_archive_name"
pip_archive="$archive_dir/$pip_archive_name"

obtain_and_verify "libslirp source" "$slirp_url" "$slirp_sha256" "$slirp_archive"
obtain_and_verify "Meson" "$meson_url" "$meson_sha256" "$meson_archive"
obtain_and_verify "QEMU $qemu_commit" "$qemu_url" "$qemu_sha256" "$qemu_archive"
obtain_and_verify "keycodemapdb $keycodemap_commit" "$keycodemap_url" "$keycodemap_sha256" "$keycodemap_archive"
obtain_and_verify "dtc $dtc_commit" "$dtc_url" "$dtc_sha256" "$dtc_archive"
obtain_and_verify "Ninja $ninja_version" "$ninja_url" "$ninja_sha256" "$ninja_archive"
obtain_and_verify_tree "virglrenderer source" "$virgl_url" "$virgl_tree_sha256" "$virgl_archive"
obtain_and_verify "virglrenderer patches and regression tests" "$virgl_tap_url" "$virgl_tap_sha256" "$virgl_tap_archive"
obtain_and_verify "PyYAML source" "$pyyaml_url" "$pyyaml_sha256" "$pyyaml_archive"
obtain_and_verify "ANGLE $angle_version" "$angle_url" "$angle_sha256" "$angle_archive"
obtain_and_verify "libepoxy $epoxy_version" "$epoxy_url" "$epoxy_sha256" "$epoxy_archive"
while IFS=$'\t' read -r formula version archive_name archive_root archive_sha; do
  pinned_bottle_obtain \
    "$formula" "$formula $version" "$archive_sha" \
    "$archive_dir/$archive_name" "$archive_cache"
  pinned_bottle_validate_archive \
    "$formula $version" "$archive_dir/$archive_name" "$archive_root"
done < <(pinned_core_bottle_manifest)

obtain_and_verify "setuptools" "$setuptools_url" "$setuptools_sha256" "$setuptools_archive"
obtain_and_verify "wheel" "$wheel_url" "$wheel_sha256" "$wheel_archive"
obtain_and_verify "packaging" "$packaging_url" "$packaging_sha256" "$packaging_archive"
obtain_and_verify "pip" "$pip_url" "$pip_sha256" "$pip_archive"

validate_tar_root "QEMU $qemu_commit" "$qemu_archive" "$qemu_root" "$listing_dir/qemu.txt"
validate_tar_root "keycodemapdb" "$keycodemap_archive" "$keycodemap_root" "$listing_dir/keycodemapdb.txt"
validate_tar_root "dtc" "$dtc_archive" "$dtc_root" "$listing_dir/dtc.txt"
validate_tar_root "virglrenderer patches" "$virgl_tap_archive" "$virgl_tap_root" "$listing_dir/virgl-tap.txt"
validate_tar_root "PyYAML" "$pyyaml_archive" "$pyyaml_root" "$listing_dir/pyyaml.txt"
validate_tar_root "ANGLE" "$angle_archive" "angle/$angle_version" "$listing_dir/angle.txt"
validate_tar_root "libepoxy" "$epoxy_archive" "libepoxy/$epoxy_version" "$listing_dir/libepoxy.txt"

validate_tar_root "libslirp source" "$slirp_archive" "$slirp_source_root" "$listing_dir/slirp.txt"
validate_tar_root "Meson" "$meson_archive" "$meson_root" "$listing_dir/meson.txt"
tar -xzf "$slirp_archive" -C "$source_parent"
tar -xzf "$meson_archive" -C "$tool_root"
verify_file_sha "Darwin ICMP reply matching patch" "$slirp_patch" "$slirp_patch_sha256"
patch -d "$source_parent/$slirp_source_root" -p1 -f -i "$slirp_patch"
verify_file_sha "IPv4 UDP reply translation patch" "$udp_patch" "$udp_patch_sha256"
patch -d "$source_parent/$slirp_source_root" -p1 -f -i "$udp_patch"
verify_file_sha "Darwin asynchronous TCP close patch" "$close_patch" "$close_patch_sha256"
patch -d "$source_parent/$slirp_source_root" -p1 -f -i "$close_patch"
verify_file_sha "libslirp fast-TCP offload patch" "$slirp_fast_tcp_patch" "$slirp_fast_tcp_patch_sha256"
patch -d "$source_parent/$slirp_source_root" -p1 -f -i "$slirp_fast_tcp_patch"
tar -xzf "$qemu_archive" -C "$source_parent"
mkdir -p "$source_parent/$virgl_source_root"
tar -xf "$virgl_archive" -C "$source_parent/$virgl_source_root" --strip-components=1
tar -xzf "$virgl_tap_archive" -C "$source_parent"
tar -xzf "$pyyaml_archive" -C "$tool_root"
# Use the pinned pure-Python YAML implementation for generated Gallium tables.
export PYTHONPATH="$tool_root/$pyyaml_root/lib"
export PYTHONNOUSERSITE=1
tar -xzf "$angle_archive" -C "$dependency_root"
tar -xzf "$epoxy_archive" -C "$dependency_root"
while IFS=$'\t' read -r formula version archive_name archive_root archive_sha; do
  tar -xzf "$archive_dir/$archive_name" -C "$dependency_root"
done < <(pinned_core_bottle_manifest)

source_dir="$source_parent/$qemu_root"
[[ -f $source_dir/configure && -f $source_dir/ui/cocoa.m ]] || \
  die "QEMU source archive is incomplete"

install -m 0644 "$setuptools_archive" "$wheel_archive" "$pip_archive" \
  "$packaging_archive" "$source_dir/python/wheels/"

mkdir -p "$source_dir/subprojects/keycodemapdb" "$source_dir/subprojects/dtc"
tar -xzf "$keycodemap_archive" -C "$source_dir/subprojects/keycodemapdb" --strip-components=1
tar -xzf "$dtc_archive" -C "$source_dir/subprojects/dtc" --strip-components=1

verify_file_sha "Try Omarchy texture-borrowing patch" "$texture_patch" "$texture_patch_sha256"
verify_file_sha "Try Omarchy GPU-resolution patch" "$gpu_fix_patch" "$gpu_fix_patch_sha256"
verify_file_sha "Try Omarchy Cocoa product-identity patch" \
  "$identity_patch" "$identity_patch_sha256"
verify_file_sha "Try Omarchy dynamic-display patch" "$display_patch" "$display_patch_sha256"
verify_file_sha "Try Omarchy Cocoa immersive-mode patch" \
  "$immersive_patch" "$immersive_patch_sha256"
verify_file_sha "Try Omarchy Cocoa full-grab patch" \
  "$full_grab_patch" "$full_grab_patch_sha256"
verify_file_sha "Try Omarchy Cocoa full-grab re-enable patch" \
  "$reenable_patch" "$reenable_patch_sha256"
verify_file_sha "Try Omarchy Cocoa host-keys patch" \
  "$host_keys_patch" "$host_keys_patch_sha256"
verify_file_sha "Try Omarchy Cocoa media-keys patch" \
  "$media_keys_patch" "$media_keys_patch_sha256"
verify_file_sha "Try Omarchy Cocoa pause-ownership patch" \
  "$pause_ownership_patch" "$pause_ownership_patch_sha256"
verify_file_sha "Try Omarchy Cocoa pinch-zoom patch" \
  "$pinch_patch" "$pinch_patch_sha256"
verify_file_sha "Try Omarchy Cocoa precise-scroll patch" \
  "$precise_scroll_patch" "$precise_scroll_patch_sha256"
verify_file_sha "Try Omarchy Cocoa touch-scroll patch" \
  "$touch_scroll_patch" "$touch_scroll_patch_sha256"
verify_file_sha "Try Omarchy Cocoa ISO Section/Grave swap patch" \
  "$iso_swap_patch" "$iso_swap_patch_sha256"
verify_file_sha "Try Omarchy Cocoa injected-text patch" \
  "$injected_text_patch" "$injected_text_patch_sha256"
verify_file_sha "Try Omarchy Cocoa Command-chord patch" \
  "$command_chord_patch" "$command_chord_patch_sha256"
verify_file_sha "Try Omarchy Cocoa Korean Caps Lock patch" \
  "$korean_caps_lock_patch" "$korean_caps_lock_patch_sha256"
verify_file_sha "Try Omarchy Cocoa pointer-mapping patch" \
  "$pointer_mapping_patch" "$pointer_mapping_patch_sha256"
verify_file_sha "Try Omarchy Cocoa pointer modifier patch" \
  "$pointer_modifiers_patch" "$pointer_modifiers_patch_sha256"
verify_file_sha "Try Omarchy SDL audio-device patch" \
  "$audio_device_patch" "$audio_device_patch_sha256"
verify_file_sha "Try Omarchy 9p shared-folder patch" \
  "$shared_folder_patch" "$shared_folder_patch_sha256"
verify_file_sha "Try Omarchy virtio-fs shared-folder patch" \
  "$virtio_fs_patch" "$virtio_fs_patch_sha256"
verify_file_sha "Try Omarchy HVF free-page reclaim patch" \
  "$memory_reclaim_patch" "$memory_reclaim_patch_sha256"
verify_file_sha "Try Omarchy HVF mapped-sections patch" \
  "$mapped_sections_patch" "$mapped_sections_patch_sha256"
verify_file_sha "Try Omarchy Darwin GPU fence polling patch" \
  "$fence_poll_patch" "$fence_poll_patch_sha256"
verify_file_sha "Try Omarchy VirGL video acceleration patch" \
  "$virgl_video_patch" "$virgl_video_patch_sha256"
verify_file_sha "Try Omarchy HVF VirGL blob subregion patch" \
  "$hvf_blob_subregion_patch" "$hvf_blob_subregion_patch_sha256"
verify_file_sha "Try Omarchy virtio-gpu blob alignment patch" \
  "$virtio_gpu_blob_alignment_patch" "$virtio_gpu_blob_alignment_patch_sha256"
verify_file_sha "Try Omarchy virtio-gpu mapping entries patch" \
  "$virtio_gpu_mapping_entries_patch" "$virtio_gpu_mapping_entries_patch_sha256"
verify_file_sha "Try Omarchy ARM virt small high-window patch" \
  "$virt_small_high_window_patch" "$virt_small_high_window_patch_sha256"
verify_file_sha "Try Omarchy Darwin strchrnul compatibility patch" \
  "$strchrnul_patch" "$strchrnul_patch_sha256"
verify_file_sha "Try Omarchy USB exact-bus patch" \
  "$usb_exact_bus_patch" "$usb_exact_bus_patch_sha256"
verify_file_sha "Try Omarchy Cocoa minimum guest size patch" \
  "$minimum_guest_size_patch" "$minimum_guest_size_patch_sha256"
verify_file_sha "Try Omarchy Cocoa App Nap patch" \
  "$no_app_nap_patch" "$no_app_nap_patch_sha256"
verify_file_sha "Try Omarchy Cocoa notch patch" \
  "$notch_patch" "$notch_patch_sha256"
verify_file_sha "Try Omarchy Cocoa multi-display patch" \
  "$multi_display_patch" "$multi_display_patch_sha256"
verify_file_sha "Try Omarchy Cocoa guest-layout patch" \
  "$guest_layout_patch" "$guest_layout_patch_sha256"
verify_file_sha "Try Omarchy Cocoa host-shortcuts patch" \
  "$host_shortcuts_patch" "$host_shortcuts_patch_sha256"
verify_file_sha "Try Omarchy Cocoa release-key patch" \
  "$release_key_patch" "$release_key_patch_sha256"
verify_file_sha "Try Omarchy Cocoa side-buttons patch" \
  "$side_buttons_patch" "$side_buttons_patch_sha256"
verify_file_sha "Try Omarchy Cocoa full-screen launch patch" \
  "$fullscreen_launch_patch" "$fullscreen_launch_patch_sha256"
verify_file_sha "Try Omarchy HDA no-catch-up pacing patch" \
  "$hda_no_catch_up_patch" "$hda_no_catch_up_patch_sha256"
verify_file_sha "Try Omarchy SDL audio capture-thread patch" \
  "$audio_capture_thread_patch" "$audio_capture_thread_patch_sha256"
verify_file_sha "Try Omarchy SDL audio playback-thread patch" \
  "$audio_playback_thread_patch" "$audio_playback_thread_patch_sha256"
verify_file_sha "Try Omarchy Darwin main-loop QoS patch" \
  "$main_loop_qos_patch" "$main_loop_qos_patch_sha256"
verify_file_sha "Try Omarchy Darwin block IOThread patch" \
  "$blk_iothread_patch" "$blk_iothread_patch_sha256"
verify_file_sha "Try Omarchy QEMU slirp fast-TCP patch" \
  "$qemu_slirp_fast_tcp_patch" "$qemu_slirp_fast_tcp_patch_sha256"

log "Applying the exact render, identity, display, immersive, pause-ownership, audio, folder, Darwin compatibility, memory reclaim, pinch, precise-scroll, ISO keyboard, USB exact-bus, minimum guest size, App Nap, audio pacing and threading, main-loop QoS, notch, Command-chord, touch-scroll, Korean Caps Lock, pointer modifier, multi-display, guest-layout, host-shortcuts, release-key, side-buttons, and full-screen launch patches"
patch -d "$source_dir" -p1 -f -i "$texture_patch"
patch -d "$source_dir" -p1 -f -i "$gpu_fix_patch"
patch -d "$source_dir" -p1 -f -i "$identity_patch"
patch -d "$source_dir" -p1 -f -i "$display_patch"
patch -d "$source_dir" -p1 -f -i "$immersive_patch"
patch -d "$source_dir" -p1 -f -i "$full_grab_patch"
patch -d "$source_dir" -p1 -f -i "$reenable_patch"
patch -d "$source_dir" -p1 -f -i "$host_keys_patch"
patch -d "$source_dir" -p1 -f -i "$media_keys_patch"
patch -d "$source_dir" -p1 -f -i "$pause_ownership_patch"
verify_file_sha "Try Omarchy HDA full-ring recovery patch" \
  "$audio_recovery_patch" "$audio_recovery_patch_sha256"
patch -d "$source_dir" -p1 -f -i "$audio_device_patch"
patch -d "$source_dir" -p1 -f -i "$audio_recovery_patch"
patch -d "$source_dir" -p1 -f -i "$hda_no_catch_up_patch"
patch -d "$source_dir" -p1 -f -i "$audio_capture_thread_patch"
patch -d "$source_dir" -p1 -f -i "$audio_playback_thread_patch"
patch -d "$source_dir" -p1 -f -i "$shared_folder_patch"
patch -d "$source_dir" -p1 -f -i "$virtio_fs_patch"
patch -d "$source_dir" -p1 -f -i "$strchrnul_patch"
patch -d "$source_dir" -p1 -f -i "$memory_reclaim_patch"
patch -d "$source_dir" -p1 -f -i "$mapped_sections_patch"
patch -d "$source_dir" -p1 -f -i "$fence_poll_patch"
patch -d "$source_dir" -p1 -f -i "$virgl_video_patch"
patch -d "$source_dir" -p1 -f -i "$hvf_blob_subregion_patch"
patch -d "$source_dir" -p1 -f -i "$virtio_gpu_blob_alignment_patch"
patch -d "$source_dir" -p1 -f -i "$virtio_gpu_mapping_entries_patch"
patch -d "$source_dir" -p1 -f -i "$virt_small_high_window_patch"
patch -d "$source_dir" -p1 -f -i "$pinch_patch"
patch -d "$source_dir" -p1 -f -i "$precise_scroll_patch"
patch -d "$source_dir" -p1 -f -i "$iso_swap_patch"
patch -d "$source_dir" -p1 -f -i "$injected_text_patch"
patch -d "$source_dir" -p1 -f -i "$usb_exact_bus_patch"
patch -d "$source_dir" -p1 -f -i "$minimum_guest_size_patch"
patch -d "$source_dir" -p1 -f -i "$no_app_nap_patch"
patch -d "$source_dir" -p1 -f -i "$main_loop_qos_patch"
patch -d "$source_dir" -p1 -f -i "$blk_iothread_patch"
patch -d "$source_dir" -p1 -f -i "$qemu_slirp_fast_tcp_patch"
patch -d "$source_dir" -p1 -f -i "$notch_patch"
patch -d "$source_dir" -p1 -f -i "$command_chord_patch"
patch -d "$source_dir" -p1 -f -i "$touch_scroll_patch"
patch -d "$source_dir" -p1 -f -i "$korean_caps_lock_patch"
patch -d "$source_dir" -p1 -f -i "$pointer_mapping_patch"
patch -d "$source_dir" -p1 -f -i "$pointer_modifiers_patch"
patch -d "$source_dir" -p1 -f -i "$multi_display_patch"
patch -d "$source_dir" -p1 -f -i "$guest_layout_patch"
patch -d "$source_dir" -p1 -f -i "$host_shortcuts_patch"
patch -d "$source_dir" -p1 -f -i "$release_key_patch"
patch -d "$source_dir" -p1 -f -i "$side_buttons_patch"
patch -d "$source_dir" -p1 -f -i "$fullscreen_launch_patch"

virgl_root="$dependency_root/virglrenderer/$virgl_version"
angle_root="$dependency_root/angle/$angle_version"
epoxy_root="$dependency_root/libepoxy/$epoxy_version"
glib_root="$dependency_root/$PINNED_GLIB_ROOT"
pixman_root="$dependency_root/$PINNED_PIXMAN_ROOT"
slirp_root="$dependency_root/$PINNED_LIBSLIRP_ROOT"
libusb_root="$dependency_root/$PINNED_LIBUSB_ROOT"
sdl2_root="$dependency_root/$PINNED_SDL2_ROOT"
sdl3_root="$dependency_root/$PINNED_SDL3_ROOT"
gettext_root="$dependency_root/$PINNED_GETTEXT_ROOT"
pcre2_root="$dependency_root/$PINNED_PCRE2_ROOT"
zstd_root="$dependency_root/$PINNED_ZSTD_ROOT"
lz4_root="$dependency_root/$PINNED_LZ4_ROOT"
xz_root="$dependency_root/$PINNED_XZ_ROOT"
for directory in \
  "$angle_root" "$epoxy_root" \
  "$glib_root" "$pixman_root" "$slirp_root" "$libusb_root" "$sdl2_root" "$sdl3_root" \
  "$gettext_root" "$pcre2_root" "$zstd_root" "$lz4_root" "$xz_root"; do
  [[ -d $directory && ! -L $directory ]] || die "missing extracted dependency: $directory"
done

# Bottle pkg-config files contain Homebrew relocation placeholders. Point only
# this private build at the verified extracted headers and libraries.
sed -i '' "s|@@HOMEBREW_CELLAR@@/libepoxy/$epoxy_version|$epoxy_root|g" \
  "$epoxy_root/lib/pkgconfig/epoxy.pc"
for pc_file in "$angle_root"/lib/pkgconfig/*.pc; do
  sed -i '' "s|^prefix=/opt/homebrew$|prefix=$angle_root|" "$pc_file"
done

for pc_file in "$glib_root"/lib/pkgconfig/*.pc; do
  sed -i '' \
    -e "s|@@HOMEBREW_CELLAR@@/$PINNED_GLIB_ROOT|$glib_root|g" \
    -e "s|@@HOMEBREW_PREFIX@@/opt/gettext|$gettext_root|g" \
    "$pc_file"
done
for pc_file in "$pixman_root"/lib/pkgconfig/*.pc; do
  sed -i '' "s|@@HOMEBREW_CELLAR@@/$PINNED_PIXMAN_ROOT|$pixman_root|g" "$pc_file"
done
for pc_file in "$slirp_root"/lib/pkgconfig/*.pc; do
  sed -i '' "s|@@HOMEBREW_CELLAR@@/$PINNED_LIBSLIRP_ROOT|$slirp_root|g" "$pc_file"
done
for pc_file in "$pcre2_root"/lib/pkgconfig/*.pc; do
  sed -i '' "s|@@HOMEBREW_CELLAR@@/$PINNED_PCRE2_ROOT|$pcre2_root|g" "$pc_file"
done
for pc_file in "$libusb_root"/lib/pkgconfig/*.pc; do
  sed -i '' "s|@@HOMEBREW_CELLAR@@/$PINNED_LIBUSB_ROOT|$libusb_root|g" "$pc_file"
done
sed -i '' \
  -e "s|^prefix=@@HOMEBREW_PREFIX@@$|prefix=$sdl2_root|" \
  -e "s|^libdir=@@HOMEBREW_PREFIX@@/lib$|libdir=$sdl2_root/lib|" \
  -e "s|^includedir=@@HOMEBREW_PREFIX@@/include$|includedir=$sdl2_root/include|" \
  "$sdl2_root/lib/pkgconfig/sdl2-compat.pc"

# sdl2-compat loads SDL3 by this exact @loader_path name. Keeping a private
# build-time copy beside SDL2 also makes any configure probes independent of
# globally installed libraries.
install -m 0755 "$sdl3_root/lib/libSDL3.0.dylib" "$sdl2_root/lib/libSDL3.dylib"

ditto -x -k "$ninja_archive" "$tool_root"
ninja="$tool_root/ninja-$ninja_version.data/scripts/ninja"
[[ -f $ninja && ! -L $ninja ]] || die "pinned Ninja wheel is missing its executable"
chmod 0755 "$ninja"

pkg_config_libdir="$virgl_root/lib/pkgconfig:$epoxy_root/lib/pkgconfig:$angle_root/lib/pkgconfig:$glib_root/lib/pkgconfig:$pixman_root/lib/pkgconfig:$slirp_root/lib/pkgconfig:$sdl2_root/lib/pkgconfig:$pcre2_root/lib/pkgconfig:$libusb_root/lib/pkgconfig"
private_libraries="$virgl_root/lib:$epoxy_root/lib:$angle_root/lib:$glib_root/lib:$pixman_root/lib:$slirp_root/lib:$sdl2_root/lib:$gettext_root/lib:$pcre2_root/lib:$libusb_root/lib"

require_private_pkg_version() {
  local package=$1
  local expected=$2
  local actual

  actual=$(env PKG_CONFIG_PATH= PKG_CONFIG_LIBDIR="$pkg_config_libdir" \
    pkg-config --modversion "$package" 2>/dev/null) || \
    die "private dependency set is missing pkg-config dependency: $package $expected"
  [[ $actual == "$expected" ]] || \
    die "$package version mismatch: expected $expected, got $actual"
}

require_private_pkg_version glib-2.0 2.88.3
require_private_pkg_version pixman-1 0.46.4
require_private_pkg_version slirp 4.9.7
require_private_pkg_version sdl2 2.32.70
require_private_pkg_version epoxy 1.5.11
require_private_pkg_version libusb-1.0 1.0.30

# Keep the exact graphics fixes, including GLES dual-source output for Alacritty.
virgl_source="$source_parent/$virgl_source_root"
virgl_tap="$source_parent/$virgl_tap_root"
virgl_patches=(
  virglrenderer-debug-init-logging.patch
  virglrenderer-default-debug-log.patch
  virglrenderer-macos-unified.patch
  virglrenderer-venus-metal-func-ptrs.patch
  virglrenderer-gallium-endian.patch
  virglrenderer-macos-a8-swizzle.patch
  virglrenderer-corefoundation-link.patch
  virglrenderer-a8-shader-swizzle.patch
  virglrenderer-a8-shader-swizzle-texture.patch
  virglrenderer-a8-unpack-alignment.patch
  virglrenderer-bgra-upload-swizzle-core.patch
  virglrenderer-msaa-assertion-fix.patch
  virglrenderer-ignore-surface0-clear.patch
  virglrenderer-venus-errno-debug.patch
  virglrenderer-macos-profile-forcing.patch
  virglrenderer-macos-egl-profile.patch
  virglrenderer-texture-swizzle-core.patch
  virglrenderer-bgra-unified.patch
  virglrenderer-core-profile-frag-datalocation.patch
  virglrenderer-macos-core-profile-fixes.patch
  virglrenderer-gles-dual-source-output.patch
)
for virgl_patch in "${virgl_patches[@]}"; do
  patch -d "$virgl_source" -p1 -f -i "$virgl_tap/patches/$virgl_patch"
done
verify_file_sha "Native OpenGL browser compatibility patch" "$virgl_native_patch" "$virgl_native_patch_sha256"
patch -d "$virgl_source" -p1 -f -i "$virgl_native_patch"
verify_file_sha "Context 0 upload flush patch" "$virgl_upload_flush_patch" "$virgl_upload_flush_patch_sha256"
patch -d "$virgl_source" -p1 -f -i "$virgl_upload_flush_patch"
verify_file_sha "Core profile capability bit patch" "$virgl_core_profile_bit_patch" "$virgl_core_profile_bit_patch_sha256"
patch -d "$virgl_source" -p1 -f -i "$virgl_core_profile_bit_patch"
verify_file_sha "VideoToolbox video acceleration patch" "$virgl_videotoolbox_patch" "$virgl_videotoolbox_patch_sha256"
patch -d "$virgl_source" -p1 -f -i "$virgl_videotoolbox_patch"
verify_file_sha "VideoToolbox async decode patch" "$virgl_videotoolbox_async_decode_patch" "$virgl_videotoolbox_async_decode_patch_sha256"
patch -d "$virgl_source" -p1 -f -i "$virgl_videotoolbox_async_decode_patch"
verify_file_sha "TEX swizzle writemask patch" "$virgl_tex_swizzle_writemask_patch" "$virgl_tex_swizzle_writemask_patch_sha256"
patch -d "$virgl_source" -p1 -f -i "$virgl_tex_swizzle_writemask_patch"
verify_file_sha "2D view array sampler patch" "$virgl_2d_view_array_sampler_patch" "$virgl_2d_view_array_sampler_patch_sha256"
patch -d "$virgl_source" -p1 -f -i "$virgl_2d_view_array_sampler_patch"
verify_file_sha "VirGL fast-graphics patch" "$virgl_fast_graphics_patch" "$virgl_fast_graphics_patch_sha256"
patch -d "$virgl_source" -p1 -f -i "$virgl_fast_graphics_patch"
verify_file_sha "Darwin Venus in-process patch" "$virgl_venus_in_process_patch" "$virgl_venus_in_process_patch_sha256"
patch -d "$virgl_source" -p1 -f -i "$virgl_venus_in_process_patch"
verify_file_sha "Darwin stream-sockets patch" "$virgl_stream_sockets_patch" "$virgl_stream_sockets_patch_sha256"
patch -d "$virgl_source" -p1 -f -i "$virgl_stream_sockets_patch"
verify_file_sha "Darwin thread-sync patch" "$virgl_thread_sync_patch" "$virgl_thread_sync_patch_sha256"
patch -d "$virgl_source" -p1 -f -i "$virgl_thread_sync_patch"
verify_file_sha "Darwin Venus Metal patch" "$virgl_venus_metal_patch" "$virgl_venus_metal_patch_sha256"
patch -d "$virgl_source" -p1 -f -i "$virgl_venus_metal_patch"
verify_file_sha "Darwin Vulkan loader patch" "$virgl_vulkan_beside_patch" "$virgl_vulkan_beside_patch_sha256"
patch -d "$virgl_source" -p1 -f -i "$virgl_vulkan_beside_patch"
verify_file_sha "Venus lost-context fence patch" "$virgl_lost_context_fences_patch" "$virgl_lost_context_fences_patch_sha256"
patch -d "$virgl_source" -p1 -f -i "$virgl_lost_context_fences_patch"
verify_file_sha "Set-type without EGL patch" "$virgl_set_type_without_egl_patch" "$virgl_set_type_without_egl_patch_sha256"
patch -d "$virgl_source" -p1 -f -i "$virgl_set_type_without_egl_patch"
verify_file_sha "Venus guest safety patch" "$virgl_venus_guest_safety_patch" "$virgl_venus_guest_safety_patch_sha256"
patch -d "$virgl_source" -p1 -f -i "$virgl_venus_guest_safety_patch"
virgl_build="$virgl_source/build"
meson="$tool_root/$meson_root/meson.py"
# Optimize the graphics command path while retaining assertions and diagnostics.
log "Building optimized patched VirGL 1.3.0 for macOS $macos_deployment_target"
env MACOSX_DEPLOYMENT_TARGET="$macos_deployment_target" \
  PKG_CONFIG_PATH= PKG_CONFIG_LIBDIR="$pkg_config_libdir" \
  DYLD_LIBRARY_PATH="$private_libraries" \
  PATH="$(dirname "$ninja"):$PATH" \
  CFLAGS="-I$angle_root/include -mmacosx-version-min=$macos_deployment_target -Werror=unguarded-availability-new" \
  OBJCFLAGS="-mmacosx-version-min=$macos_deployment_target -Werror=unguarded-availability-new" \
  LDFLAGS="-mmacosx-version-min=$macos_deployment_target -Wl,-headerpad_max_install_names" \
  python3 "$meson" setup "$virgl_build" "$virgl_source" \
    --prefix="$virgl_root" --libdir=lib --buildtype=debugoptimized -Db_ndebug=false --wrap-mode=nodownload \
    -Ddrm-renderers=[] -Dvenus=true -Drender-server-worker=thread -Dtests=false -Dvideo=true -Dtracing=none
"$ninja" ${ninja_jobs[@]+"${ninja_jobs[@]}"} -C "$virgl_build"
# These test the actual shader generator and blend-state transitions, without a VM.
env DYLD_LIBRARY_PATH="$private_libraries" \
  python3 "$virgl_tap/tests/run-driver-regressions.py" \
    "$virgl_build" "$work_dir/virgl-regressions" -- \
    "-L$epoxy_root/lib" -lepoxy \
    -framework Metal -framework Foundation -framework CoreFoundation \
    -framework VideoToolbox -framework CoreMedia -framework CoreVideo -framework IOSurface -framework OpenGL \
    -lobjc \
    "-Wl,-rpath,$epoxy_root/lib" "-Wl,-rpath,$angle_root/lib"
# Probe real format-selection code with controlled GL availability and failures.
require_vt=${OMARCHY_REQUIRE_VT:-}
if [[ -z $require_vt && $(sysctl -n kern.hv_vmm_present 2>/dev/null || echo 1) == 0 ]]; then
  require_vt=1
fi
env DYLD_LIBRARY_PATH="$private_libraries" OMARCHY_REQUIRE_VT="${require_vt:-0}" \
  python3 "$native_dir/Tests/virgl/run-regressions.py" \
    "$virgl_build" "$work_dir/virgl-regressions" -- \
    "-L$epoxy_root/lib" -lepoxy \
    -framework Metal -framework Foundation -framework CoreFoundation \
    -framework VideoToolbox -framework CoreMedia -framework CoreVideo -framework IOSurface -framework OpenGL \
    -lobjc \
    "-Wl,-rpath,$epoxy_root/lib" "-Wl,-rpath,$angle_root/lib"
python3 "$meson" install -C "$virgl_build" --no-rebuild
require_private_pkg_version virglrenderer 1.3.0

# Build against the same pinned private GLib used by QEMU; never use host libraries.
slirp_build="$source_parent/$slirp_source_root/build"
meson="$tool_root/$meson_root/meson.py"
log "Building patched libslirp 4.9.7 for macOS $macos_deployment_target"
env MACOSX_DEPLOYMENT_TARGET="$macos_deployment_target" \
  PKG_CONFIG_PATH= PKG_CONFIG_LIBDIR="$pkg_config_libdir" \
  DYLD_LIBRARY_PATH="$private_libraries" \
  PATH="$(dirname "$ninja"):$PATH" \
  CFLAGS="-mmacosx-version-min=$macos_deployment_target -Werror=unguarded-availability-new" \
  LDFLAGS="-mmacosx-version-min=$macos_deployment_target -Wl,-headerpad_max_install_names" \
  python3 "$meson" setup "$slirp_build" "$source_parent/$slirp_source_root" \
    --prefix="$slirp_root" --libdir=lib --buildtype=release --wrap-mode=nodownload
"$ninja" ${ninja_jobs[@]+"${ninja_jobs[@]}"} -C "$slirp_build"
# The explicit build above completed the test binaries using our private Ninja.
env DYLD_LIBRARY_PATH="$slirp_build:$private_libraries" \
  python3 "$meson" test -C "$slirp_build" --no-rebuild --print-errorlogs
python3 "$meson" install -C "$slirp_build" --no-rebuild

build_dir="$source_dir/build"
mkdir "$build_dir"
log "Configuring QEMU 11.1.1 (HVF-only, Cocoa/VirGL, SLIRP, SDL audio, virtio-9p, libusb) for macOS $macos_deployment_target and newer"
(
  cd "$build_dir"
  env MACOSX_DEPLOYMENT_TARGET="$macos_deployment_target" \
    PKG_CONFIG_PATH= \
    PKG_CONFIG_LIBDIR="$pkg_config_libdir" \
    DYLD_LIBRARY_PATH="$private_libraries" \
    DYLD_FALLBACK_LIBRARY_PATH="$private_libraries" \
    ../configure \
      --prefix="$work_dir/install" \
      --target-list=aarch64-softmmu \
      --without-default-features \
      --enable-system \
      --enable-hvf \
      --disable-tcg \
      --enable-cocoa \
      --enable-opengl \
      --enable-virglrenderer \
      --enable-pixman \
      --enable-slirp \
      --enable-fdt=internal \
      --enable-sdl \
      --audio-drv-list=sdl \
      --enable-virtfs \
      --enable-libusb \
      --disable-debug-info \
      --disable-werror \
      --disable-download \
      --disable-containers \
      --container-command=false \
      --extra-cflags="-mmacosx-version-min=$macos_deployment_target -Werror=unguarded-availability-new" \
      --extra-ldflags="-mmacosx-version-min=$macos_deployment_target" \
      --ninja="$ninja"
)

config_host="$build_dir/config-host.h"
[[ -f $config_host && ! -L $config_host ]] || die "QEMU configure did not create config-host.h"
if grep -Eq '^[[:space:]]*#define[[:space:]]+HAVE_STRCHRNUL([[:space:]]+1)?[[:space:]]*$' \
  "$config_host"; then
  die "QEMU incorrectly enabled the macOS 15.4-only strchrnul API"
fi
python3 - \
  "$build_dir/compile_commands.json" \
  "-mmacosx-version-min=$macos_deployment_target" \
  '-Werror=unguarded-availability-new' <<'PY'
import json
import shlex
import sys

path, deployment_flag, availability_flag = sys.argv[1:]
try:
    with open(path, encoding="utf-8") as source:
        commands = json.load(source)
except (OSError, UnicodeError, json.JSONDecodeError) as error:
    raise SystemExit(f"qemu-source-build: cannot audit compile commands: {error}")
if not isinstance(commands, list) or not commands:
    raise SystemExit("qemu-source-build: compile command database is empty")
missing = []
for record in commands:
    if not isinstance(record, dict):
        missing.append("<invalid record>")
        continue
    arguments = record.get("arguments")
    if not isinstance(arguments, list):
        command = record.get("command")
        arguments = shlex.split(command) if isinstance(command, str) else []
    if deployment_flag not in arguments or availability_flag not in arguments:
        missing.append(str(record.get("file", "<unknown source>")))
if missing:
    examples = ", ".join(missing[:5])
    raise SystemExit(
        f"qemu-source-build: compatibility flags are missing from "
        f"{len(missing)} compile commands ({examples})"
    )
print(f"[qemu-source-build] Audited compatibility flags in {len(commands)} compile commands")
PY

log "Building qemu-system-aarch64"
env MACOSX_DEPLOYMENT_TARGET="$macos_deployment_target" \
  PKG_CONFIG_PATH= \
  PKG_CONFIG_LIBDIR="$pkg_config_libdir" \
  DYLD_LIBRARY_PATH="$private_libraries" \
  DYLD_FALLBACK_LIBRARY_PATH="$private_libraries" \
  "$ninja" ${ninja_jobs[@]+"${ninja_jobs[@]}"} -C "$build_dir" qemu-system-aarch64

qemu_binary="$build_dir/qemu-system-aarch64"
description=$(file -b "$qemu_binary")
[[ $description == *Mach-O* && $description == *arm64* ]] || \
  die "source build did not produce an arm64 Mach-O QEMU binary"

kosmickrisp_args=()
if ((build_kosmickrisp)); then
  log "Building Mesa $mesa_version KosmicKrisp Vulkan driver for macOS $kosmickrisp_deployment_target (SDK $sdk_version)"
  kk_work="$work_dir/kosmickrisp"
  kk_deps="$kk_work/deps"
  kk_pylib="$kk_work/pylib"
  kk_bin="$kk_work/bin"
  kk_source_parent="$kk_work/source"
  mkdir -p "$kk_deps" "$kk_pylib" "$kk_bin" "$kk_source_parent"

  mesa_archive="$archive_dir/$mesa_archive_name"
  mako_archive="$archive_dir/$mako_archive_name"
  markupsafe_archive="$archive_dir/$markupsafe_archive_name"
  obtain_and_verify "Mesa $mesa_version" "$mesa_url" "$mesa_sha256" "$mesa_archive"
  obtain_and_verify "Mako" "$mako_url" "$mako_sha256" "$mako_archive"
  obtain_and_verify "MarkupSafe" "$markupsafe_url" "$markupsafe_sha256" "$markupsafe_archive"
  validate_tar_root "Mesa $mesa_version" "$mesa_archive" "$mesa_root" "$listing_dir/mesa.txt"
  validate_tar_root "MarkupSafe" "$markupsafe_archive" "$markupsafe_root" "$listing_dir/markupsafe.txt"

  while IFS=$'\t' read -r formula version archive_name archive_root archive_sha; do
    kk_archive="$archive_dir/$archive_name"
    pinned_bottle_obtain \
      "$formula" "$formula $version" "$archive_sha" "$kk_archive" "$archive_cache"
    ignored_symlink=
    if [[ $formula == llvm ]]; then
      ignored_symlink="$archive_root/etc/clang"
    fi
    pinned_bottle_validate_archive \
      "$formula $version" "$kk_archive" "$archive_root" "$ignored_symlink"
    if [[ -n $ignored_symlink ]]; then
      tar -xzf "$kk_archive" --exclude "$ignored_symlink" -C "$kk_deps"
    else
      tar -xzf "$kk_archive" -C "$kk_deps"
    fi
  done < <(pinned_kosmickrisp_build_bottle_manifest)

  kk_llvm="$kk_deps/$PINNED_KK_LLVM_ROOT"
  kk_spirv_llvm="$kk_deps/$PINNED_KK_SPIRV_LLVM_ROOT"
  kk_spirv_tools="$kk_deps/$PINNED_KK_SPIRV_TOOLS_ROOT"
  kk_bison="$kk_deps/$PINNED_KK_BISON_ROOT"
  kk_z3="$kk_deps/$PINNED_KK_Z3_ROOT"
  kk_zstd="$kk_deps/$PINNED_KK_ZSTD_ROOT"

  sed -i '' "s|@@HOMEBREW_CELLAR@@/$PINNED_KK_SPIRV_LLVM_ROOT|$kk_spirv_llvm|g" \
    "$kk_spirv_llvm/lib/pkgconfig/LLVMSPIRVLib.pc"
  for pc_file in "$kk_spirv_tools"/lib/pkgconfig/*.pc; do
    sed -i '' "s|@@HOMEBREW_CELLAR@@/$PINNED_KK_SPIRV_TOOLS_ROOT|$kk_spirv_tools|g" "$pc_file"
  done

  tar -xzf "$markupsafe_archive" -C "$kk_work"
  ditto -x -k "$mako_archive" "$kk_pylib"
  ditto -x -k "$packaging_archive" "$kk_pylib"
  cp -R "$tool_root/$pyyaml_root/lib/yaml" "$kk_pylib/"
  cp -R "$kk_work/$markupsafe_root/src/markupsafe" "$kk_pylib/"

  cat >"$kk_bin/llvm-config" <<EOF
#!/bin/bash
exec env DYLD_LIBRARY_PATH="$kk_llvm/lib:$kk_z3/lib:$kk_zstd/lib" \
  "$kk_llvm/bin/llvm-config" "\$@" | \
  sed -e "s|@@HOMEBREW_CELLAR@@/$PINNED_KK_LLVM_ROOT|$kk_llvm|g" \
      -e "s|/opt/homebrew/Cellar/$PINNED_KK_LLVM_ROOT|$kk_llvm|g" \
      -e "s|/opt/homebrew/opt/llvm|$kk_llvm|g" \
      -e "s|/opt/homebrew/opt/zstd|$kk_zstd|g" \
      -e "s|/opt/homebrew/opt/z3|$kk_z3|g"
EOF
  chmod 0755 "$kk_bin/llvm-config"
  cat >"$kk_bin/bison" <<EOF
#!/bin/bash
exec env BISON_PKGDATADIR="$kk_bison/share/bison" "$kk_bison/bin/bison" "\$@"
EOF
  chmod 0755 "$kk_bin/bison"

  for kk_lib in \
    "$kk_llvm/lib/libLLVM.23.1.dylib" \
    "$kk_llvm/lib/libclang-cpp.23.1.dylib" \
    "$kk_spirv_llvm/lib/libLLVMSPIRVLib.23.1.dylib" \
    "$kk_spirv_tools/lib/libSPIRV-Tools.dylib" \
    "$kk_spirv_tools/lib/libSPIRV-Tools-opt.dylib" \
    "$kk_spirv_tools/lib/libSPIRV-Tools-link.dylib" \
    "$kk_z3/lib/libz3.5.5.0.0.dylib" \
    "$kk_zstd/lib/libzstd.1.6.0.dylib"; do
    [[ -f $kk_lib ]] || die "missing KosmicKrisp build library: $kk_lib"
    chmod u+w "$kk_lib"
    install_name_tool -id "$kk_lib" "$kk_lib"
    while IFS= read -r kk_dep; do
      case "$kk_dep" in
        ""|/System/*|/usr/lib/*|"$kk_lib") continue ;;
        *libLLVM*) install_name_tool -change "$kk_dep" "$kk_llvm/lib/libLLVM.23.1.dylib" "$kk_lib" ;;
        *libclang-cpp*) install_name_tool -change "$kk_dep" "$kk_llvm/lib/libclang-cpp.23.1.dylib" "$kk_lib" ;;
        *libz3*) install_name_tool -change "$kk_dep" "$kk_z3/lib/libz3.5.5.0.0.dylib" "$kk_lib" ;;
        *libzstd*) install_name_tool -change "$kk_dep" "$kk_zstd/lib/libzstd.1.6.0.dylib" "$kk_lib" ;;
        *libSPIRV-Tools-opt*) install_name_tool -change "$kk_dep" "$kk_spirv_tools/lib/libSPIRV-Tools-opt.dylib" "$kk_lib" ;;
        *libSPIRV-Tools.dylib*) install_name_tool -change "$kk_dep" "$kk_spirv_tools/lib/libSPIRV-Tools.dylib" "$kk_lib" ;;
      esac
    done < <(otool -L "$kk_lib" | sed -n '2,$p' | awk '{ print $1 }')
    codesign --force --sign - "$kk_lib" >/dev/null
  done

  tar -xJf "$mesa_archive" -C "$kk_source_parent"
  mesa_source="$kk_source_parent/$mesa_root"
  verify_file_sha "Mesa KosmicKrisp shared-memory alignment patch" \
    "$mesa_kosmickrisp_align_patch" "$mesa_kosmickrisp_align_patch_sha256"
  patch -d "$mesa_source" -p1 -f -i "$mesa_kosmickrisp_align_patch"

  kk_prefix_map="-ffile-prefix-map=$kk_work/="
  kk_common=(--wrap-mode=nodownload -Dgallium-drivers= -Dopengl=false
    -Dgles1=disabled -Dgles2=disabled -Dglx=disabled -Degl=disabled -Dgbm=disabled
    -Dvideo-codecs= -Dtools= -Dvulkan-layers= -Dbuild-tests=false -Dzstd=disabled)

  log "Building Mesa mesa_clc offline shader compiler"
  env PYTHONPATH="$kk_pylib" PYTHONNOUSERSITE=1 \
    PATH="$kk_bin:$(dirname "$ninja"):$PATH" \
    PKG_CONFIG_PATH= \
    PKG_CONFIG_LIBDIR="$kk_spirv_llvm/lib/pkgconfig:$kk_spirv_tools/lib/pkgconfig" \
    CFLAGS="$kk_prefix_map" CXXFLAGS="$kk_prefix_map" OBJCFLAGS="$kk_prefix_map" \
    LDFLAGS="-L$kk_llvm/lib -L$kk_z3/lib -L$kk_zstd/lib -Wl,-rpath,$kk_llvm/lib -Wl,-rpath,$kk_spirv_llvm/lib -Wl,-rpath,$kk_spirv_tools/lib -Wl,-rpath,$kk_z3/lib -Wl,-rpath,$kk_zstd/lib" \
    python3 "$meson" setup "$kk_work/build-clc" "$mesa_source" --prefix="$kk_work/clc" \
      --buildtype=release "${kk_common[@]}" -Dplatforms= -Dvulkan-drivers= \
      -Dllvm=enabled -Dmesa-clc=enabled -Dinstall-mesa-clc=true -Dmesa-clc-bundle-headers=enabled
  env PYTHONPATH="$kk_pylib" PYTHONNOUSERSITE=1 PATH="$kk_bin:$(dirname "$ninja"):$PATH" \
    "$ninja" ${ninja_jobs[@]+"${ninja_jobs[@]}"} -C "$kk_work/build-clc"
  env PYTHONPATH="$kk_pylib" PYTHONNOUSERSITE=1 PATH="$kk_bin:$(dirname "$ninja"):$PATH" \
    python3 "$meson" install -C "$kk_work/build-clc" --no-rebuild >/dev/null

  log "Building libvulkan_kosmickrisp.dylib with system-only runtime dependencies"
  env PYTHONPATH="$kk_pylib" PYTHONNOUSERSITE=1 \
    PATH="$kk_work/clc/bin:$kk_bin:$(dirname "$ninja"):$PATH" \
    PKG_CONFIG_PATH= PKG_CONFIG_LIBDIR= \
    MACOSX_DEPLOYMENT_TARGET="$kosmickrisp_deployment_target" \
    CFLAGS="$kk_prefix_map -mmacosx-version-min=$kosmickrisp_deployment_target" \
    CXXFLAGS="$kk_prefix_map -mmacosx-version-min=$kosmickrisp_deployment_target" \
    OBJCFLAGS="$kk_prefix_map -mmacosx-version-min=$kosmickrisp_deployment_target" \
    LDFLAGS="-mmacosx-version-min=$kosmickrisp_deployment_target -Wl,-headerpad_max_install_names" \
    python3 "$meson" setup "$kk_work/build-driver" "$mesa_source" \
      --prefix=/opt/try-omarchy-kosmickrisp --libdir=lib \
      --buildtype=release -Db_ndebug=true "${kk_common[@]}" \
      -Dvulkan-drivers=kosmickrisp -Dplatforms=macos -Dllvm=disabled \
      -Dmesa-clc=system -Dspirv-tools=disabled
  env PYTHONPATH="$kk_pylib" PYTHONNOUSERSITE=1 \
    PATH="$kk_work/clc/bin:$kk_bin:$(dirname "$ninja"):$PATH" \
    MACOSX_DEPLOYMENT_TARGET="$kosmickrisp_deployment_target" \
    "$ninja" ${ninja_jobs[@]+"${ninja_jobs[@]}"} -C "$kk_work/build-driver"

  kosmickrisp_binary="$kk_work/build-driver/src/kosmickrisp/vulkan/libvulkan_kosmickrisp.dylib"
  [[ -f $kosmickrisp_binary && ! -L $kosmickrisp_binary ]] || \
    die "KosmicKrisp build did not produce libvulkan_kosmickrisp.dylib"
  while IFS= read -r kk_dep; do
    [[ -n $kk_dep ]] || continue
    case "$kk_dep" in
      /System/Library/*|/usr/lib/*|@rpath/libvulkan_kosmickrisp.dylib|*/libvulkan_kosmickrisp.dylib) ;;
      *) die "libvulkan_kosmickrisp.dylib linked unexpected non-system library: $kk_dep" ;;
    esac
  done < <(otool -L "$kosmickrisp_binary" | sed -n '2,$p' | awk '{ print $1 }')

  kosmickrisp_icd_out="$kk_work/kosmickrisp_mesa_icd.json"
  python3 - "$kk_work/build-driver/src/kosmickrisp/vulkan" "$kosmickrisp_icd_out" <<'PY'
import glob, json, sys
matches = sorted(glob.glob(sys.argv[1] + "/kosmickrisp_mesa_icd.*.json"))
if not matches:
    raise SystemExit("KosmicKrisp build did not emit an ICD manifest")
data = json.load(open(matches[0], encoding="utf-8"))
api_version = data["ICD"]["api_version"]
out = {
    "ICD": {
        "api_version": api_version,
        "library_path": "../../../lib/libvulkan_kosmickrisp.dylib",
    },
    "file_format_version": "1.0.0",
}
with open(sys.argv[2], "w", encoding="utf-8") as stream:
    json.dump(out, stream, indent=4, sort_keys=True)
    stream.write("\n")
PY

  kosmickrisp_notice_out="$kk_work/LICENSE.mesa-kosmickrisp.txt"
  {
    printf 'Mesa %s KosmicKrisp Vulkan driver\n\n' "$mesa_version"
    cat "$mesa_source/docs/license.rst"
    for license_file in MIT Apache-2.0 BSL-1.0 SGI-B-2.0; do
      if [[ -f $mesa_source/licenses/$license_file ]]; then
        printf '\n--- %s ---\n\n' "$license_file"
        cat "$mesa_source/licenses/$license_file"
      fi
    done
  } >"$kosmickrisp_notice_out"

  kosmickrisp_args=(
    --source-kosmickrisp "$kosmickrisp_binary"
    --kosmickrisp-icd "$kosmickrisp_icd_out"
    --kosmickrisp-notice "$kosmickrisp_notice_out"
  )
else
  log "Skipping KosmicKrisp Vulkan driver build (requires macOS 26+ SDK; found SDK $sdk_version)"
fi

log "Relocating, capability-gating, signing, and publishing the runtime"
"$prepare_runtime" \
  --source-qemu "$qemu_binary" \
  --source-slirp "$slirp_root/lib/libslirp.0.dylib" \
  --source-virgl "$virgl_root/lib/libvirglrenderer.1.dylib" \
  ${kosmickrisp_args[@]+"${kosmickrisp_args[@]}"} \
  --archive-dir "$archive_dir"

log "Pinned patched runtime is ready; scratch source and archives will now be removed"
