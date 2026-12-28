"""Isolated inputs, event history and process control for local acceptance."""

import datetime
import fcntl
import json
import os
from pathlib import Path
import platform
import shutil
import subprocess
import tempfile
import time
import uuid

import candidate

ROOT = candidate.ROOT
PY = ["python3", "-B"]
TOOLS = Path("Scripts/Acceptance")


def require(condition, message):
    if not condition:
        raise RuntimeError(message)


def now():
    return datetime.datetime.now(datetime.timezone.utc).isoformat()


def read(path):
    return json.loads(path.read_text())


def environment():
    # Keep the normal console and developer context. Never pass connector
    # configuration or a reused fixture from the invoking shell.
    return {k: v for k, v in os.environ.items() if not k.startswith(("SHADOWNOTES_", "SN_", "XCTest"))}


def clean_home(parent, label):
    root = Path(tempfile.mkdtemp(prefix=label + ".", dir=parent)).resolve()
    home = root / "home"
    tmp = root / "tmp"
    workspace = root / "library"
    for folder in (home / "Library/Caches", tmp, workspace):
        folder.mkdir(parents=True, mode=0o700)
    return dict(environment(), HOME=str(home), CFFIXED_USER_HOME=str(home), TMPDIR=str(tmp) + "/",
                SHADOWNOTES_WORKSPACE=str(workspace), SHADOWNOTES_DISABLE_PET="1",
                SHADOWNOTES_TEST_TMP=str(parent))


class Session:
    def __init__(self, out, scratch, jobs, fresh):
        self.out, self.scratch = candidate.external(out), candidate.external(scratch)
        require(1 <= jobs <= 8, "Use between one and eight parallel build jobs")
        self.jobs = jobs
        self.scratch.mkdir(parents=True, exist_ok=True, mode=0o700)
        require(len(os.fsencode(self.scratch)) <= 70, "Use a shorter scratch path for Unix sockets")
        self.lock = (self.scratch / "shadownotes-acceptance.lock").open("a")
        fcntl.flock(self.lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        self.journal = self.out / "events.jsonl"
        if fresh:
            self.out.mkdir(mode=0o700, parents=True)
            base = Path(tempfile.mkdtemp(prefix="suite.", dir=self.scratch))
            self.repo = base / "source"
            self.inputs = candidate.copy_source(self.repo)
            candidate.write(self.out / "inputs.json", self.inputs)
            candidate.write(self.out / "session.json", dict(parent=str(base), scratch=str(self.scratch),
                              source=str(ROOT), started=now(), arch=platform.machine(), os=platform.mac_ver()[0]))
        else:
            prior = read(self.out / "session.json")
            require(prior["scratch"] == str(self.scratch) and prior["source"] == str(ROOT), "Session or checkout mismatch")
            require(prior["arch"] == platform.machine() and prior["os"] == platform.mac_ver()[0], "Host changed")
            base = Path(prior["parent"]).resolve(strict=True)
            require(base.parent == self.scratch and base.name.startswith("suite."), "Not an isolated suite")
            self.repo = base / "source"
            self.inputs = read(self.out / "inputs.json")
        self.work = base
        self.profiles = clean_home(self.scratch, "build")
        self.profiles.update(SHADOWNOTES_TEST_JOBS=str(jobs))
        self.app = self.out / "package/Extracted/ShadowNotes.app"
        self.debug = self.repo / ".build/debug"
        self.inputs_match()
        self.step = self.out

    def event(self, **fields):
        entry = dict(time=now(), **fields)
        with self.journal.open("a") as events:
            events.write(json.dumps(entry) + "\n")
        print(entry["time"], entry.get("phase", entry.get("command", "")), entry.get("state", ""), flush=True)

    def history(self):
        return [json.loads(line) for line in self.journal.read_text().splitlines()] if self.journal.exists() else []

    def inputs_match(self):
        expected = self.inputs["files"]
        require(candidate.source() == self.inputs, "Checkout changed. Start a new build and review.")
        require(candidate.describe(self.repo, [x["path"] for x in expected]) == expected,
                "The isolated source copy has changed")
        # Catch extra Swift sources and generated overlays in XcodeGen globs.
        tracked = {x["path"] for x in expected}
        for folder in ("Sources", "Tests", "App", "UITests", "UITestFixtures", "Scripts"):
            for p in (self.repo / folder).rglob("*"):
                if not p.is_dir() or p.is_symlink():
                    require(p.relative_to(self.repo).as_posix() in tracked, f"Unexpected input {p}")

    def product_matches(self):
        report = read(self.out / "package/inspection.json")
        require(not report["problems"] and candidate.binary(self.app) == report["manifest"], "Packaged build changed")

    def execute(self, name, function):
        self.inputs_match()
        if name != "build":
            self.product_matches()
        self.step = self.out / (name + "-" + uuid.uuid4().hex[:8])
        self.step.mkdir(mode=0o700)
        self.event(phase=name, state="started", folder=self.step.name)
        try:
            function(self)
            self.inputs_match()
            self.product_matches()
        except BaseException as error:
            self.event(phase=name, state="failed", folder=self.step.name, reason=str(error)[:512])
            raise
        self.event(phase=name, state="passed", folder=self.step.name)

    def run(self, args, log, *, env=None, check=True):
        path = self.step / log
        command = list(map(str, args))
        begin = time.monotonic()
        self.event(command=log, state="started", argv=command, cwd=str(self.repo), output=str(path))
        with path.open("xb") as stream:
            code = subprocess.call(command, env=env if env is not None else self.profiles, cwd=self.repo,
                                   stdout=stream, stderr=subprocess.STDOUT)
        self.event(command=log, state="exited", code=code, seconds=round(time.monotonic() - begin, 3))
        if check and code:
            raise RuntimeError(f"Exit {code}, see {path}")
        return code

    def console(self):
        env = environment()
        env.update(SHADOWNOTES_WORKSPACE=tempfile.mkdtemp(dir=self.scratch, prefix="launcher."),
                   SHADOWNOTES_DISABLE_PET="1", SHADOWNOTES_TEST_TMP=str(self.scratch))
        return env

    def preserve_suite_logs(self):
        source = self.repo / ".build/test-logs"
        if source.is_dir():
            shutil.copytree(source, self.step / "test-logs")
