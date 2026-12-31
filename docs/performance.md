# Performance profiling

CPU instructions execute through HVF on the Apple Silicon CPU. Graphics take a
longer path: guest Mesa → VirGL → native macOS OpenGL → Cocoa. Accelerated
graphics therefore still have command translation, synchronization, upload, and
presentation costs. See [architecture](architecture.md) and QEMU's
[virtio-gpu documentation](https://www.qemu.org/docs/master/system/devices/virtio/virtio-gpu.html).

## Benchmark Try against this Mac

Use an Apple Silicon Mac with Docker running and a development app from `make app`. Leave the Mac on power, with a quiet desktop and the same display settings between runs. A Try window opens twice. Close other test VMs first. `--native-only` skips Docker and the app. `make test-benchmark` checks the worker and reporting without booting a VM.

```sh
make benchmark
make benchmark BENCHMARK_ARGS="--quick"
make benchmark BENCHMARK_ARGS="--idle-only --seconds 600"
make benchmark BENCHMARK_ARGS="--fullscreen --trials 20 --seconds 120"
make benchmark BENCHMARK_ARGS="--native-only"
make benchmark BENCHMARK_ARGS="--compare before/results.json after/results.json"
make benchmark BENCHMARK_ARGS="--combine run-1/results.json run-2/results.json run-3/results.json"
```

The default run takes about ten minutes. Read `results.md` in the new `dist/benchmarks/<UTC>/` directory. `results.json` keeps every timed trial, frame, one-second sample, version and workload digest. Use `--out DIR` for a new directory or `--app PATH` for another development build. `--quick` checks the setup with three trials and five-second windows. Use the full run for decisions.

Use `--idle-only` to measure the empty desktop once after it settles. It skips both native controls and all workloads. This is the shortest way to check a change to idle CPU, memory, wakeups or GPU use. Idle-only reports can be compared or pooled with other idle-only reports.

To check a change, save a run before and after the change on the same Mac. `--compare` reads both JSON files offline. It reports idle deltas, changes in native and Try times, and both Try/native ratios. It flags changes in test conditions and refuses different worker sources.

A digest of the bundled executables, runtime, scripts, firmware and guest package distinguishes local builds with the same version. The benchmark checks the digest again before saving and rejects the run if the build changed. A second digest tracks the measurement code. Reports with missing or different digests for the build or measurement code can be compared but cannot be pooled.

For a baseline, repeat the full run on the same Mac. `--combine` pools the raw trials and idle samples and shows idle costs by process. It refuses duplicate runs and mismatched settings. Check the Mac CPU readings before and after each session for other activity. The observed range takes each run’s Try median divided by each of its two native medians, then shows the smallest and largest ratio across runs. It describes variation on this Mac. It does not estimate a confidence interval for other Macs.

The [test VM](../agents/skills/test-vms.md) gets its own disk and Mac share. Each boot selects a free loopback SSH port and uses the same guest host key. The app's run mode starts QEMU and the Mac bridges with default resources and a single window. The first boot provisions the desktop and builds the worker with tools in the image. It turns on Omarchy’s Stay Awake setting in the test VM so the screen saver and lock screen stay out of long samples. No package install is needed. The VM and its test key are removed on exit.

1. With Try shut down, sample the Mac and run the native workloads.
2. Boot the provisioned VM. Leave it alone for 60 seconds (`--settle`), then sample the empty desktop for 60 seconds (`--seconds`).
3. Run the same work in Try. Settle and sample again to see what memory and activity remain.
4. Shut Try down, repeat the Mac sample and rerun the native workloads.

### Reading the numbers

The worker times fixed amounts of work on its own monotonic clock. Compilation, SSH startup and two warmups per case are outside the 12 timed trials in each phase. A different result, failed graphics check, missing bridge, VM stop, reset or I/O error invalidates the run.

The benchmark checks for another Try VM before setup, every 30 seconds during idle and between workloads. If it finds one, it stops the benchmark and leaves the other VM alone.

The benchmark keeps the Mac awake with `caffeinate` and checks the Try window on the Mac at every idle sample and between workloads. With `--fullscreen`, the Mac must be unlocked, the window must fill its display and the guest resolution must match the display’s backing pixels. A windowed run with the Mac locked measures a background session. Changes in Mac lock state, display sleep, window size or guest display settings invalidate the run.

**Time ratio** is the median Try duration divided by the median of both native runs pooled together. A 1.25× ratio means 25% more time and 80% of native throughput. Negative extra time means Try finished sooner. The report shows the median (p50) and the 95th percentile (p95). When the native median shifts by over 10%, it also shows the ratio against each native run. Repeat those measurements on a quiet Mac. These comparisons include OS, library, compiler and scheduler differences. Only the integer loop fixes the actual Arm instructions.

| Work | What the comparison includes |
| --- | --- |
| Compute and memory | One and four threads, a zlib round trip, 32 copies of 128 MiB and dependent loads over a shuffled 128 MiB array |
| SQLite | 50,000 indexed inserts in 100 WAL transactions with full synchronization and a checked aggregate |
| Files | Create, write 4 KiB, rename, read, verify and unlink. Compare the guest disk and the Mac share separately with native files on the same Mac volume |
| Git | `git diff --name-only` on a fresh index of 2,048 files of 4 KiB each. Every run must find the same 16 edits. Timings include launching Git. Fixture creation, indexing and resolving Apple’s `/usr/bin/git` launcher happen before timing. The guest disk and Mac share use the same native reference |
| Streaming I/O | Buffered writes with one `fsync` and repeated cached reads. Filesystem caches and durability semantics differ. Neither measures raw SSD speed |
| TCP | The same Mac loopback echo server, directly or through Try's NAT. Small requests measure latency. Larger requests move 32 MiB each way |
| Graphics | Accelerated native OpenGL and guest VirGL. Each offscreen 1920×1080 frame draws 576 tiles or uploads and draws a new RGBA texture. Timings include the wait for GPU completion and exclude presentation and input latency |

**Idle CPU** counts QEMU, the run-mode helper, launcher, its short-lived children and bridge processes. 100% is one logical core. The whole-Mac percentage includes all cores and other apps. Mac CPU time during a trial covers the native worker or Try's processes, including VM processing of the guest's start and result messages. The Mac SSH client and echo server are outside both groups.

**Memory** sums macOS physical footprint charges, including compressed memory. It excludes other processes such as WindowServer. Workload figures are sampled at the end of each trial and include memory retained from earlier work. Linux's estimate uses `MemTotal - MemAvailable`. Guest usage is already inside the VM's footprint. Do not add the two or interpret their difference as wasted RAM.

**GPU time** is the change in the Mac driver's [per-client counters](https://github.com/adammikulis/metal-smi#how-it-works) for QEMU or the native graphics worker. Queues can overlap. Whole-device utilization includes every app. Missing or decreasing GPU counters are unavailable.

**Disk bytes, page-ins and wakeups** come from macOS process counters. Page-ins and wakeups include completed launcher and worker children. Disk counters cover only the live processes.

Use `--seconds 600` to see whether activity persists after startup. For windows of at least two minutes the report groups the samples by minute, including the total written and the largest one-second write count. Compare the early minutes with the end of each window before extrapolating a rate.

## App Nap

macOS naps an app none of whose windows can be seen: the screen locked, the
VM's full screen on another Space, the window minimized or covered. A napped
QEMU runs every thread, the vCPUs too, at background priority, and the guest
slows to a fraction of its speed. OmacVM, which runs the same QEMU/HVF/VirGL
stack, measured 2–20 % of normal guest speed with the Mac's screen locked.

`macos/patches/qemu-cocoa-no-app-nap.patch` makes QEMU's window process hold an
`NSProcessInfo` activity (`NSActivityUserInitiatedAllowingIdleSystemSleep`) for
the whole run, so the VM keeps working out of sight while an idle Mac can still
sleep. The app pauses the VM for Mac sleep on its own. QEMU's log says "Try
Omarchy: App Nap off while the VM runs". `TRYOMARCHY_APP_NAP=1` in QEMU's
environment leaves the activity out, to measure the difference.
Omarchy's Stay Awake keeps the Mac awake too, through the Stay Awake port in [architecture](architecture.md).

## Idle audio bridge

The guest audio bridge (`omarchy-native-audio-bridge`) used to poll PipeWire
every 0.25 s: `pactl get-default-sink` and `get-default-source` each tick and
`pactl list short modules` every 2 s, about 8.5 new Pulse clients a second
(about 230 client events in 10 s).

The bridge now follows one `pactl subscribe` stream (C locale, since its
lines are translated): a `server` change rereads the default endpoints, and
the removal of one of its own modules, confirmed with one module listing,
asks the host for the catalog again. The confirmation matters: PipeWire
reuses module ids, so a rebuild's own removals arrive after the new modules
took the same ids, and acting on them rebuilt the endpoints in a loop.
A check whose `pactl` fails (a timeout or a non-zero exit) stays pending and
retries with backoff, 1 s up to 30 s. `pactl subscribe` exits when PipeWire
restarts; the bridge subscribes again a second later (backing off while
PipeWire stays down) and rebuilds from a fresh host catalog. It does not exit
for this: systemd's restart delay for the unit grows with every automatic
restart and never resets, so recovery would slow to 30 s after a few PipeWire
restarts. `AudioBridge` in `guest/package/tests/test_package.py` covers which
events query PipeWire, that a failed read is retried, and that subscribing
again drops the old backoff.

Measured 2026-10-26 on an M-series MacBook Pro, 7 vCPUs, 12 GiB, package
0.1.0-33, Omarchy edge r7311, idle desktop, `profile-process.py` over 120 s
with the QMP guard. QEMU: 19.7 % of one host core with the polling bridge,
13.9 % (median 11.6 %) with the subscribed one. In the guest, WirePlumber,
pipewire-pulse and PipeWire fell from about 4 % of a core together to under
0.4 % each, with no Pulse events in 10 s. Any other client that answers each
Pulse event with a `pactl` query feeds on its own clients the same way: a
user script doing so held the three daemons at about 70 % of a core and QEMU
at 154 %.

## Large clipboard images

Linux accepts up to 32 KiB per write to the clipboard port. The guest sends each part from the same encoded message, so copying a large image to the Mac needs just one send buffer.

## Reproducible resource measurements

`scripts/profile-process.py` reads interval CPU counters and memory accounting on
macOS and Linux. It does not launch, stop, configure, or modify a VM. Specify the
actual QEMU PID, rather than the launcher PID:

```sh
python3 scripts/profile-process.py --pid QEMU_PID --seconds 60 --output dist/profile.json
```

When sampling QEMU, add `--qmp /path/to/private/qmp.sock`. The read-only QMP guard
checks the run state throughout the sample and rejects stops, resets, suspension,
shutdown, guest panic, and block-I/O errors. An invalid sample does not overwrite
an existing output file. A VM paused because its host disk is full can consume
almost no CPU; that must not be reported as healthy desktop idle.

Record host free disk space as well as memory. Leave room for writable snapshots,
shader caches, build intermediates, and other Mac applications. Prefer APFS clones
of disposable factory images over independent copies when setting up repeated
tests. Never remove personal VM disks to make space for a benchmark.

Repeat `--pid` to include integration helpers. CPU usage is summed across the
selected processes; memory remains separate per process to avoid silently adding
shared memory. The sampler checks process start identity and fails if a PID exits,
becomes inaccessible, or is reused.

- `cpu_one_core_percent`: 100% means one logical CPU fully occupied.
- `cpu_host_capacity_percent`: that value divided by the host's logical CPU count.
  QEMU at 10% of one core on a ten-core Mac occupies approximately 1% of total
  CPU capacity. This does not account for different performance/efficiency cores.
- `system_cpu_busy_percent`: all system CPU activity, including other applications
  and kernel work. Background activity cannot be attributed to QEMU.
- macOS `physical_footprint_mib`: charged memory, including compressed memory.
  RSS alone can substantially understate the VM's memory cost under host pressure.
- Linux `proportional_resident_mib` and `proportional_swap_mib`: PSS and swap PSS
  when permitted. These are different accounting measures from macOS footprint.

Apple Silicon's `proc_pid_rusage` CPU times are Mach ticks, not nanoseconds. The
sampler converts using `mach_timebase_info`. A missing permission or unsupported
accounting source is an error, never a zero-usage result.

For native Omarchy, copy the script to that machine and sample its compositor:

```sh
python3 profile-process.py --pid "$(pgrep -x Hyprland)" --seconds 60 --output /tmp/native-profile.json
omarchy dev benchmark cli --repeat=10
```

The first command also records whole-system CPU utilization, which is the useful
metric for a native OS idle comparison. Include the shell's PID to inspect its
individual memory cost. The upstream [CLI benchmark](https://github.com/basecamp/omarchy/blob/c668141e9c42b13c80c9ca4ea108e11708c5e8a5/bin/omarchy-dev-benchmark-cli)
measures common command response times; it does not measure desktop graphics.
Record CPU/GPU models, core count, OS/package versions,
power profile, resolution, scale, refresh rate, open applications, and whether
the screen is displaying the desktop, lock, or animated screensaver.

Measure settled desktop idle separately from boot, app startup, screensaver,
video, builds, and camera use. Compare equal work and include frame-time tails,
CPU seconds per workload, and memory after applications close. Record concurrent
host activity; a quiet baseline and a loaded-host run answer different questions.
Offscreen synchronous graphics throughput does not establish on-screen FPS or
input latency. Do not infer hardware video decoding from an accelerated desktop.

## 2026-10-01 investigation

This investigation ran on the earlier direct-boot guest (a pinned, patched
Omarchy image). The host runtime findings still apply. Commands it lists that
no longer exist, such as `make update-omarchy`, the old guest package lock and
`hvf-memory-reclaim-smoke.py`, are kept as the record of what ran then.

Host: M2 Pro, ten cores (six performance/four efficiency), 16 GiB, macOS 27.0.1.
Source: `prepare-0.5.0`, initially `3cfee41`; optimization checkpoint `0bd5348`, Bash compatibility fix `3e24c17`.
Guest: current factory pinned to Omarchy release 4.0.4 (source-reported
4.0.0.alpha), Linux 7.2.8, Hyprland 0.56.2, Aquamarine 0.15.1.

The desktop tests used disposable snapshots of the newly provisioned factory QA
disk, not the personal VM. Cocoa used an 840×474 backing-pixel window, scale 2,
with a roughly 120 Hz EDID. Fullscreen and input grabbing were disabled while the
Mac was in use. These results do **not** certify fullscreen Retina frame pacing.
QEMU's CPU/memory figures below exclude the separate native integration helpers
and additional WindowServer/GPU costs.

| Settled desktop, 30 seconds | QEMU CPU, one core | QEMU CPU, ten-core capacity | macOS charged footprint | Guest RAM used¹ |
| --- | ---: | ---: | ---: | ---: |
| Original renderer, 4 CPUs / 4 GiB | 9.56% | 0.96% | 2872 MiB | 729 MiB |
| Optimized renderer, 4 CPUs / 4 GiB | 9.82% | 0.98% | 2792 MiB | 729 MiB |
| Optimized renderer, default 8 CPUs / 8 GiB | 10.00% | 1.00% | 2842 MiB | 790 MiB |

¹ `MemTotal - MemAvailable`, an estimate rather than the sum of application RSS.
The default-capacity guest also retained about 849 MiB of buffers/file cache and
had about 7.0 GiB available. Selected capacity is not physical host residency.
After repeated browser/graphics workloads the four-GiB VM's charged footprint
reached roughly 3.5 GiB; idle and workload memory should not be conflated.

The original renderer's small-window animated screensaver used about 33% of one
host core (3.3% of total capacity). It is an active rendering workload. Earlier
QA samples near 170% of one core had no controlled workload attribution and are
not evidence of idle CPU usage.

The user's approximately 2% native idle figure is a reference, not a measured
hardware-matched baseline. Its denominator and hardware are unknown. Neither
these results nor online reports establish a VM/native performance ratio.
The official manual's [native Mac performance example](https://learn.omacom.io/2/the-omarchy-manual/97/mac-support)
reports a gain on a 2019 Intel MacBook Pro after installing Omarchy. That is
different hardware and a different comparison; it does not measure this ARM64 VM.

A short host stack sample showed the vCPUs predominantly waiting for interrupts,
with the main loop, ANGLE workers, and Cocoa event loop predominantly sleeping.
It did not reveal a persistent busy loop. This is a qualitative stack check,
not a statistical attribution of CPU time or a GPU utilization measurement.

### Change and observed benefit

VirGL was built with Meson's `debug` setting, which selects `-O0`. It now uses
`debugoptimized` (`-O2`) with `b_ndebug=false`; graphics functionality, assertions,
diagnostics, source pins, and compatibility patches are retained. All 90 captured
VirGL compile commands used `-O2` without `-DNDEBUG`. Meson's
[build-type documentation](https://mesonbuild.com/Builtin-options.html#details-for-buildtype)
describes these options. `OMARCHY_RUNTIME_BUILD_JOBS=2` also bounds compilation
while other host applications are in use.

Alternating original/optimized runs exercised small command-heavy draws,
1280×720 fill, and 1280×720 texture uploads through the actual guest VirGL
renderer. Every run validated the returned pixel values. Warm runs overlapped:
command-heavy median frames were about 2.9 ms originally and 2.8–2.9 ms optimized;
fill about 1.2–1.5 ms and 1.4–1.7 ms; upload about 2.2–3.0 ms and 2.1–2.4 ms.
Other runs took 25–34 ms per frame under contention. The removed unoptimized path
is a concrete improvement to the build; these measurements do not establish a
reliable percentage improvement in end-to-end responsiveness.

Factory `foot` terminal startup mapped a window in 78–254 ms before and 145–184 ms
after; Chromium with a private blank profile took 2.40–2.98 s before and
1.94–3.15 s after. These are small samples of window availability, not first
interactive frame or a controlled native comparison. Actual Wayland output was
captured and inspected after the change.

A deterministic 50-million-iteration integer workload returned identical results
in native macOS and Linux/HVF. The last three pairs took 0.099–0.103 s on macOS and
0.102–0.108 s in HVF. Earlier VM runs took 0.179 and 0.766 s. Different compilers,
host scheduling, and core placement prevent treating this as an exact overhead
measurement; it demonstrates that CPU-bound work can execute close to native
speed, with substantial contention outliers.

### Rejected fence-context experiment

Stacks from an active command-heavy workload included
`virtio_gpu_fence_poll → vrend_renderer_check_fences → eglMakeCurrent →
ContextMtl::onUnMakeCurrent → Metal waitUntilScheduled`. Upstream VirGL still
forces its housekeeping context before nonthreaded fence polling. A temporary
Darwin patch instead rebound the last renderer context, retaining fence order,
nonblocking checks, and query retirement. Its source checks, compiled deterministic
tests, and runtime build passed, but that did not establish an actual GPU benefit.

On the same current factory snapshot, the real test repeatedly created shared
and unshared GLES contexts, checked fences and occlusion-query results, validated
pixel colors, and destroyed all contexts. The unchanged optimized runtime passed
60 cycles / 2,160 frames in **8.91 seconds**; the candidate passed in **70.48
seconds**, exceeding the original 30-second test budget. It was progressing,
not deadlocked. Basic synchronous draws completed in both versions. These are
observations under concurrent Mac use, not a controlled percentage claim, but
they reject this candidate as a useful optimization. The patch was removed;
the shipping path retains the original context and synchronization behavior.

Late runs also encountered host disk exhaustion. QMP reported `io-error` and
the root block device reported `nospace`; CPU activity fell nearly to zero when
the VM stopped. Earlier apparent stalls and late resource figures are therefore
invalid graphics/idle evidence. Removing only the closed disposable factory copy
restored roughly 5.4 GiB; subsequent tests used an APFS clone of the current
factory image. The baseline then passed the context workload, with similar draw
times before and after it. No writable personal VM disk was removed. The sampler's
QMP guard prevents this failure from being mislabeled as efficient idle behavior.

The published-package check found QEMU 11.1.1, Omarchy 4.0.4, ANGLE tap 1.0.16,
and VirGL tap 1.0.42 already pinned. No package upgrade was needed for these tests.
See the [QEMU download page](https://www.qemu.org/download/),
[Omarchy release](https://github.com/basecamp/omarchy/releases/tag/v4.0.4),
[ANGLE tap releases](https://github.com/startergo/homebrew-angle/releases), and
[VirGL tap releases](https://github.com/startergo/homebrew-virglrenderer/releases).

### Memory and reliability

The rebuilt runtime's existing disposable reclamation test verified three
768-MiB allocation/reuse cycles with a live sentinel. It returned 740.3, 754.2,
and 732.3 MiB of charged footprint. A temporary reduction of Linux's free-page
reporting order from 9 to 7 did not produce a useful saving in the desktop trial;
the default was restored and no guest memory policy was changed.

Free-page reporting does not tell Linux to release its file cache when macOS is
under pressure. Automatically dropping caches would sacrifice useful work and
increase later I/O. A future pressure-aware balloon controller needs a guest RAM
floor, hysteresis, allocation-latency and swap-pressure measurements, failure
recovery, and long-run validation before it becomes a daily-use default.

Settled default-capacity checks found no failed system or user services. Desktop
VMs shut down orderly between runs. No personal disk, resource preference,
clipboard, camera, or microphone content was used for these benchmarks.

### Short repeated desktop check

The final rebuilt runtime completed ten cycles of opening a private blank-profile
Chromium window and `foot`, validating 1920×1080 draw/upload pixels, and closing
the applications. Between cycles, guest estimated RAM used ranged from 791 to
822 MiB and ended at 807 MiB; no guest swap was used and no system/user services
failed. Warm synchronous draw medians were 1.45–1.87 ms and uploads 2.96–4.22 ms.

A five-minute host sample overlapping this repetition and diagnostic/CLI checks
averaged 19.67% of one core (1.97% of ten-core capacity), with a median interval of
9.69% of one core. Whole-system busy CPU was 28.34%, including other Mac activity.
Charged QEMU memory ranged from 3773 to 4009 MiB and ended at 3960 MiB. These are
mixed-workload figures, not another idle comparison or proof of an all-day leak
plateau. They show why launch/working-session costs should accompany idle figures.

The upstream CLI benchmark completed ten repetitions of each case. Plain/help
commands averaged 17.9/24.1 ms; `commands` averaged 783 ms, JSON enumeration
367/225 ms, and the remaining help/theme cases 5.4–184 ms. No native counterpart
was measured. The initial synchronous invocation exceeded the QA agent's
eight-second command limit; an asynchronous run completed with exit status zero.

An attempted `egl-headless` launch exited before boot: this macOS runtime does
not support that display backend. The repetition used the same small Cocoa
window with input grabbing disabled. Final actual Wayland output was inspected.
The guest error journal contained a login-keyring unlock message; no workload
crash, OOM, or I/O errors appeared in that journal. That is a short smoke check,
not sleep/wake, physical audio, or long-session certification.

### Video acceleration

By default (`OMARCHY_QEMU_GPU_VIDEO=0`), the guest VA-API device (`/dev/dri/renderD128`) exposes only `VAProfileNone` with no codec profiles, so video decoding and encoding run on the CPU. Enabling the Beta **Video Acceleration** setting (`OMARCHY_QEMU_GPU_VIDEO=1`) forwards guest H.264 and HEVC VA-API decoding and encoding through macOS VideoToolbox. Playback CPU, dropped frames, and battery cost need separate measurements.

### Vulkan GPU acceleration

By default (`OMARCHY_QEMU_GPU_VULKAN=0`), guest Vulkan is disabled. Enabling the Beta **Vulkan GPU** setting (`OMARCHY_QEMU_GPU_VULKAN=1`, macOS 26 and newer) forwards guest Vulkan graphics and compute commands through virtio-gpu Venus to the bundled Mesa KosmicKrisp driver on Apple Silicon. See [Vulkan GPU acceleration](vulkan-venus.md).

### Verification and remaining work

- `OMARCHY_RUNTIME_BUILD_JOBS=2 nice -n 10 make runtime`: passed; shader/blend
  regressions, libslirp tests, compatibility audits, and runtime validation passed.
  An intermediate Bash fix failed because `env` cannot invoke a shell function;
  the final fix keeps direct Ninja invocation with guarded array expansion.
- `nice -n 10 make app`: passed before concurrent guest-upgrade edits began;
  strict app signature and all 22 Mach-O deployment targets validated.
- `OMARCHY_RUNTIME_BUILD_JOBS=2 OMARCHY_GUEST_BUILD_JOBS=2 nice -n 10 make app`:
  a later current-workspace assembly rebuilt and packed the guest, including a
  successful filesystem check, but the build cache rejected the result because
  unrelated guest migration inputs changed during compilation. No successful
  cache state was published for that attempt.
- `python3 macos/Tests/hvf-memory-reclaim-smoke.py --qemu macos/.build/qemu-gpu-runtime/bin/qemu-system-aarch64 --guest-dir dist/guest`: passed.
- `nice -n 10 make test TEST_JOBS=2`: failed with three settings-install tests
  during concurrent changes to the unrelated guest-upgrade flow. Those edits
  were preserved. Later workspace reruns passed, including the final Bash fix:
  383 Swift tests in 83 suites, 334 guest tests, runtime/shell contracts, and
  16 disk-resize tests.
- `nice -n 10 make -C dist/performance-2026-10-01/verification-source test TEST_JOBS=2`
  against an isolated `git archive 0bd5348`: passed, including 378 Swift tests,
  310 guest tests, runtime/shell contracts, and 16 disk-resize tests.
- Sampler CPU counters agreed with real `getrusage` on macOS and Linux; malformed
  durations/PIDs and invalid compilation budgets were rejected. A real Linux
  container and macOS process exercised whole-system CPU sampling. Apple Bash
  3.2 checks verified unset, empty, and explicit compilation budgets, preserving
  argument boundaries for paths containing spaces. `bash -n` and
  `git diff --check` passed.
- `python3 tests/test-profile-process.py`: passed all four tests, including
  stopped/error states, transient QMP events, malformed replies, and preserving
  earlier measurements after an invalid sample. Socket binding was denied in the
  sandbox; the same tests passed outside it. The updated sampler also ran against
  actual Linux counters and a real QEMU QMP socket.
- After removing the fence experiment, `OMARCHY_RUNTIME_BUILD_JOBS=2 nice -n 10 make runtime`
  passed again. The final `nice -n 10 make test TEST_JOBS=2` passed with the counts
  above, including the profiler tests. No fence-context patch remains in the build.
- `codesign --verify --deep --strict --verbose=2 'dist/app.noindex/Try Omarchy.app'`:
  the later current bundle passed outside the sandbox; the sandboxed attempt failed
  with `CSSMERR_TP_NOT_TRUSTED`. `macos/verify-macos-compatibility.sh "$PWD/dist/app.noindex/Try Omarchy.app"`
  passed for all 22 Mach-O images. Its compiled fence-poll function matches the
  unchanged optimized baseline, rather than the archived experiment. This artifact
  audit does not turn the earlier interrupted `make app` into a successful build.

Raw logs, workload sources, JSON measurements, and guest captures are local under
`dist/performance-2026-10-01/` and are deliberately not committed.

Priorities for further daily-use work are fullscreen 60/120-Hz frame-time and
input-latency measurements, graphics upload/synchronization costs, browser video
decoding, audio continuity under rendering load, and memory behavior during a
long browser/editor/build session alongside Mac applications. Keep existing
animations, display resolution, refresh support, checksums, durable I/O, and
recovery policies while investigating these costs. Nested virtualization on
newer chips, physical sleep/wake, long-session leak behavior, and a native
Omarchy hardware comparison were not verified by this run.

### Live browser-lag follow-up

On October 1 at approximately 21:12–21:16 JST, a read-only investigation of the
personal running VM followed a report of choppy browser scrolling and Brave's
setup animation, while Omarchy menus appeared smooth. The launcher selected
8 vCPUs, 8 GiB RAM, HVF, `virtio-gpu-gl-pci`, and Cocoa GLES. This establishes the
VM's accelerated graphics configuration, not the browser's acceleration status.

A five-second `sample` of QEMU collected 2,074 samples of its `qemu_main` thread.
805 were inside `vrend_renderer_copy_transfer3d`, predominantly copying guest
pixel data and uploading it through ANGLE's Metal texture path. Fence/context
switch waits also appeared. These are sampled stacks, not measured frame times
or proof that a particular browser produced the transfers; the guest's active
workload was not controlled.

The 16 GiB Mac reported 19,979 MiB of swap in use. A subsequent ten-second
`vm_stat` interval recorded 63.88 MiB of swap-ins, 932 MiB of compression, and
1,001.86 MiB of decompression system-wide. These counters cannot attribute
pressure to one application. A separate ten-second process sample measured
QEMU at 22.38% of one core (2.24% of ten-core host capacity), with a charged
footprint of approximately 10,185 MiB. Footprint includes compressed memory;
it is neither guest RAM usage nor evidence of a leak.

Active host paging is therefore a credible contributor, and texture transfers
are a graphics path worth profiling under controlled scrolling. Neither finding
establishes a 15 FPS limit or distinguishes browser software rasterization from
accelerated rendering. Capture the browser's `chrome://gpu` or `brave://gpu`
feature status, renderer, and errors next, then compare frame times with host
memory pressure relieved and identical backing resolution and browser content.

No browser flags, resource preferences, or personal VM files were changed. The
UI inspection tool could select the launcher but could not access the separate
QEMU guest window. A second VM comparison was deferred to avoid adding memory
pressure. The process sampler ran without QMP because the live app owns its
control session; this sample is not certified as healthy idle. No browser FPS,
scroll recording, or GPU-report verification was completed. Raw diagnostic
artifacts are ignored under `dist/browser-lag-2026-10-01/`.

### Default browser acceleration fix

The subsequent October 1 investigation reproduced the reported software-only
browser status in a disposable ARM64 guest. Chromium 153.0.8010.36 with Mesa
26.2.3 could not create its default ANGLE GLES 3 context: the host ANGLE/Metal
path exposed GLES 3.0, but VirGL exposed only desktop OpenGL 2.1 to the guest.
The GPU process logged `eglCreateContext` failures with `EGL_BAD_ATTRIBUTE`.
Smooth compositor menus did not establish browser GPU acceleration.

The default launcher now uses native Apple OpenGL (`cocoa,gl=on`). The shared
VirGL patch preserves native multisampling and tests framebuffer formats with
mutable multisample allocation when immutable multisample storage is absent.
It also avoids reallocating multisample textures as ordinary textures, selects
integer vertex inputs automatically for Apple's native vendor, and prevents
duplicate alpha and BGRA conversions. Simply switching the display backend
without these corrections still produced browser fallback or missing text and
incorrect colors. The patch applies below all applications; no browser profile,
GPU launch flag, or system-wide vendor override is required. Existing verified
factory bundles with `angle-metal` host metadata remain compatible with the
unchanged guest virtio/VirGL interface.

The final production runtime was exercised in a separate 4-vCPU, 2-GiB guest at
840 × 474. With a fresh default Chromium profile, its GPU report enabled canvas,
GPU compositing, rasterization, OpenGL and WebGL, identified
`ANGLE (Mesa, virgl (Apple M2 Pro), OpenGL ES 3.0 Mesa 26.2.3-arch1.1)`, and
reported four MSAA samples. A real GLES pixel probe rendered a diagonal into a
four-sample renderbuffer, resolved it, and found 16 partially covered pixels,
120 white pixels and 120 black pixels. WebGL texture probes returned the
expected RGBA and alpha values. Firefox 157 also created WebGL 2 contexts and
rendered its interface with the same vendor policy. Actual guest screenshots
and a Chromium scrolling/WebGL recording were inspected for text and color
regressions; early broken native-backend captures were rejected.

These checks establish functional acceleration, not a universal frame-rate
guarantee. The final Chromium idle animation run measured about 48 animation
callbacks per second under host memory pressure; callbacks are not presented
frames. Startup, backing resolution, workload and host paging were not held
constant across all exploratory runs. Full-screen scrolling performance still
needs a controlled comparison. Video decode and encode remain software, and
Vulkan remains disabled. WebGPU's feature-status entry was not independently
validated as a usable device.

Verification on macOS:

- `OMARCHY_RUNTIME_BUILD_JOBS=2 make runtime`: passed, including the existing
  renderer regressions, seven multisample format cases, native shader/vendor
  regressions, and runtime signature/deployment validation.
- `python3 tests/test-build-cache.py`: passed all 12 tests.
- `macos/Tests/run-qemu-ssh-contract.test.sh`: passed, including native-default,
  legacy factory compatibility and unsupported-backend rejection.
- `make test`: passed after the final code and test changes.
- `OMARCHY_GUEST_BUILD_JOBS=2 make guest`: blocked by the unrelated package lock:
  the repository supplied `noto-fonts` version `1:2026.10.01-1` rather than the
  pinned `1:2026.09.01-1`. Package pins were not refreshed for this graphics fix.
- `(cd dist/guest && shasum -a 256 -c SHA256SUMS)`: passed all nine existing
  factory artifacts. `macos/build-app.sh --guest-dir dist/guest` passed using
  that verified factory and the corrected runtime. The installed-identity
  build with `--configuration production --sign-identity` and the existing
  local signing certificate also passed all 22 Mach-O deployment checks.
- `OMARCHY_QEMU_GPU_INSPECT_ONLY=1 'dist/app.noindex/Try Omarchy.app/Contents/Resources/scripts/run-qemu-gpu.sh'`:
  passed the bundled factory contract. `git diff --check` passed.

Raw GPU reports, pixel probes, build logs, screenshots and recordings remain
ignored under `dist/browser-lag-2026-10-01/`.

After the user approved restarting, the signed installed app was updated with
its existing bundle identity and a rollback copy retained in the ignored
diagnostics directory. The personal VM booted from its existing persistent disk
with `cocoa,gl=on`, 8 vCPUs and 8 GiB RAM. The installed renderer checksum matched
the signed production build, and the boot console reported a clean filesystem
and successful settings integration. The separate optional integration update
was skipped. The UI tool could not inspect the restarted QEMU guest window, so
the browser GPU report and visual checks above are from the disposable guest,
not a new measurement of the personal full-screen session.
