#!/usr/bin/env python3
"""Local, ad hoc, synthetic acceptance on a dedicated unlocked Mac. No publishing or installation.

Use a new --out for 'build' or 'all'. A stage can be resumed only against its
original source, product, host and case history. Each attempt keeps a new log.
"""

import argparse
import os
from pathlib import Path
import platform
import sqlite3
import sys
import tempfile
import uuid

import candidate
import journeys
import package
from session import PY, ROOT, TOOLS, Session, read, require

SUITES = ["CoreTests", "StorageTests", "AgentTests", "EditorTests"]
PHASES = ("build", "smoke", "measure", "ui", "core", "core", "soak", "freeze")


def build(run):
    for name, args in {"system": ["sw_vers"], "cpu": ["sysctl", "hw.memsize", "machdep.cpu.brand_string"],
                       "xcode": ["xcodebuild", "-version"], "swift": ["swift", "--version"],
                       "xcodegen": ["xcodegen", "--version"], "architecture": ["uname", "-m"]}.items():
        run.run(args, name + ".log")
    run.run(["xcodegen", "generate"], "generate.log")
    run.inputs_match()
    run.run([*PY, TOOLS / "test_acceptance.py"], "self-tests.log")
    run.run(["swift", "package", "dump-package"], "targets.json")
    found = {t["name"] for t in read(run.step / "targets.json")["targets"] if t["type"] == "test"}
    require(found == set(SUITES), f"Update test inventory for {found}")
    renders = run.step / "renders"
    renders.mkdir()
    try:
        run.run(["bash", "Scripts/test.sh"], "tests.log", env=dict(run.profiles, SN_RENDER_DIR=str(renders)))
    finally:
        run.preserve_suite_logs()
    counts = read(run.step / "test-logs/summary.json")
    require(set(counts["suites"]) == found and counts["tests"] == counts["passed"] > 0,
            "Missing test results or skipped cases")
    run.run(["bash", "Scripts/recovery.sh", "5000"], "recovery.log")
    run.run(["swift", "build", "-c", "release", "--jobs", run.jobs, "--target", "ShadowNotesUI"], "swift-release.log")
    dd = run.work / "Release"
    run.run(["xcodebuild", "-jobs", run.jobs, "-scheme", "ShadowNotes", "-derivedDataPath", dd,
             "-configuration", "Release", "-resultBundlePath", run.step / f"Release-{uuid.uuid4()}.xcresult",
             "CODE_SIGN_IDENTITY=-", "DEVELOPMENT_TEAM=", "build"], "release.log")
    release = (run.step / "release.log").read_text(errors="replace")
    require("** BUILD SUCCEEDED **" in release, "Missing Release build result")
    candidate.write(run.step / "warnings.json", dict(swift_tests=counts["build_warnings"],
                    release=[line for line in release.splitlines() if "warning:" in line],
                    swift_release=[line for line in (run.step / "swift-release.log").read_text().splitlines()
                                   if "warning:" in line]))
    product = package.package(dd / "Build/Products/Release/ShadowNotes.app", run.out / "package")
    require(product == run.app, "Unexpected product path")
    run.run([*PY, TOOLS / "helper.py", "--helper", product / "Contents/Helpers/shadownotes-agent",
             "--host", run.debug / "shadownotes-devhost", "--scratch", run.scratch, "--out", run.step / "helper.json"],
            "helper.log")
    helper = read(run.step / "helper.json")
    require(helper["passed"] and helper["checks"] and all(c["passed"] for c in helper["checks"]) and
            helper["helper_sha256"] == candidate.binary(product)["helper_sha256"], "Unverified packaged helper")
    for tool in ("WindowCapture", "Smoke"):
        extra = ["-parse-as-library"] if tool == "Smoke" else []
        run.run(["swiftc", *extra, TOOLS / (tool + ".swift"), "-o", run.work / tool], f"{tool}.log")
    print(f"{counts['passed']} unit and integration cases, {len(helper['checks'])} packaged helper checks", flush=True)


def smoke(run):
    directory = run.step / "windows"
    directory.mkdir(mode=0o700)
    profile = Path(tempfile.mkdtemp(dir=run.scratch, prefix="smoke."))
    run.run([run.work / "Smoke", run.app, profile, directory], "smoke.log", env=run.console())
    db = profile / "library/ShadowNotes.sqlite"
    for lap in (1, 2):
        record = read(directory / f"launch-{lap}.json")
        require(record["quit"] and Path(record["workspace"]) == db.parent and Path(record["app"]) == run.app,
                "Launch profile mismatch")
    conn = sqlite3.connect(db.as_uri() + "?mode=ro", uri=True)
    try:
        for sql, expected in [("PRAGMA integrity_check", "ok"), ("SELECT count(*) FROM items", 1),
                              ("SELECT count(*) FROM agent_clients", 0), ("SELECT count(*) FROM agent_grants", 0)]:
            require(conn.execute(sql).fetchone() == (expected,), f"Smoke fixture mismatch {sql}")
    finally:
        conn.close()


def measure(run):
    path = run.step / "performance"
    run.run([*PY, TOOLS / "performance.py", "--app", run.app, "--objects", run.repo / ".build/release",
             "--samples", 3, "--mode", "both", "--scratch", run.scratch, "--out", path], "performance.log",
            env=run.console())
    record = read(path / "results.json")
    require(not record["problems"] and len(record["samples"]) == 3, "Launch or sample count")
    for case in record["samples"]:
        require(case["inputMs"] < 50 and case["searchMs"] < 250, "Investigate latency target")
        for start in ("cold", "warm"):
            require(case[start]["caretMs"] is not None and case[start]["idleIntervalMs"] >= 9_950,
                    "Missing caret or idle interval")


def verify_phases(history):
    phases = [e for e in history if "phase" in e]
    last = {e["phase"]: e for e in phases}
    for name in set(PHASES) - {"freeze"}:
        require(name in last and last[name]["state"] == "passed", f"Missing clean {name} phase")
    # Keep all phase events between the last two journeys, including abandoned starts.
    end = max(i for i, e in enumerate(phases) if e["phase"] == "core") + 1
    pair = phases[max(0, end - 4):end]
    require([(e["phase"], e["state"]) for e in pair] == [("core", "started"), ("core", "passed")] * 2,
            "Two consecutive passing core journeys required")
    first, second = pair[1]["folder"], pair[3]["folder"]
    require(first and second and first != second and pair[0]["folder"] == first and pair[2]["folder"] == second,
            "Interrupted or repeated core run")
    require(not any(e["state"] == "failed" for e in phases[end:]), "An intervening failure requires fresh core journeys")
    # Measurements must precede UI activity and the soak must follow both journeys.
    positions = {e["phase"]: i for i, e in enumerate(phases)}
    require(not any(e["phase"] in ("ui", "core", "soak") for e in phases[:positions["measure"]]),
            "Measurements require a fresh run before any UI activity")
    previous = -1
    for phase in ("build", "smoke", "measure", "ui", "soak"):
        i = positions[phase]
        start, finish = phases[i - 1], phases[i]
        require(i - 1 > previous and start["state"] == "started" and start["phase"] == phase
                and start["folder"] == finish["folder"] and finish["folder"],
                f"Interrupted or out-of-order {phase} phase")
        previous = i
    require(positions["ui"] < end - 4 and positions["soak"] - 1 >= end,
            "Run UI checks before both core journeys and soak afterwards")
    return [first, second]


def freeze(run):
    runs = verify_phases(run.history())
    run.inputs_match()
    run.product_matches()
    record = candidate.freeze(run.inputs, run.app)
    candidate.write(run.step / "ready-for-review.json", dict(core=runs, candidate_digest=record["candidate_digest"]))
    path = run.out / "candidate.json"
    candidate.write(path, record)
    candidate.check(ROOT, run.app, path)
    print("Source", record["source_digest"], "candidate", record["candidate_digest"], flush=True)
    print("Eligible for independent review. The automation cannot certify manual checks, votes or distribution.")


ACTIONS = {"build": build, "measure": measure, "smoke": smoke, "ui": journeys.interactive,
           "core": journeys.core, "soak": journeys.soak, "freeze": freeze}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("phase", choices=["all", *ACTIONS])
    parser.add_argument("--out", type=Path, required=True)
    parser.add_argument("--scratch", type=Path, required=True, help="Short external path for disposable fixtures")
    parser.add_argument("--jobs", type=int, default=3)
    args = parser.parse_args()
    require(platform.system() == "Darwin" and sys.version_info >= (3, 9), "Requires a Mac with Python 3.9+")
    os.umask(0o077)
    run = Session(args.out, args.scratch, args.jobs, args.phase in ("all", "build"))
    print("Evidence", run.out, "source", run.inputs["source_digest"], flush=True)
    for phase in PHASES if args.phase == "all" else [args.phase]:
        if phase != "build":
            require(any(e.get("phase") == "build" and e["state"] == "passed" for e in run.history()),
                    "Build must pass in a fresh environment first")
        if (run.out / "candidate.json").exists():
            raise RuntimeError("Already frozen. Start new evidence for a new build.")
        run.execute(phase, ACTIONS[phase])


if __name__ == "__main__":
    main()
