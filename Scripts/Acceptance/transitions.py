"""Measure sidebar and search model latency in a disposable 10,000-note library."""

import argparse
import os
from pathlib import Path
import statistics
import subprocess
import tempfile
import uuid

import candidate
import session


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--scratch", required=True, type=Path, help="Existing directory for isolated build and data")
    args = parser.parse_args()
    os.umask(0o077)
    root = Path(tempfile.mkdtemp(prefix="transitions.", dir=args.scratch)).resolve()
    print(f"Keeping synthetic data, build and measurements in {root}", flush=True)
    env = session.clean_home(root, "probe")
    env["SN_TRANSITION_RUN"] = str(uuid.uuid4())
    source = root / "source"
    candidate.write(root / "inputs.json", candidate.copy_source(source))

    def run(*args):
        subprocess.run(args, cwd=source, env=env, check=True)

    run("swift", "build", "--jobs", "3", "-c", "release", "--target", "ShadowNotesUI")
    objects = source / ".build/release"
    binary = root / "probe-release"
    run("swiftc", "-O", "-parse-as-library", "-I", objects, "Scripts/Acceptance/Transitions.swift",
        *sorted(objects.glob("ShadowNotes*.o")), "-lsqlite3", "-o", binary)
    run(binary, "seed")
    results = root / "milliseconds.json"
    run("/usr/bin/time", "-l", binary, results)
    for task, times in sorted(session.read(results).items()):
        print(f"{task:12} n={len(times):2}  first={times[0]:.3f} ms  median={statistics.median(times):.3f} ms")


if __name__ == "__main__":
    main()
