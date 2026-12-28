"""Compare Release library objects with one identical probe and disposable profiles.

Use a fresh output directory and a scratch directory in a dedicated unlocked
session. Each iteration seeds its own 10k fixture. No system cache flushes.
"""
from pathlib import Path
import argparse
import hashlib
import json
import os
import plistlib
import shutil
import signal
import subprocess
import sys
import tempfile
import time
import uuid

HERE = Path(__file__).resolve().parent


def isolated(environment, directory):
    home = directory / "profile"
    tmp = directory / "tmp"
    (home / "Library/Caches").mkdir(parents=True)
    tmp.mkdir(mode=0o700)
    env = {k: v for k, v in environment.items() if not k.startswith(("SHADOWNOTES_", "SN_BENCH_"))}
    env.update(SHADOWNOTES_WORKSPACE=str(directory / "library"), SHADOWNOTES_DISABLE_PET="1",
               HOME=str(home), CFFIXED_USER_HOME=str(home), TMPDIR=str(tmp) + "/")
    return env


def run(command, log, env, timeout=600, record_miss=False):
    with log.open("xb") as stream:
        completed = subprocess.run([str(x) for x in command], env=env, stdout=stream, stderr=subprocess.STDOUT,
                                   timeout=timeout)
    if completed.returncode and not (record_miss and completed.returncode == 1):
        raise RuntimeError(f"Process returned {completed.returncode} (see {log})")
    return completed.returncode


def compile_probe(source, output, objects, env):
    artifacts = sorted(objects.glob("ShadowNotes*.o"))
    if not artifacts or not (objects / "ShadowNotesUI.o").is_file():
        raise ValueError("Build swift build -c release --target ShadowNotesUI first")
    run(["swiftc", "-O", "-parse-as-library", HERE / source, "-I", objects, *artifacts, "-lsqlite3", "-o", output],
        output.with_suffix(".build.log"), env)


def stop_timed_out_probe(executable):
    # 'open -W' is a launcher. Killing it alone can leave its child alive.
    bundle = executable.parents[2]
    identity = plistlib.loads((bundle / "Contents/Info.plist").read_bytes())["CFBundleIdentifier"]
    if not identity.startswith("studio.shadowfetch.ShadowNotes.QAMeasure") or not bundle.parent.name.startswith("bench."):
        raise RuntimeError("Not a disposable benchmark app")
    for line in subprocess.check_output(["/bin/ps", "-A", "-o", "pid=,comm="], text=True).splitlines():
        fields = line.strip().split(None, 1)
        if len(fields) != 2 or fields[1] != str(executable):
            continue
        pid = int(fields[0])
        current = subprocess.run(["/bin/ps", "-p", str(pid), "-o", "comm="], text=True, capture_output=True)
        if current.returncode == 0 and current.stdout.strip() == str(executable):
            try:
                os.kill(pid, signal.SIGTERM)
            except ProcessLookupError:
                pass


def prepare_app(template, launch, work, env):
    bundle = work / "ShadowNotes.app"
    contents = bundle / "Contents"
    (contents / "MacOS").mkdir(parents=True)
    source = template / "Contents"
    info = plistlib.loads((source / "Info.plist").read_bytes())
    if info["CFBundleExecutable"] != "ShadowNotes" or not info["CFBundleIdentifier"].startswith("studio.shadowfetch.ShadowNotes"):
        raise ValueError("Expected the generated ShadowNotes app")
    info["CFBundleIdentifier"] = "studio.shadowfetch.ShadowNotes.QAMeasure" + uuid.uuid4().hex[:10]
    info["CFBundleDisplayName"] = "ShadowNotes QA"
    for key in ("CFBundleURLTypes", "UTExportedTypeDeclarations", "CFBundleDocumentTypes"):
        info.pop(key, None)
    (contents / "Info.plist").write_bytes(plistlib.dumps(info))
    shutil.copytree(source / "Resources", contents / "Resources")
    # Do not execute any code from the template. This bundle contains no helper.
    shutil.copy2(launch, contents / "MacOS/ShadowNotes")
    run(["/usr/bin/codesign", "--force", "--options", "runtime", "--sign", "-", bundle],
        work / "probe-sign.log", env)
    return contents / "MacOS/ShadowNotes"


def measure(objects, template, scratch, out, count, mode, allow_no_caret=False):
    if count < 1 or count > 20:
        raise ValueError("Sample count must be in 1...20")
    out.mkdir(mode=0o700)
    build = Path(tempfile.mkdtemp(dir=scratch, prefix="bench.")).resolve()
    compiler = isolated(os.environ, build)
    compile_probe("Measure.swift", out / "Measure", objects, compiler)
    if mode != "latency":
        compile_probe("Launch.swift", out / "Launch", objects, compiler)
        executable = prepare_app(template, out / "Launch", build, compiler)
    evidence = {"samples": [], "source_sha256": {p.name: hashlib.sha256(p.read_bytes()).hexdigest()
                for p in [HERE / "Measure.swift", HERE / "Launch.swift", Path(__file__)]},
                "objects": {p.name: hashlib.sha256(p.read_bytes()).hexdigest()
                            for p in sorted(objects.glob("ShadowNotes*.o"))}, "problems": []}
    for number in range(1, count + 1):
        d = out / f"{number:02d}"
        d.mkdir(mode=0o700)
        case = {"loadBefore": os.getloadavg()}
        run_latency = mode != "launch"
        env = isolated(os.environ, Path(tempfile.mkdtemp(dir=scratch, prefix="p.")).resolve())
        directory = Path(env["SHADOWNOTES_WORKSPACE"])
        case["path"] = str(directory)
        seed_mode = "measure" if run_latency else "seed"
        code = run(["/usr/bin/time", "-l", out / "Measure", d / "measure.json", seed_mode],
                   d / "measure.log", env, timeout=240, record_miss=run_latency)
        result = json.loads((d / "measure.json").read_text())
        if code or result.get("missedTarget"):
            if not result.get("missedTarget") or not code:
                raise RuntimeError("Invalid latency result")
            # Keep every failed run as a failure. Capture the remaining
            # samples and startup measurements for regression diagnosis.
            evidence["problems"].append(f"{d} missed latency target (exit {code})")
        if result["rows"] != 10_000 or result["characters"] != 100_000:
            raise RuntimeError("Incorrect reference fixture")
        if run_latency:
            for metric in ("inputMs", "searchMs"):
                if result[metric]["n"] != 100 or len(result[metric]["raw"]) != 100:
                    raise RuntimeError("Missing latency samples")
                case[metric] = result[metric]["p95"]
        if mode != "latency":
            # Measure the app launch before any edits. Discard the latency
            # workspace for this purpose and generate an independent fixture.
            if run_latency:
                env = isolated(os.environ, Path(tempfile.mkdtemp(dir=scratch, prefix="launch.")).resolve())
                directory = Path(env["SHADOWNOTES_WORKSPACE"])
                run([out / "Measure", d / "seed.json", "seed"], d / "seed.log", env, timeout=240)
            (directory / "launch-fixture").touch(exist_ok=False)
            case["launchPath"] = str(directory)
            for label in ("cold", "warm"):
                # Cold is a new process + home + workspace, not a reboot or purged OS caches.
                args = ["/usr/bin/open", "-n", "-W"]
                for key in ("HOME", "CFFIXED_USER_HOME", "TMPDIR", "SHADOWNOTES_DISABLE_PET", "SHADOWNOTES_WORKSPACE"):
                    args.extend(["--env", f"{key}={env[key]}"])
                args.extend(["--env", "SHADOWNOTES_TOKEN=", "--env", f"SHADOWNOTES_SOCKET={directory}/agent.sock",
                             "--env", f"SN_BENCH_START={time.monotonic_ns()}", executable.parent.parent.parent,
                             "--args", "-appearance", "light", "-showMenuBarIcon", "NO", "-captureShortcutEnabled", "NO",
                             "-agentsEnabled", "NO", "-agentHTTPEnabled", "NO", "-petEnabled", "NO",
                             "-ApplePersistenceIgnoreState", "YES"])
                # Launch Services runs in the console session. Set the
                # isolated home explicitly on the child, not on the launcher.
                launcher = {k: v for k, v in os.environ.items() if not k.startswith("SHADOWNOTES_")}
                try:
                    run(args, d / f"{label}.log", launcher, timeout=85)
                except subprocess.TimeoutExpired:
                    stop_timed_out_probe(executable)
                    raise
                raw = directory / "launch-result.json"
                values = json.loads(raw.read_text())
                target = d / f"{label}.json"
                shutil.move(raw, target)
                if values["resolvedWorkspace"] != str(directory) or (directory / "agent.sock").exists():
                    raise RuntimeError("Unsafe workspace resolution")
                if values["editorMs"] is None or not 100000 <= values["editorUTF16Units"] <= 100001:
                    evidence["problems"].append(f"{target} long note did not open")
                if values["caretMs"] is None and not allow_no_caret:
                    evidence["problems"].append(f"{target} missing initial caret")
                if values["lostFocus"] or values["activeMs"] is None:
                    evidence["problems"].append(f"{target} foreground interrupted")
                case[label] = {k: v for k, v in values.items() if k not in ("samples", "resolvedWorkspace")}
        case["loadAfter"] = os.getloadavg()
        evidence["samples"].append(case)
        (out / "results.json").write_text(json.dumps(evidence, indent=2) + "\n")
        print(f"{number}/{count}", case, flush=True)
    if evidence["problems"]:
        print(evidence["problems"], file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    os.umask(0o077)
    parser = argparse.ArgumentParser(description=__doc__)
    for arg in ("objects", "app", "scratch", "out"):
        parser.add_argument("--" + arg, type=Path, required=True)
    parser.add_argument("--samples", type=int, default=3)
    parser.add_argument("--mode", choices=("launch", "latency", "both"), default="both")
    parser.add_argument("--baseline-no-caret", action="store_true",
                        help="Record a missing caret as the baseline observation. Never used to qualify a candidate.")
    a = parser.parse_args()
    sys.exit(measure(a.objects.resolve(), a.app.resolve(), a.scratch.resolve(), a.out.resolve(), a.samples,
                     a.mode, a.baseline_no_caret))
