"""Run sequential on-host UI cases and audit the evidence for each run."""
from collections import Counter
import json
import platform
import re
import uuid

import candidate
import results
from session import PY, TOOLS, require

SUITE = "ShadowNotesUITests.ShadowNotesUITests/"
CORE = [
    "testWriteOrganizeMoveSearchAndReopen",
    "testCaptureFromCompanionAndReturnToBothDrafts",
    "testWritingMenuAndFindReplace",
    "testNativeUndoTargetsTheActiveBody",
    "testWindowGeometryAndSidebar",
    "testKeyboardTrashConfirmCancelAndRecover",
    "testMediaPickerAndPreviewWithKeyboard",
    "testBoardWithKeyboardOnly",
]
SOAK = "testMixedEditingSessionAndReopen"


def health(directory, duration):
    data = (directory / "ui.log").read_text(errors="replace")
    rows = [json.loads(line) for line in (directory / "resources.jsonl").read_text().splitlines()]
    require(len(rows) >= 2 and len({row["pid"] for row in rows}) == 1, "Missing samples or process changed during soak")
    require([row["cycle"] for row in rows] == list(range(len(rows))), "Skipped or repeated soak cycle")
    require(all(row["notes"] == row["cycle"] + 1 for row in rows), "Unexpected note counts")
    require(all(row["boards"] == (1 + row["cycle"] // 2 if row["cycle"] else 0) for row in rows),
            "Unexpected board counts")
    require(all(a["elapsedMs"] < b["elapsedMs"] for a, b in zip(rows, rows[1:])), "Non-increasing clock")
    last = rows[-1]
    require(last["elapsedMs"] >= duration * 1_000, "Soak shorter than requested")
    require(f'SNVERIFY notes={last["notes"]} boards={last["boards"]} bodies={last["notes"]} cards={last["boards"]}'
            in data, "Missing post-quit SQLite audit")
    marks = [line for line in data.splitlines() if line.startswith(("SNPOWER ", "SNDEACTIVATED "))]
    memory = [row["rssBytes"] for row in rows]
    record = dict(first=rows[0], final=rows[-1], samples=len(rows), peakRssBytes=max(memory),
                  minimumRssBytes=min(memory), growthBytes=memory[-1]-memory[0], notifications=marks,
                  powerTransitionObserved=any("WillSleep" in line for line in marks) and
                                          any("DidWake" in line for line in marks))
    candidate.write(directory / "soak.json", record)
    return record


def check_captures(directory):
    data = (directory / "ui.log").read_text(errors="replace")
    events = re.findall(r"^SNWINDOW \S+ (\d+) (\d+) (\S+)$", data, re.M)
    images = sorted((directory / "windows").glob("*.png"))
    require(events and len(images) == len(events), "Requested screenshots and PNG files differ")
    for image, (pid, window, label) in zip(images, events):
        item = json.loads(image.with_suffix(".json").read_text())
        require(image.name == item["file"] and image.stem.endswith("-" + label) and image.stat().st_size > 100
                and (int(pid), int(window)) == (item["pid"], item["window"]), "Window relay mismatch")
    issues = [line for line in data.splitlines() if "warning:" in line or "Timed out while synthesizing" in line]
    return dict(images=len(images), distinctLabels=len(Counter(e[2] for e in events)), diagnostics=issues)


def interactive(run, selected=None, duration=0):
    directory = run.step
    discovered = results.methods(run.repo / "UITests", ui=True)
    expected = {SUITE + name for name in selected} if selected else discovered
    require(expected and expected <= discovered, "Unknown interactive test")
    dd = run.work / "UI"
    product = dd / "Build/Products/DebugQA/ShadowNotes.app"
    bundle = directory / f"UI-{uuid.uuid4()}.xcresult"
    (directory / "ui.path").write_text(str(bundle) + "\n")
    suffix = ".QA" + uuid.uuid4().hex[:10].upper()
    (directory / "suffix").write_text(suffix + "\n")
    command = ["xcodebuild", "-jobs", run.jobs, "-scheme", "ShadowNotes", "-derivedDataPath", dd,
               "-destination", f"platform=macOS,arch={platform.machine()}", "-parallel-testing-enabled", "NO",
               "-resultBundlePath", bundle, "-test-timeouts-enabled", "YES",
               "-default-test-execution-time-allowance", max(300, duration + 900),
               "-maximum-test-execution-time-allowance", max(420, duration + 1800),
               "SHADOWNOTES_QA_SUFFIX=" + suffix, "SHADOWNOTES_CAPTURE_RELAY=YES",
               "SHADOWNOTES_SOAK_SECONDS=" + str(duration)]
    if selected:
        command.extend("-only-testing:ShadowNotesUITests/ShadowNotesUITests/" + case for case in selected)
    code = run.run([*PY, TOOLS / "ui_driver.py", directory, suffix, product,
                    run.work / "WindowCapture", *command, "test"], "ui.log", env=run.console(), check=False)
    summary = directory / "ui-summary.json"
    run.run(["xcrun", "xcresulttool", "get", "test-results", "summary", "--path", bundle], summary.name)
    record = results.inspect_log(directory / "ui.log", expected, ui_summary=summary)
    if code:
        record["problems"].append(f"Driver exited {code}")
    candidate.write(directory / "cases.json", record)
    run.run(["xcrun", "xcresulttool", "export", "attachments", "--path", bundle,
             "--output-path", directory / "attachments"], "attachments.log")
    require(not record["problems"], f"UI check failed, see {directory}/cases.json")
    candidate.write(directory / "captures.json", check_captures(directory))
    if SUITE + SOAK in expected:
        health(directory, duration)
    print(f"{record['passed']} UI tests passed", directory, flush=True)


def core(run):
    interactive(run, CORE)


def soak(run):
    interactive(run, [SOAK], 1800)
