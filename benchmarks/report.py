"""Compare verified, fixed amounts of work. All ratios use elapsed time."""

import math
from statistics import mean, median

from measure import CASES, GRAPHICS

LABELS = {
    "cpu": "200M integer iterations",
    "parallel": "4 × 200M iterations",
    "archive": "Compress and expand 16 MiB",
    "copy": "Copy 4 GiB",
    "chase": "4M dependent loads",
    "sqlite": "SQLite, 100 commits",
    "files": "256 file cycles",
    "shared": "256 cycles on Mac share",
    "write": "Write 64 MiB + fsync",
    "read": "Read 1 GiB cached",
    "tcp": "2,000 TCP round trips",
    "bulk": "TCP echo, 32 MiB each way",
    "draw": "120 frames × 576 draws",
    "upload": "120 full HD uploads",
}


def percentile(values, fraction):
    return sorted(values)[math.ceil(len(values) * fraction) - 1]


def complete(values, function):
    return None if None in values else function(values)


def idle_summary(window):
    intervals = window["intervals"]
    seconds = sum(i["seconds"] for i in intervals)

    def rate(key):
        return sum(i[key] for i in intervals) / seconds

    result = {
        "system_cpu_percent": complete([i["system_cpu_percent"] for i in intervals], mean),
        "system_gpu_percent": complete([i["system_gpu_percent"] for i in intervals], mean),
    }
    if "guest_start" not in window:
        return result
    first, last = window["guest_start"], window["guest_end"]
    ticks = [b - a for a, b in zip(first["ticks"], last["ticks"])]
    if min(ticks) < 0 or sum(ticks) == 0:
        raise ValueError("Invalid guest CPU counters")
    cpu = [i["cpu_ms"] / i["seconds"] / 10 for i in intervals]
    result.update({
        "guest_cpu_percent": 100 * (1 - (ticks[3] + ticks[4]) / sum(ticks)),
        "guest_used_mib": last["used_mib"],
        "guest_swap_mib": last["swap_mib"],
        "cpu_one_core_percent": rate("cpu_ms") / 10,
        "cpu_median_percent": median(cpu),
        "cpu_p95_percent": percentile(cpu, 0.95),
        "gpu_ms_per_s": complete([i["gpu_ms"] for i in intervals], lambda values: sum(values) / seconds),
        "footprint_mib": median(sum(i["footprint_mib_by_process"].values()) for i in intervals),
        "cpu_percent_by_process": {
            name: 100 * sum(i["cpu_seconds_by_process"][name] for i in intervals) / seconds
            for name in intervals[0]["cpu_seconds_by_process"]},
        "footprint_mib_by_process": {
            name: median(i["footprint_mib_by_process"][name] for i in intervals)
            for name in intervals[0]["footprint_mib_by_process"]},
    })
    for name in ("disk_read_bytes", "disk_written_bytes", "interrupt_wakeups", "package_idle_wakeups", "pageins"):
        result[name + "_per_s"] = rate(name)
    return result


def distribution(trials):
    times = [t["wall_ns"] / 1e6 for t in trials]
    result = {
        "median_ms": median(times),
        "p25_ms": percentile(times, 0.25),
        "p75_ms": percentile(times, 0.75),
        "p95_ms": percentile(times, 0.95),
        "host_cpu_ms": median(t["host"]["cpu_ms"] for t in trials),
        "process_cpu_ms": median(t["cpu_ns"] / 1e6 for t in trials),
        "host_gpu_ms": complete([t["host"]["gpu_ms"] for t in trials], median),
        "host_footprint_mib": median(sum(t["host"]["footprint_mib_by_process"].values()) for t in trials),
    }
    frames = [n / 1e6 for trial in trials for n in trial["frames_ns"]]
    if frames:
        result["frame_median_ms"] = median(frames)
        result["frame_p95_ms"] = percentile(frames, 0.95)
        result["frame_p99_ms"] = percentile(frames, 0.99)
    return result


def summarize(run):
    result = {"idle": {}, "work": {}}
    for key in ("mac_idle", "try_idle", "try_after", "mac_after"):
        if key in run:
            result["idle"][key] = idle_summary(run[key])
    for case in CASES:
        if case == "shared" and "try" not in run:
            continue
        native = "files" if case == "shared" else case
        phases = [run["before"][native]["trials"]]
        if "try" in run:
            phases.extend([run["after"][native]["trials"], run["try"][case]["trials"]])
        if (any(len(phase) != run["trials"] for phase in phases) or
                len({trial["check"] for phase in phases for trial in phase}) != 1):
            raise ValueError(f"{case} did not complete identical work")
        if "try" not in run:
            entry = {"native": distribution(phases[0])}
        else:
            before, after, guest = phases
            before_ms = median(t["wall_ns"] / 1e6 for t in before)
            after_ms = median(t["wall_ns"] / 1e6 for t in after)
            entry = {
                "native": distribution(before + after),
                "try": distribution(guest),
                "before_ms": before_ms,
                "after_ms": after_ms,
                "drift_percent": 100 * (after_ms / before_ms - 1),
            }
            ratio = entry["try"]["median_ms"] / entry["native"]["median_ms"]
            entry["time_ratio"] = ratio
            entry["extra_time_percent"] = 100 * (ratio - 1)
            entry["throughput_percent_of_native"] = 100 / ratio
        result["work"][case] = entry
    return result


def number(value):
    if value is not None and 0 < value < 0.01:
        return "<0.01"
    return "—" if value is None else f"{value:.2f}"


def markdown(run):
    summary = run["summary"]
    idle, work = summary["idle"], summary["work"]
    host = run["host"]
    lines = [
        "# Try Omarchy benchmark", "",
        f'{host["chip"]}, {host["cpus"]} cores, {host["memory_mib"] / 1024:g} GiB, macOS {host["macos"]}.',
        f'{run["trials"]} timed trials per phase after two warmups. Idle windows last {run["idle_seconds"]} s.', "",
    ]
    if run["trials"] < 5 or run["idle_seconds"] < 30:
        lines += ["**Short run.** Check the setup with these numbers. Use a full run for performance decisions.", ""]
    if "try" not in run:
        mac = idle["mac_idle"]
        lines += [f'Mac idle CPU {number(mac["system_cpu_percent"])}%, GPU {number(mac["system_gpu_percent"])}%.', ""]
        lines += ["| Native workload | Median ms | p95 ms |", "| --- | ---: | ---: |"]
        for key, entry in work.items():
            n = entry["native"]
            lines.append(f'| {LABELS[key]} | {n["median_ms"]:.2f} | {n["p95_ms"]:.2f} |')
        return "\n".join(lines) + "\n"

    guest = run["try_idle"]["guest_start"]
    w, h, scale, hz = guest["display"]
    mode = "full screen" if run["fullscreen"] else "windowed"
    lock = {True: "Mac locked", False: "Mac unlocked", None: "Mac lock state unknown"}[run["try_idle"]["mac_locked"]]
    lines += [
        f'Try {run["app"]}, Omarchy {guest["omarchy"]}, package {guest["package"]}, Linux {guest["kernel"]}.',
        f'{guest["cpus"]} vCPUs, {guest["total_mib"]:.0f} MiB visible to Linux, {mode}, {w}×{h} at {hz:.1f} Hz, scale {scale}. {lock}.',
        f'Second boot reached the desktop probe in {run["boot_seconds"]:.1f} s. Each Try idle window follows {run["settle_seconds"]} s of settling.', "",
        "## Idle cost on the Mac", "",
        "| Window | Mac CPU % | Mac GPU % | Try CPU % of one core | Try footprint MiB | QEMU GPU ms/s |",
        "| --- | ---: | ---: | ---: | ---: | ---: |",
    ]
    for key, label in (("mac_idle", "Before Try"), ("try_idle", "Try idle"),
                       ("try_after", "Try after work"), ("mac_after", "After shutdown")):
        values = [idle[key].get(k) for k in ("system_cpu_percent", "system_gpu_percent", "cpu_one_core_percent",
                                             "footprint_mib", "gpu_ms_per_s")]
        lines.append(f'| {label} | ' + " | ".join(map(number, values)) + " |")
    start = idle["try_idle"]
    lines += [
        "",
        f'Try used {start["cpu_one_core_percent"] / host["cpus"]:.2f}% of Mac CPU capacity. '
        f'One-second CPU samples had a median of {start["cpu_median_percent"]:.2f}% and p95 of {start["cpu_p95_percent"]:.2f}% of one core.',
        f'Per second, Try averaged {start["interrupt_wakeups_per_s"]:.1f} interrupt wakeups, '
        f'{start["disk_read_bytes_per_s"] / 1024:.1f} KiB read and {start["disk_written_bytes_per_s"] / 1024:.1f} KiB written.',
        f'Linux used {start["guest_used_mib"]:.0f} MiB with {start["guest_swap_mib"]:.0f} MiB swap. '
        f'Guest CPU was {start["guest_cpu_percent"]:.2f}% of vCPU capacity.',
        "Mac totals include other apps. Try footprint sums process charges. Missing counters appear as —.", "",
        "| Idle process | CPU % of one core | Charged MiB |", "| --- | ---: | ---: |",
    ]
    for name, cpu in sorted(start["cpu_percent_by_process"].items(), key=lambda pair: -pair[1]):
        label = "QEMU" if name == "qemu" else name.replace("_", " ")
        lines.append(f'| {label} | {number(cpu)} | {number(start["footprint_mib_by_process"].get(name))} |')
    lines += [
        "", "## Time for equal work", "",
        "Medians pool both native runs with Try stopped. Drift compares the second native median with the first. "
        "Positive extra time means Try took longer. CPU columns show median Mac CPU time consumed per trial.", "",
        "| Work | macOS ms | Try ms | Ratio | Extra time | Native drift | Mac CPU ms | Try CPU ms |",
        "| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |",
    ]
    for key, entry in work.items():
        n, t = entry["native"], entry["try"]
        lines.append(f'| {LABELS[key]} | {n["median_ms"]:.2f} | {t["median_ms"]:.2f} | {entry["time_ratio"]:.2f}× '
                     f'| {entry["extra_time_percent"]:+.1f}% | {entry["drift_percent"]:+.1f}% '
                     f'| {n["host_cpu_ms"]:.1f} | {t["host_cpu_ms"]:.1f} |')
    drift = [LABELS[k] for k, v in work.items() if abs(v["drift_percent"]) > 10]
    if drift:
        lines += ["", "Native medians shifted by over 10% for " + ", ".join(drift) +
                  ". Repeat these cases before relying on the ratios."]
    lines += [
        "", "## Offscreen graphics", "",
        f'{run["before"]["draw"]["detail"]} and {run["try"]["draw"]["detail"]}. '
        "Each 1920×1080 frame waits for completion. These timings exclude display presentation.", "",
        "| Work | macOS p50 / p95 ms | Try p50 / p95 ms | Mac / QEMU GPU ms per trial |",
        "| --- | ---: | ---: | ---: |",
    ]
    for case in sorted(GRAPHICS):
        n, t = work[case]["native"], work[case]["try"]
        lines.append(f'| {LABELS[case]} | {n["frame_median_ms"]:.3f} / {n["frame_p95_ms"]:.3f} '
                     f'| {t["frame_median_ms"]:.3f} / {t["frame_p95_ms"]:.3f} '
                     f'| {number(n["host_gpu_ms"])} / {number(t["host_gpu_ms"])} |')
    lines += ["", "Results include operating system, libraries, scheduling and storage semantics. "
              "Raw trials, counter intervals and timing distributions are in results.json."]
    return "\n".join(lines) + "\n"
