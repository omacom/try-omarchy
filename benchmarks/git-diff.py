"""Time Git finding the same 16 edits in a fresh 2,048-file index."""

import os
from pathlib import Path
import resource
import shutil
import subprocess
import sys
import tempfile
import time


def cpu_ns():
    children = resource.getrusage(resource.RUSAGE_CHILDREN)
    return time.process_time_ns() + round((children.ru_utime + children.ru_stime) * 1e9)


with tempfile.TemporaryDirectory(dir=".") as scratch:
    tree = Path(scratch).resolve()
    env = {"PATH": os.environ["PATH"], "HOME": str(tree), "LC_ALL": "C",
           "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_OPTIONAL_LOCKS": "0"}
    executable = shutil.which("git")
    if not executable:
        raise SystemExit("Install Git before running this benchmark")
    if sys.platform == "darwin" and executable == "/usr/bin/git":
        executable = subprocess.check_output(["xcrun", "--find", "git"], text=True, env=env, timeout=10).strip()

    def git(*args):
        return subprocess.check_output([executable, *args], env=env, cwd=tree, timeout=25)

    git("init", "--quiet", "--template=")
    edits = []
    for i in range(64):
        directory = tree / f"dir-{i:02}"
        directory.mkdir()
        for j in range(32):
            path = directory / f"file-{j:02}"
            path.write_bytes(b"0123456789abcdef" * 256)
            os.utime(path, (1600000000, 1600000000))
            if i % 4 == 0 and j == 0:
                edits.append(path)
    git("add", "--all")
    if git("ls-files", "-z").count(b"\0") != 2048:
        raise SystemExit("Expected 2,048 indexed files")
    for path in edits:
        path.write_bytes(b"changed")
    expected = b"".join(str(path.relative_to(tree)).encode() + b"\0" for path in edits)
    print("ready", git("--version").decode("ascii").strip(), flush=True)
    for line in sys.stdin:
        if line != "\n":
            raise SystemExit("Expected a trial request")
        cpu = cpu_ns()
        start = time.monotonic_ns()
        changed = git("diff", "--name-only", "-z")
        duration = time.monotonic_ns() - start
        used = cpu_ns() - cpu
        if changed != expected:
            raise SystemExit("Git reported a different set of edits")
        print(duration, used, len(edits), flush=True)
