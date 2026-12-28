"""Validate ten independent, evidence-backed reports for one frozen build.

The roster comes from the review coordinator when fresh agents are created.
This checker verifies consistency. It cannot prove authorship or replace a
human reading the findings and checking the cited evidence.
"""

import argparse
from collections import Counter
import json
from pathlib import Path
import re

import candidate


CASES = {
    1: ["T01", "T02"], 2: ["T03", "T04"], 3: ["T05", "T06"],
    4: ["T07", "T08", "T09"], 5: ["T10", "T11"], 6: ["T12", "T13"],
    7: ["T14", "T15"], 8: ["T16", "T17"], 9: ["T18", "T19"],
    10: ["T20", "T21", "T22"],
}
OUTCOMES = {"PASS", "FAIL", "BLOCKED"}
VERDICTS = {"PERFECT", "REVISE", "BLOCKED"}


def require(condition, message):
    if not condition:
        raise ValueError(message)


def unique(pairs):
    obj = {}
    for key, value in pairs:
        require(key not in obj, f"Repeated JSON key {key}")
        obj[key] = value
    return obj


def load(path):
    require(path.is_file() and not path.is_symlink(), f"Missing or linked report {path.name}")
    return json.loads(path.read_text(encoding="utf-8"), object_pairs_hook=unique)


def text(value):
    return isinstance(value, str) and value.strip() and value == value.strip()


def check_evidence(paths, root, directory):
    require(isinstance(paths, list) and paths, "Each result needs nonempty evidence")
    for item in paths:
        require(text(item) and Path(item).is_absolute(), "Use absolute evidence paths")
        file = Path(item).resolve(strict=True)
        require(file.is_relative_to(root), "Evidence outside review evidence tree")
        require(file.is_file() and file.stat().st_size > 0, "Missing evidence or empty file")
        require(file.name not in {"vote.json", "roster.json"}, "A vote is not evidence")
        relative = file.relative_to(root).parts
        if "reviewers" in relative:
            require(file.is_relative_to(directory), "Evidence in another reviewer's directory")


def result(row, root, directory):
    require(isinstance(row, dict), "Malformed result")
    require(row.get("outcome") in OUTCOMES, "Invalid outcome")
    require(text(row.get("observations")), "Describe the observed result")
    check_evidence(row.get("evidence"), root, directory)
    return row["outcome"]


def validate_report(report, role, reviewer, frozen, root, directory):
    require(isinstance(report, dict), "Invalid report")
    fields = {"role", "reviewer_id", "candidate_digest", "environment", "tests", "challenge", "findings", "verdict"}
    require(fields <= set(report) <= fields | {"optional_ideas"}, "Unexpected or missing report fields")
    require(type(report["role"]) is int and report["role"] == role, "Wrong role")
    require(report["reviewer_id"] == reviewer, "Reviewer differs from assigned identity")
    require(report["candidate_digest"] == frozen, "Stale candidate digest")
    require(text(report["environment"]), "Missing environment")
    tests = report["tests"]
    require(isinstance(tests, list) and all(isinstance(row, dict) for row in tests), "Malformed tests")
    require(Counter(row.get("case") for row in tests) == Counter(CASES[role]),
            "Missing, duplicated or out-of-scope test case")
    outcomes = {result(row, root, directory) for row in tests}
    challenge = report["challenge"]
    require(isinstance(challenge, dict) and text(challenge.get("description")), "Missing original challenge")
    outcomes.add(result(challenge, root, directory))
    findings = report["findings"]
    require(isinstance(findings, list), "Malformed findings")
    for finding in findings:
        require(isinstance(finding, dict) and all(text(finding.get(key)) for key in ("steps", "expected", "actual")),
                "Each finding requires steps, expected and actual")
        check_evidence(finding.get("evidence"), root, directory)
    verdict = report["verdict"]
    require(verdict in VERDICTS, "Exactly one recognized verdict required")
    if verdict == "PERFECT":
        require(outcomes == {"PASS"} and not findings, "Approval with a defect or missing proof")
    elif verdict == "BLOCKED":
        require(findings and "BLOCKED" in outcomes and "FAIL" not in outcomes, "Missing blocker evidence or a failing case")
    else:
        require(findings, "Missing evidence for revision")
    return verdict


def tally(frozen, evidence, folder):
    root, folder = evidence.resolve(strict=True), folder.resolve(strict=True)
    require(folder.is_relative_to(root), "Keep the entire round under the evidence root")
    require(bool(re.fullmatch(r"[0-9a-f]{64}", frozen)), "Invalid frozen digest")
    roster = load(folder / "roster.json")
    require(roster["candidate_digest"] == frozen, "Roster belongs to a different candidate")
    people = roster["reviewers"]
    require(isinstance(people, list) and len(people) == 10, "Exactly ten roster entries required")
    require(all(type(p["role"]) is int for p in people) and {p["role"] for p in people} == set(CASES),
            "Exactly one agent for each role required")
    for field in ("reviewer_id", "agent_id"):
        require(all(text(p[field]) for p in people), "Reviewer identities are required")
        require(len({p[field].casefold() for p in people}) == 10, "Duplicate roster identity")
    directory = folder / "reviewers"
    require(directory.is_dir() and directory.resolve() == directory, "Invalid reviewer root")
    results, errors = [], []
    paths = set()
    for assigned in sorted(people, key=lambda entry: entry["role"]):
        role, reviewer = assigned["role"], assigned["reviewer_id"]
        home = directory / f"{role:02}"
        path = home / "vote.json"
        paths.add(path)
        try:
            require(home.resolve() == home, "Linked review directory")
            verdict = validate_report(load(path), role, reviewer, frozen, root, home)
            results.append({"role": role, "reviewer_id": reviewer, "verdict": verdict, "path": str(path)})
        except (KeyError, TypeError, OSError, ValueError) as problem:
            errors.append(f"Role {role} - {problem}")
    if set(directory.rglob("vote.json")) - paths:
        errors.append("Unexpected additional report")
    counts = Counter(report["verdict"] for report in results)
    return dict(candidate_digest=frozen, valid_reports=len(results), counts={k: counts[k] for k in sorted(VERDICTS)},
                reports=results, errors=errors, unanimous=counts["PERFECT"] == 10 and not errors)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--frozen", required=True, type=Path)
    parser.add_argument("--app", required=True, type=Path)
    parser.add_argument("--round", required=True, type=Path)
    parser.add_argument("--evidence", required=True, type=Path)
    args = parser.parse_args()
    try:
        frozen = candidate.check(candidate.ROOT, args.app, args.frozen)
        result_set = tally(frozen["candidate_digest"], candidate.external(args.evidence), args.round)
        print(json.dumps(result_set, indent=2))
        return 0 if result_set["unanimous"] else 1
    except (KeyError, TypeError, OSError, ValueError) as error:
        print(json.dumps(dict(unanimous=False, errors=[str(error)])))
        return 2


if __name__ == "__main__":
    raise SystemExit(main())
