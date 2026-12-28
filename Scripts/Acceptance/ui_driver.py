"""Preserve the Xcode log and record only explicitly requested QA windows."""
from pathlib import Path
import json
import os
import re
import subprocess
import sys
import time


def sample_resources(out, app, values):
    pid, elapsed, cycle, notes, cards = map(int, values)
    expected = Path(app).resolve() / "Contents/MacOS/ShadowNotes"
    if pid <= 0:
        raise ValueError("Invalid app PID")
    row = subprocess.check_output(["/bin/ps", "-p", str(pid), "-o", "rss=,%cpu=,time=,comm="],
                                  text=True, env=dict(os.environ, LC_ALL="C")).strip()
    rss, cpu, total, executable = row.split(None, 3)
    if Path(executable).resolve() != expected:
        raise ValueError("Resource sample does not belong to this QA build")
    record = dict(pid=pid, elapsedMs=elapsed, cycle=cycle, notes=notes, boards=cards,
                  rssBytes=int(rss) * 1024, percentCPU=float(cpu), processCPUTime=total, unixTime=time.time())
    with (Path(out) / "resources.jsonl").open("a", encoding="utf-8") as stream:
        stream.write(json.dumps(record) + "\n")


def drive(out, suffix, app, binary, command):
    directory = Path(out) / "windows"
    directory.mkdir(mode=0o700)
    if not re.fullmatch(r"\.QA[A-Za-z0-9_-]+", suffix):
        raise ValueError("A separate QA application ID is required")
    request = re.compile(
        rb"^SNWINDOW (studio\.shadowfetch\.ShadowNotes\.QA\.capture\.[0-9A-F-]{36}) "
        rb"([0-9]+) ([0-9]+) ([A-Za-z0-9_-]{1,64})$"
    )
    failures = 0
    count = 0
    with subprocess.Popen(command, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                          env=dict(os.environ, NSUnbufferedIO="YES")) as process:
        for line in process.stdout:
            sys.stdout.buffer.write(line)
            sys.stdout.flush()
            health = re.fullmatch(rb"SNHEALTH (\d+) (\d+) (\d+) (\d+) (\d+)", line.strip())
            if health:
                try:
                    sample_resources(out, app, health.groups())
                except (ValueError, OSError, subprocess.SubprocessError) as error:
                    print(f"Resource measurement failed: {error}", flush=True)
                    failures += 1
                continue
            match = request.fullmatch(line.strip())
            if not match:
                continue
            token, pid, window, name = (part.decode("ascii") for part in match.groups())
            count += 1
            path = directory / f"{count:03}-{name}"
            result = subprocess.run([binary, suffix, token, pid, window, app, path.with_suffix(".png"),
                                     path.with_suffix(".json")])
            if result.returncode:
                failures += 1
                print(f"Capture failed ({result.returncode}) for {name}", flush=True)
    return process.returncode or int(failures > 0)


if __name__ == "__main__":
    sys.exit(drive(*sys.argv[1:5], sys.argv[5:]))
