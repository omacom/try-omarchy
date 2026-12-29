"""Compare verified, fixed amounts of work. All ratios use elapsed time."""

import math
from statistics import mean, median

from measure import CASES, GRAPHICS, SHARED, validate_trial
from vm import GUEST_SETTINGS

LABELS = {
    "cpu": "200M integer iterations",
    "parallel": "4 × 200M iterations",
    "archive": "Compress and expand 16 MiB",
    "copy": "Copy 4 GiB",
    "chase": "4M dependent loads",
    "sqlite": "SQLite, 100 commits",
    "files": "256 file cycles",
    "shared": "256 cycles on Mac share",
    "git": "Git diff on guest disk",
    "git_shared": "Git diff on Mac share",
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


def process_summary(intervals):
    seconds = sum(i["seconds"] for i in intervals)

    def rate(key):
        return sum(i[key] for i in intervals) / seconds

    cpu = [i["cpu_ms"] / i["seconds"] / 10 for i in intervals]
    result = {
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
    }
    for name in ("disk_read_bytes", "disk_written_bytes", "interrupt_wakeups", "package_idle_wakeups", "pageins"):
        result[name + "_per_s"] = rate(name)
    return result


def idle_summary(window):
    intervals = window["intervals"]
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
    return {
        **result, **process_summary(intervals),
        "guest_cpu_percent": 100 * (1 - (ticks[3] + ticks[4]) / sum(ticks)),
        "guest_used_mib": last["used_mib"],
        "guest_swap_mib": last["swap_mib"],
    }


def distribution(trials):
    times = [t["wall_ns"] / 1e6 for t in trials]
    footprints = [t["host"]["footprint_mib_by_process"] for t in trials]
    result = {
        "median_ms": median(times),
        "p25_ms": percentile(times, 0.25),
        "p75_ms": percentile(times, 0.75),
        "p95_ms": percentile(times, 0.95),
        "host_cpu_ms": median(t["host"]["cpu_ms"] for t in trials),
        "process_cpu_ms": median(t["cpu_ns"] / 1e6 for t in trials),
        "host_gpu_ms": complete([t["host"]["gpu_ms"] for t in trials], median),
        "host_footprint_mib": complete([sum(p.values()) if p else None for p in footprints], median),
    }
    frames = [n / 1e6 for trial in trials for n in trial["frames_ns"]]
    if frames:
        result["frame_median_ms"] = median(frames)
        result["frame_p95_ms"] = percentile(frames, 0.95)
        result["frame_p99_ms"] = percentile(frames, 0.99)
    return result


def try_windows(run):
    windows = {"try_idle": "Idle"}
    if run["trials"]:
        windows["try_after"] = "After work"
    return windows


def summarize(run):
    result = {"idle": {}, "work": {}}
    trials = run["trials"]
    if type(trials) is not int or (trials != 0 and not 3 <= trials <= 100):
        raise ValueError("Invalid trial count")
    if trials == 0:
        if any(key in run for key in ("mac_idle", "before", "try", "try_after", "mac_after", "after")):
            raise ValueError("Unexpected workload data in an idle-only run")
        windows = ("try_idle",)
    elif "try" in run:
        windows = ("mac_idle", "try_idle", "try_after", "mac_after")
    elif "try_idle" in run:
        raise ValueError("Missing Try workload trials")
    else:
        windows = ("mac_idle",)
    if len({(run[k]["mac_locked"], run[k].get("display_asleep")) for k in windows}) != 1:
        raise ValueError("Mac lock state or display sleep changed between phases")
    if "try_idle" in windows:
        first = run["try_idle"]["guest_start"]
        if first.get("stay_awake") is not True:
            raise ValueError("Omarchy’s Stay Awake setting was off or unverified")
        if any(first[k] != run[phase][edge][k] for phase in try_windows(run)
               for edge in ("guest_start", "guest_end") for k in GUEST_SETTINGS):
            raise ValueError("Guest configuration changed between phases")
        window = run["try_idle"].get("mac_window")
        if not window or any(window != run[phase].get("mac_window") for phase in try_windows(run)):
            raise ValueError("Missing or inconsistent Mac window measurements")
        if run["fullscreen"] and (window["frame_points"] != window["display_points"] or
                                  window["display_pixels"] != first["display"][:2]):
            raise ValueError("Full-screen measurements do not match the display")
        if run["fullscreen"] and (run["try_idle"]["mac_locked"] is not False or
                                  run["try_idle"]["display_asleep"] is not False):
            raise ValueError("Full screen requires an unlocked Mac and an awake display")
    for key in windows:
        samples = run[key]["intervals"]
        if len(samples) != run["idle_seconds"] or not all(0.5 < i["seconds"] < 1.5 for i in samples):
            raise ValueError(f"Incomplete {key} sample")
        result["idle"][key] = idle_summary(run[key])
    if not trials:
        return result
    for case in CASES:
        if case in SHARED and "try" not in run:
            continue
        native = SHARED.get(case, case)
        phases = [run["before"][native]["trials"]]
        if "try" in run:
            if run["before"][native]["detail"] != run["after"][native]["detail"]:
                raise ValueError(f"{native} native backend changed between phases")
            phases.extend([run["after"][native]["trials"], run["try"][case]["trials"]])
        if (any(len(phase) != run["trials"] for phase in phases) or
                len({validate_trial(case, trial)["check"] for phase in phases for trial in phase}) != 1):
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


def number(value, digits=2):
    if value is None:
        return "—"
    minimum = 10 ** -digits
    return f"<{minimum}" if 0 < value < minimum else f"{value:.{digits}f}"


def drift_warning(work):
    rows = []
    for key, entry in work.items():
        if abs(entry["drift_percent"]) <= 10:
            continue
        before, after, guest = entry["before_ms"], entry["after_ms"], entry["try"]["median_ms"]
        rows.append(f"| {LABELS[key]} | {before:.2f} / {after:.2f} | {guest / before:.2f}× | {guest / after:.2f}× |")
    if not rows:
        return None
    return "\n".join([
        "Native medians shifted by over 10%. These ratios use the same Try median with each native baseline. "
        "Repeat these cases before relying on the pooled ratios.", "",
        "| Work | macOS before / after ms | Try ÷ before | Try ÷ after |", "| --- | ---: | ---: | ---: |", *rows])


def host_description(run):
    host = run["host"]
    window = run["mac_idle"] if run["trials"] else run["try_idle"]
    locked = {True: "Mac locked", False: "Mac unlocked", None: "Mac lock state unknown"}[window["mac_locked"]]
    display = {True: "display asleep", False: "display awake", None: "display state unknown"}[window.get("display_asleep")]
    return (f'{host["chip"]}, {host["cpus"]} cores, {host["memory_mib"] / 1024:g} GiB, macOS {host["macos"]}. '
            f"{locked}, {display}.")


def guest_description(run):
    guest = run["try_idle"]["guest_start"]
    w, h, scale, hz = guest["display"]
    mode = "full screen" if run["fullscreen"] else "windowed"
    return (f'Try {run["app"]}, Omarchy {guest["omarchy"]}, package {guest["package"]}, Linux {guest["kernel"]}.\n'
            f'{guest["cpus"]} vCPUs, {guest["total_mib"]:.0f} MiB visible to Linux, {mode}, {w}×{h} at {hz:.1f} Hz, '
            f'scale {scale}. Stay Awake on.')


def idle_processes(stats):
    lines = ["", "| Idle process | CPU % of one core | Charged MiB |", "| --- | ---: | ---: |"]
    for name, cpu in sorted(stats["cpu_percent_by_process"].items(), key=lambda pair: -pair[1]):
        label = "QEMU" if name == "qemu" else name.replace("_", " ")
        lines.append(f'| {label} | {number(cpu)} | {number(stats["footprint_mib_by_process"].get(name))} |')
    return lines


def idle_by_minute(run):
    if run["idle_seconds"] < 120:
        return []
    lines = [
        "", "### Idle by minute", "",
        "Each row groups up to 60 one-second samples. The last column shows how much of the total was written "
        "in the busiest sample.", "",
        "| Window | Samples | CPU % of one core | Footprint MiB | QEMU GPU ms/s | Written MiB | Busiest sample MiB |",
        "| --- | ---: | ---: | ---: | ---: | ---: | ---: |",
    ]
    for phase, label in try_windows(run).items():
        samples = run[phase]["intervals"]
        for offset in range(0, len(samples), 60):
            batch = samples[offset:offset + 60]
            stats = process_summary(batch)
            written = [i["disk_written_bytes"] / 2**20 for i in batch]
            span = str(offset + 1) if len(batch) == 1 else f"{offset + 1}–{offset + len(batch)}"
            lines.append(f'| {label} | {span} | {stats["cpu_one_core_percent"]:.2f} '
                         f'| {stats["footprint_mib"]:.2f} | {number(stats["gpu_ms_per_s"], 3)} '
                         f'| {number(sum(written))} | {number(max(written))} |')
    return lines


def markdown(run):
    summary = run["summary"]
    idle, work = summary["idle"], summary["work"]
    host = run["host"]
    lines = ["# Try Omarchy benchmark", "", host_description(run)]
    if work:
        lines += [f'{run["trials"]} timed trials per phase after two warmups. Idle windows last {run["idle_seconds"]} s.', ""]
    else:
        lines += [f'Idle only. Sampled Try for {run["idle_seconds"]} s without a native baseline or workload trials.', ""]
    if 0 < run["trials"] < 5 or run["idle_seconds"] < 30:
        lines += ["**Short run.** Check the setup with these numbers. Use a full run for performance decisions.", ""]
    if "try_idle" not in idle:
        mac = idle["mac_idle"]
        lines += [f'Mac idle CPU {number(mac["system_cpu_percent"])}%, GPU {number(mac["system_gpu_percent"])}%.', ""]
        lines += ["| Native workload | Median ms | p95 ms |", "| --- | ---: | ---: |"]
        for key, entry in work.items():
            n = entry["native"]
            label = "Git diff" if key == "git" else LABELS[key]
            lines.append(f'| {label} | {n["median_ms"]:.2f} | {n["p95_ms"]:.2f} |')
        return "\n".join(lines) + "\n"

    lines += [
        guest_description(run),
        f'Second boot reached the desktop probe in {run["boot_seconds"]:.1f} s. Each Try idle window follows {run["settle_seconds"]} s of settling.', "",
        "## Idle cost on the Mac", "",
        "| Window | Mac CPU % | Mac GPU % | Try CPU % of one core | Try footprint MiB | QEMU GPU ms/s |",
        "| --- | ---: | ---: | ---: | ---: | ---: |",
    ]
    for key, label in (("mac_idle", "Before Try"), ("try_idle", "Try idle"),
                       ("try_after", "Try after work"), ("mac_after", "After shutdown")):
        if key not in idle:
            continue
        values = [number(idle[key].get(k)) for k in ("system_cpu_percent", "system_gpu_percent",
                                                      "cpu_one_core_percent", "footprint_mib")]
        values.append(number(idle[key].get("gpu_ms_per_s"), 3))
        lines.append(f'| {label} | ' + " | ".join(values) + " |")
    start = idle["try_idle"]
    lines += [
        "",
        f'Try used {start["cpu_one_core_percent"] / host["cpus"]:.2f}% of the available core time, counting each logical core equally. '
        f'One-second CPU samples had a median of {start["cpu_median_percent"]:.2f}% and p95 of {start["cpu_p95_percent"]:.2f}% of one core.',
        f'Per second, Try averaged {start["interrupt_wakeups_per_s"]:.1f} interrupt wakeups, '
        f'{start["disk_read_bytes_per_s"] / 1024:.1f} KiB read and {start["disk_written_bytes_per_s"] / 1024:.1f} KiB written.',
        f'Linux used {start["guest_used_mib"]:.0f} MiB with {start["guest_swap_mib"]:.0f} MiB swap. '
        f'Guest CPU was {start["guest_cpu_percent"]:.2f}% of vCPU capacity.',
        "Mac totals include other apps. Try footprint sums process charges. Missing counters appear as —.",
    ]
    lines += idle_processes(start)
    lines += idle_by_minute(run)
    if not work:
        return "\n".join(lines) + "\n"
    lines += [
        "", "## Time for equal work", "",
        "Ratios use median times. The native results pool both runs with Try stopped. Drift compares the second native median with the first. "
        "Positive extra time means Try took longer.", "",
        "| Work | macOS p50 / p95 ms | Try p50 / p95 ms | Ratio | Extra time | Native drift |",
        "| --- | ---: | ---: | ---: | ---: | ---: |",
    ]
    for key, entry in work.items():
        n, t = entry["native"], entry["try"]
        lines.append(f'| {LABELS[key]} | {n["median_ms"]:.2f} / {n["p95_ms"]:.2f} '
                     f'| {t["median_ms"]:.2f} / {t["p95_ms"]:.2f} | {entry["time_ratio"]:.2f}× '
                     f'| {entry["extra_time_percent"]:+.1f}% | {entry["drift_percent"]:+.1f}% |')
    if warning := drift_warning(work):
        lines += ["", warning]
    lines += ["",
              "## Resources for equal work", "",
              "Mac columns show median CPU time across cores and median footprint at the end of each trial. "
              "Try includes the desktop and memory retained from earlier work. The Linux column measures the worker and any Git child. "
              "Native Git exits before its footprint can be sampled.", "",
              "| Work | Native CPU ms | Try CPU ms | Linux CPU ms | Native MiB | Try MiB |",
              "| --- | ---: | ---: | ---: | ---: | ---: |"]
    for key, entry in work.items():
        n, t = entry["native"], entry["try"]
        lines.append(f'| {LABELS[key]} | {n["host_cpu_ms"]:.1f} | {t["host_cpu_ms"]:.1f} '
                     f'| {t["process_cpu_ms"]:.1f} | {number(n["host_footprint_mib"])} | {number(t["host_footprint_mib"])} |')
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


def differences_between(before, after):
    if any(not isinstance(run, dict) or run.get("format") != 1 or "try_idle" not in run for run in (before, after)):
        raise ValueError("expected two complete format 1 VM runs")
    if bool(before["trials"]) != bool(after["trials"]):
        raise ValueError("cannot mix idle-only and full runs")
    if before["workload_sha256"] != after["workload_sha256"]:
        raise ValueError("the worker sources differ")
    if before["trials"] and any(before["try"][k]["trials"][0]["check"] != after["try"][k]["trials"][0]["check"]
                                for k in CASES):
        raise ValueError("the two runs produced different results")
    differences = []
    for key, label in (("build_sha256", "app build"), ("harness_sha256", "measurement harness")):
        if not before.get(key) or before[key] != after.get(key):
            differences.append(f"{label} changed or unknown")
    for group, fields in (("host", ("chip", "cpus", "memory_mib", "macos", "compiler")),
                          ("guest", GUEST_SETTINGS)):
        a, b = [run["host"] if group == "host" else run["try_idle"]["guest_start"] for run in (before, after)]
        differences += [f"{group} {field}" for field in fields if a[field] != b[field]]
    differences += [key for key in ("app", "fullscreen", "idle_seconds", "settle_seconds", "trials", "factory_sha256")
                    if before[key] != after[key]]
    if before["trials"]:
        for phase, label in (("before", "native"), ("try", "guest")):
            for case in ("archive", "sqlite", "git", "draw", "upload"):
                if before[phase][case]["detail"] != after[phase][case]["detail"]:
                    differences.append(f"{label} {case} backend")
    if before["try_idle"]["mac_locked"] != after["try_idle"]["mac_locked"]:
        differences.append("Mac lock state")
    if before["try_idle"].get("display_asleep") != after["try_idle"].get("display_asleep"):
        differences.append("display sleep")
    if before["try_idle"].get("mac_window") != after["try_idle"].get("mac_window"):
        differences.append("Mac window or display")
    return differences


def compare(before, after):
    differences = differences_between(before, after)
    old, new = summarize(before), summarize(after)
    lines = ["# Change from the first run to the second", ""]
    for name, result in (("First", old), ("Second", new)):
        if warning := drift_warning(result["work"]):
            lines += [f"{name} run. {warning}", ""]
    if differences:
        lines += ["Conditions changed between runs (" + ", ".join(differences) + ").", ""]
    lines += ["| Idle metric | Before | After | After − before |", "| --- | ---: | ---: | ---: |"]
    for phase, key, label in (
        ("try_idle", "cpu_one_core_percent", "CPU, % of one core"),
        ("try_idle", "footprint_mib", "Footprint, MiB"),
        ("try_idle", "gpu_ms_per_s", "QEMU GPU, ms/s"),
        ("try_idle", "interrupt_wakeups_per_s", "Interrupt wakeups per second"),
        ("try_after", "footprint_mib", "After work, MiB"),
    ):
        if phase not in old["idle"]:
            continue
        a, b = old["idle"][phase][key], new["idle"][phase][key]
        digits = 3 if key == "gpu_ms_per_s" else 2
        delta = "—" if None in (a, b) else f"{b - a:+.{digits}f}"
        lines.append(f"| {label} | {number(a, digits)} | {number(b, digits)} | {delta} |")
    if not old["work"]:
        return "\n".join(lines)
    lines += [
        "", "Negative time changes mean the work finished sooner. The last columns divide Try time by native time.", "",
        "| Work | Native time change | Try time change | Before | After |",
        "| --- | ---: | ---: | ---: | ---: |",
    ]
    for key in CASES:
        a, b = old["work"][key], new["work"][key]
        native = 100 * (b["native"]["median_ms"] / a["native"]["median_ms"] - 1)
        guest = 100 * (b["try"]["median_ms"] / a["try"]["median_ms"] - 1)
        lines.append(f'| {LABELS[key]} | {native:+.1f}% | {guest:+.1f}% | {a["time_ratio"]:.2f}× | {b["time_ratio"]:.2f}× |')
    return "\n".join(lines)


def combine(runs):
    if len(runs) < 2:
        raise ValueError("expected at least two VM runs")
    for run in runs[1:]:
        differences = differences_between(runs[0], run)
        if differences:
            raise ValueError("cannot pool different conditions (" + ", ".join(differences) + ")")
    if len({r["started_utc"] for r in runs}) != len(runs):
        raise ValueError("duplicate benchmark run")

    summaries = [summarize(r) for r in runs]
    idle = {key: process_summary([s for r in runs for s in r[key]["intervals"]])
            for key in try_windows(runs[0])}
    work = {}
    for key in summaries[0]["work"]:
        case = SHARED.get(key, key)
        native = distribution([t for r in runs for phase in ("before", "after") for t in r[phase][case]["trials"]])
        guest = distribution([t for r in runs for t in r["try"][key]["trials"]])
        sessions = [s["work"][key] for s in summaries]
        ratios = [s["try"]["median_ms"] / s[phase] for s in sessions for phase in ("before_ms", "after_ms")]
        work[key] = {
            "native": native, "try": guest, "time_ratio": guest["median_ms"] / native["median_ms"],
            "min_ratio": min(ratios), "max_ratio": max(ratios),
            "drift_count": sum(abs(s["drift_percent"]) > 10 for s in sessions),
        }
    return {"idle": idle, "work": work, "sessions": summaries}


def combined_markdown(runs):
    result = combine(runs)
    count = len(runs)
    trials = count * runs[0]["trials"]
    lines = [
        "# Repeated Try Omarchy measurements", "", host_description(runs[0]), guest_description(runs[0]), "",
        f'{count} runs with {runs[0]["idle_seconds"]} s idle windows after {runs[0]["settle_seconds"]} s of settling. '
        + (f"Each case pools {trials} Try trials and {2 * trials} native trials." if trials else "Idle only."), "",
        "| Window | CPU % of one core | Footprint MiB | QEMU GPU ms/s |", "| --- | ---: | ---: | ---: |",
    ]
    for phase, label in try_windows(runs[0]).items():
        idle = result["idle"][phase]
        lines.append(f'| {label} | {idle["cpu_one_core_percent"]:.2f} | {idle["footprint_mib"]:.2f} '
                     f'| {number(idle["gpu_ms_per_s"], 3)} |')
    lines += idle_processes(result["idle"]["try_idle"])
    if not trials:
        return "\n".join(lines)
    lines += [
        "", "Mac CPU covers all cores and apps with Try stopped, before and after each VM.", "",
        "| Start (UTC) | Mac CPU before / after % | Try idle CPU % of one core | Idle MiB |",
        "| --- | ---: | ---: | ---: |",
    ]
    for run, session in zip(runs, result["sessions"]):
        windows = session["idle"]
        before, after = [number(windows[key]["system_cpu_percent"]) for key in ("mac_idle", "mac_after")]
        idle = windows["try_idle"]
        start = run["started_utc"][:19].replace("T", " ")
        lines.append(f'| {start} | {before} / {after} | {idle["cpu_one_core_percent"]:.2f} | {idle["footprint_mib"]:.2f} |')
    lines += [
        "", "The ratio divides the pooled medians. The range uses each run’s Try median against its own earlier and later "
        "native medians. Drift counts runs where those native medians differed by over 10%.", "",
        "| Work | macOS ms | Try ms | Ratio | Observed range | Drift |", "| --- | ---: | ---: | ---: | ---: | ---: |",
    ]
    for key, entry in result["work"].items():
        lines.append(f'| {LABELS[key]} | {entry["native"]["median_ms"]:.2f} | {entry["try"]["median_ms"]:.2f} '
                     f'| {entry["time_ratio"]:.2f}× | {entry["min_ratio"]:.2f}–{entry["max_ratio"]:.2f}× '
                     f'| {entry["drift_count"]}/{count} |')
    return "\n".join(lines)
