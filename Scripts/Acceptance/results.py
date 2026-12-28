"""Cross-check XCTest's discovered cases against its own totals and XCResult."""
from collections import Counter
import json
from pathlib import Path
import re
import sys

CASE = re.compile(r"^Test Case '-\[([^\s]+) ([^]]+)\]' (started|passed|failed|skipped)\b", re.M)
TOTAL = re.compile(r"^\s*Executed (\d+) tests?, with (?:(\d+) tests? skipped and )?(\d+) failures? \((\d+) unexpected\)", re.M)


def inspect_log(path, expected=None, *, ui_summary=None):
    contents = Path(path).read_text(encoding="utf-8", errors="replace")
    starts, ends = Counter(), Counter()
    finished = {}
    problems = []
    for group, case, status in CASE.findall(contents):
        key = f"{group}/{case}"
        if status == "started":
            starts[key] += 1
        else:
            ends[key] += 1
            finished[key] = status
    if not starts or not ends:
        problems.append("No tests discovered or completed")
    if starts != ends:
        problems.append("Test starts and completions differ")
    if any(n != 1 for n in starts.values()) or any(n != 1 for n in ends.values()):
        problems.append("Repeated case in one run")
    if expected is not None and set(expected) != set(starts):
        problems.append("Unexpected discovery, missing " + str(sorted(set(expected) - set(starts))) +
                        " extra " + str(sorted(set(starts) - set(expected))))
    totals = TOTAL.findall(contents)
    counts = Counter(finished.values())
    if not totals:
        problems.append("Missing XCTest summary")
    else:
        n, skipped, failures, unexpected = (int(x or 0) for x in totals[-1])
        if (n, skipped) != (len(starts), counts["skipped"]):
            problems.append("Reported count or skipped count disagrees with cases")
        if failures or unexpected:
            problems.append(f"XCTest reported {failures} failures and {unexpected} unexpected failures")
    if counts["failed"] or counts["skipped"]:
        problems.append("Failed or skipped tests")
    if ui_summary is not None:
        facts = json.loads(Path(ui_summary).read_text())
        if "** TEST SUCCEEDED **" not in contents:
            problems.append("UI test process did not succeed")
        if (facts["totalTestCount"], facts["passedTests"], facts["failedTests"], facts["skippedTests"], facts["expectedFailures"]) != (
                len(starts), counts["passed"], counts["failed"], counts["skipped"], 0):
            problems.append("XCResult disagrees with the individual cases")
    return dict(tests=len(starts), passed=counts["passed"], skipped=counts["skipped"], failed=counts["failed"],
                warnings=sorted(set(row.strip() for row in contents.splitlines() if "warning:" in row)),
                cases=finished, problems=problems)


def methods(folder, ui=False):
    result = set()
    for file in Path(folder).rglob("*.swift"):
        source = file.read_text(encoding="utf-8")
        # A nested helper class (e.g. MCPSession) does not change the enclosing test suite.
        pattern = (r"(?m)^(?:@MainActor\s+)?(?:(?:final )?class|extension)\s+(\w+)"
                   r"|^[ \t]+(?:@MainActor\s+)?func\s+(test\w+)\s*\(\s*\)")
        suite = None
        for name, case in re.findall(pattern, source):
            if name:
                suite = name
            elif suite and suite.endswith(("Tests", "TestCase")):
                result.add(("ShadowNotesUITests" if ui else Path(folder).name) + "." + suite + "/" + case)
    return result


def suites(logs, names):
    reports = {name: inspect_log(logs / (name + ".log"), methods(Path("Tests") / name)) for name in names}
    build = (logs / "build.log").read_text(encoding="utf-8", errors="replace")
    warnings = sorted(set(row.strip() for row in build.splitlines() if "warning:" in row))
    record = dict(suites=reports, build_warnings=warnings,
                  **{key: sum(report[key] for report in reports.values()) for key in ["tests", "passed", "skipped", "failed"]})
    (logs / "summary.json").write_text(json.dumps(record, indent=2, sort_keys=True) + "\n")
    print(f'{record["tests"]} discovered, {record["passed"]} passed, {record["failed"]} failed, '
          f'{record["skipped"]} skipped. See {logs}/summary.json for individual cases and warnings.')
    for name, report in reports.items():
        for problem in report["problems"]:
            print(f"{name}: {problem}")
    return int(any(report["problems"] for report in reports.values()))


if __name__ == "__main__":
    sys.exit(suites(Path(sys.argv[1]), sys.argv[2:]))
