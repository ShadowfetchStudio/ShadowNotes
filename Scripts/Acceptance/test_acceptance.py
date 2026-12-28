"""All approvals generated here are synthetic, temporary validator inputs only."""
import csv
import json
from pathlib import Path
import plistlib
import runpy
import subprocess
import tempfile
import unittest

import actions
import candidate
import journeys
import package
import results
import run
from session import Session
import votes


class SessionTests(unittest.TestCase):
    def test_inventory_distinguishes_item_commands_and_shortcuts(self):
        entries = list(actions.entries())
        self.assertEqual([key for key, _, kind, label in entries
                          if kind == "ItemListView" and label.startswith(".onDeleteCommand")], ["trash", "trash"])
        for owner, prefix, expected in [
            ("GeneralSettings", 'Button("Show Welcome Again"', "welcome"),
            ("GeneralSettings", 'Button("Add Sample Notebook"', "sample"),
            ("MainDialogs", 'Button("Delete"', "permanent"),
            ("MainDialogs", 'Button("Empty Trash"', "empty"),
            ("TrashRestoreBar", 'Button("Restore"', "trash"),
            ("NoteInfoView", 'Button("Restore"', "history"),
            ("RecoveryView", 'Button("Open Recovered Library"', "reopen"),
            ("ItemListView", 'Button("Show More"', "paging"),
            ("AgentInboxView", 'Button("Show More Suggestions"', "queue"),
            ("ItemMenu", 'Menu("Export")', "export"),
            ("ItemMenu", 'Menu("Move To")', "move"),
            ("ShadowNotesCommands", 'Button("Duplicate")', "clone"),
            ("ShadowNotesCommands", 'Button("Restore from Trash")', "trash"),
            ("ShadowNotesCommands", '}.keyboardShortcut("r",', "trash"),
            ("ShadowNotesCommands", '}.keyboardShortcut("t",', "write"),
            ("ShadowNotesCommands", 'Menu("Export Board")', "render"),
            ("StorageSettings", 'Button("Restore from Backup', "restore"),
        ]:
            with self.subTest(owner=owner, prefix=prefix):
                self.assertEqual([key for key, _, kind, label in entries
                                  if kind == owner and label.startswith(prefix)], [expected])

    def test_inventory_matches_the_current_commands_and_tests(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "Actions.tsv"
            actions.generate(path)
            with path.open(newline="") as stream:
                rows = list(csv.DictReader(stream, delimiter="\t"))
            for owner, prefix, positive, adverse in [
                ("ItemListView", ".onSubmit { model.openSearchResult()", "SearchMatchesAreVisibleInBothLayouts",
                 "RepeatedReturnWhileSearchingOpensOnceWithoutRestarting"),
                ("NoteInfoView", 'Button("Restore"', "RevisionsAreBoundedAndRestorable",
                 "RestoreEarlierVersionWaitsForUnsavedChangesInAnotherWindow"),
                ("NoteInfoView", "Button {", "BacklinksUseStructuredLinksOnly",
                 "FailedFlushKeepsBothScopeAndSelection"),
                ("RecoveryView", 'Button("Restore into New Folder', "RecoveryReopensCopiedMediaWithoutChangingFailedLibraryOrArchive",
                 "RecoveryRejectsOriginalCachesAndAliasesAndPublishesNothingOnFailure"),
            ]:
                with self.subTest(owner=owner, prefix=prefix):
                    self.assertEqual([(r["Success check"], r["Adverse or boundary check"]) for r in rows
                                      if r["Owner"] == owner and r["Entry point"].startswith(prefix)],
                                     [("test" + positive, "test" + adverse)])
            self.assertEqual(path.read_bytes(), (actions.ROOT / "Docs/Actions.tsv").read_bytes(),
                             "Review changes and regenerate the action matrix")

    def test_phase_attempts_have_distinct_logs_and_record_failures(self):
        with tempfile.TemporaryDirectory() as directory:
            session = Session.__new__(Session)
            session.out = Path(directory)
            session.journal = session.out / "events.jsonl"
            session.inputs_match = lambda: None
            session.product_matches = lambda: None
            def fail(_):
                raise RuntimeError("interrupted")
            with self.assertRaisesRegex(RuntimeError, "interrupted"):
                session.execute("build", fail)
            session.execute("build", lambda _: None)
            events = session.history()
            self.assertEqual([e["state"] for e in events], ["started", "failed", "started", "passed"])
            self.assertNotEqual(events[1]["folder"], events[3]["folder"])
            self.assertTrue(all((session.out / e["folder"]).is_dir() for e in events))


class VoteTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory(prefix="synthetic-validator-")
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name).resolve()
        self.folder = self.root / "synthetic"
        self.hash = "abcdeff0" * 8
        self.people = []
        self.records = {}
        for role, cases in votes.CASES.items():
            home = self.folder / "reviewers" / f"{role:02}"
            home.mkdir(parents=True)
            evidence = home / "proof.txt"
            evidence.write_text("TEST DATA ONLY")
            ident = f"synthetic-{role}"
            self.people.append(dict(role=role, reviewer_id=ident, agent_id=f"test-agent-{role}"))
            row = dict(outcome="PASS", observations="Synthetic match", evidence=[str(evidence)])
            self.records[role] = dict(role=role, reviewer_id=ident, candidate_digest=self.hash,
                                      environment="Synthetic fixture", tests=[dict(row, case=c) for c in cases],
                                      challenge=dict(row, description="Synthetic case"), findings=[], verdict="PERFECT")
            self.update(role)
        self.roster()

    def roster(self):
        (self.folder / "roster.json").write_text(json.dumps(dict(candidate_digest=self.hash, reviewers=self.people)))

    def update(self, role, **changes):
        self.records[role].update(changes)
        path = self.folder / "reviewers" / f"{role:02}" / "vote.json"
        path.write_text(json.dumps(self.records[role]))
        return path

    def tally(self):
        return votes.tally(self.hash, self.root, self.folder)

    def test_missing_tenth_rejected(self):
        self.update(10).unlink()
        self.assertEqual(self.tally()["counts"]["PERFECT"], 9)
        self.assertFalse(self.tally()["unanimous"])

    def test_duplicate_agent_rejected(self):
        self.people[9]["agent_id"] = self.people[4]["agent_id"]
        self.roster()
        with self.assertRaisesRegex(ValueError, "Duplicate"):
            self.tally()

    def test_duplicate_reporter_rejected(self):
        self.update(2, reviewer_id="synthetic-1")
        self.assertEqual(self.tally()["valid_reports"], 9)

    def test_stale_digest_rejected(self):
        self.update(4, candidate_digest="0" * 64)
        self.assertFalse(self.tally()["unanimous"])

    def dissent(self, role, verdict, outcome):
        record = self.records[role]
        record["tests"][0]["outcome"] = outcome
        self.update(role, verdict=verdict, findings=[dict(steps="test", expected="observed pass",
                                                        actual="no pass", evidence=record["tests"][0]["evidence"])])
        result = self.tally()
        self.assertEqual(result["errors"], [])
        self.assertEqual(result["counts"][verdict], 1)
        self.assertEqual(result["counts"]["PERFECT"], 9)
        self.assertFalse(result["unanimous"])

    def test_blocker_blocks(self):
        self.dissent(9, "BLOCKED", "BLOCKED")

    def test_dissent_blocks(self):
        self.dissent(1, "REVISE", "FAIL")

    def test_missing_evidence_stale_outcome_and_empty_challenge_rejected(self):
        self.records[5]["tests"][0]["evidence"] = [str(self.root / "absent.txt")]
        self.update(5)
        self.records[8]["tests"][0]["outcome"] = "BLOCKED"
        self.update(8)
        self.update(3, challenge={})
        self.update(6, tests=self.records[6]["tests"][:-1])
        self.update(7, findings=[{"steps": "bug", "actual": "lost", "expected": "present",
                                 "evidence": self.records[7]["tests"][0]["evidence"]}])
        self.assertEqual(self.tally()["valid_reports"], 5)

    def test_repeated_verdict_key_and_cross_reviewer_evidence_rejected(self):
        path = self.update(1)
        path.write_text(path.read_text()[:-1] + ', "verdict":"PERFECT"}')
        self.records[3]["tests"][0]["evidence"] = self.records[1]["tests"][0]["evidence"]
        self.update(3)
        self.assertEqual(self.tally()["valid_reports"], 8)

    def test_valid_unanimous_fixture(self):
        result = self.tally()
        self.assertTrue(result["unanimous"])
        self.assertEqual(result["counts"]["PERFECT"], 10)


class CandidateTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory(prefix="synthetic-digest-")
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name).resolve()
        self.repo = self.root / "source"
        self.repo.mkdir()
        self.app = self.root / "ShadowNotes.app"
        self.manifest = self.root / "frozen.json"
        self.source = self.repo / "Source.swift"
        self.source.write_text("import SwiftUI")
        self.git("init", "-q")
        self.git("add", "Source.swift")
        self.git("-c", "user.email=test@example.invalid", "-c", "user.name=Fixture",
                 "-c", "commit.gpgsign=false", "commit", "-qm", "Synthetic")
        for name in ("MacOS/ShadowNotes", "Helpers/shadownotes-agent", "Resources/event.png"):
            path = self.app / "Contents" / name
            path.parent.mkdir(parents=True)
            path.write_bytes(b"Synthetic")
        self.untracked = self.repo / "Tests.swift"
        self.untracked.write_text("import XCTest")
        self.inputs = candidate.copy_source(self.root / "fresh", self.repo)
        candidate.write(self.manifest, candidate.freeze(self.inputs, self.app))

    def git(self, *args):
        subprocess.check_call(["git", "-C", self.repo, *args])

    def check(self):
        candidate.check(self.repo, self.app, self.manifest)

    def test_tracks_untracked_and_worktree_without_hashing_evidence(self):
        self.assertEqual((self.root / "fresh/Tests.swift").read_text(), "import XCTest")
        (self.root / "evidence.txt").write_text("Review")
        self.check()
        self.untracked.write_text("test change")
        with self.assertRaises(ValueError):
            self.check()
        self.untracked.write_text("import XCTest")
        self.check()
        self.source.write_text("content change")
        with self.assertRaises(ValueError):
            self.check()

    def test_tracks_executable_modes_and_file_names(self):
        self.source.chmod(self.source.stat().st_mode ^ 0o100)
        with self.assertRaises(ValueError):
            self.check()
        self.source.chmod(self.source.stat().st_mode ^ 0o100)
        self.check()
        self.untracked.rename(self.repo / "Assets.xcassets")
        with self.assertRaises(ValueError):
            self.check()

    def test_app_helper_and_resources_invalidate(self):
        for path in self.app.rglob("*"):
            if path.is_file():
                path.write_text("Modified")
                with self.assertRaises(ValueError):
                    self.check()
                path.write_bytes(b"Synthetic")
                self.check()

    def test_refuse_candidate_output_and_link(self):
        with self.assertRaises(ValueError):
            candidate.external(self.repo / "votes", self.repo)
        (self.repo / "link").symlink_to(self.root / "frozen.json")
        with self.assertRaises(ValueError):
            candidate.source(self.repo)


class ResultTests(unittest.TestCase):
    def test_release_name_uses_exported_bundle_version(self):
        release_name = runpy.run_path(str(actions.ROOT / "Scripts/certify.py"))["release_name"]
        info = self.root / "Contents/Info.plist"
        info.parent.mkdir()
        for version in ("1.1.0", "1.1.1"):
            info.write_bytes(plistlib.dumps(dict(CFBundleShortVersionString=version, CFBundleVersion="4"),
                                            fmt=plistlib.FMT_BINARY))
            self.assertEqual(release_name(self.root), f"ShadowNotes-{version}-macOS.zip")
        for version in (None, "", 4, "1.2.3.4", "../1.2", "$(MARKETING_VERSION)"):
            metadata = {} if version is None else dict(CFBundleShortVersionString=version)
            info.write_bytes(plistlib.dumps(metadata))
            with self.subTest(metadata=metadata), self.assertRaises(ValueError):
                release_name(self.root)

    def test_repeated_core_must_be_complete_and_consecutive(self):
        history = []
        for index, phase in enumerate(run.PHASES[:-1]):
            for state in ["started", "passed"]:
                history.append(dict(phase=phase, state=state, folder=f"{index}-{phase}"))
        self.assertEqual(len(set(run.verify_phases(history))), 2)
        for phase in ("ui", "core", "soak"):
            for state in ("started", "passed", "failed"):
                with self.subTest(early=phase, state=state), self.assertRaises(RuntimeError):
                    run.verify_phases(history[:4] + [dict(phase=phase, state=state, folder="early")] + history[4:])
        # A failed UI retry after measurement does not contaminate the timing.
        self.assertEqual(run.verify_phases(history[:6] + [dict(phase="ui", state="failed", folder="retry")] + history[6:]),
                         run.verify_phases(history))
        for index in (0, 2, 4, 6, 10):
            reordered = history.copy()
            reordered[index:index + 4] = history[index + 2:index + 4] + history[index:index + 2]
            with self.subTest(reordered=index), self.assertRaises(RuntimeError):
                run.verify_phases(reordered)
        for truncated in (history[:-2] + history[-1:], history[:4] + history[6:] + history[4:6]):
            with self.assertRaises(RuntimeError):
                run.verify_phases(truncated)
        for phase in ("build", "smoke", "measure", "ui", "soak"):
            with self.subTest(missing=phase), self.assertRaises(RuntimeError):
                run.verify_phases([row for row in history if row["phase"] != phase])
        second = next(i for i, row in enumerate(history) if row["folder"] == run.verify_phases(history)[1])
        for state in ("failed", "started"):
            with self.subTest(interruption=state), self.assertRaises(RuntimeError):
                run.verify_phases(history[:second] + [dict(phase="core",state=state,folder="interrupted")] + history[second:])
        for states in (["started"], ["started", "passed"], ["started", "failed"]):
            interleaved = [dict(phase="soak", state=s, folder="premature") for s in states]
            with self.subTest(states=states), self.assertRaises(RuntimeError):
                run.verify_phases(history[:second] + interleaved + history[second:])
        for folder in ("wrong", history[second - 1]["folder"]):
            altered = [dict(row) for row in history]
            altered[second]["folder"] = folder
            if folder != "wrong":
                altered[second + 1]["folder"] = folder
            with self.subTest(folder=folder), self.assertRaises(RuntimeError):
                run.verify_phases(altered)
        # A fresh adjacent pair is sufficient. Commands and the active freeze are normal journal entries.
        resumed = history[:second] + [dict(phase="soak", state="started", folder="abandoned")]
        resumed.extend([dict(phase="core", state=s, folder="retry") for s in ("started", "passed")])
        resumed += [dict(command="log", state="exited")] + history[second:]
        resumed.append(dict(phase="freeze", state="started", folder="current"))
        self.assertEqual(run.verify_phases(resumed), ["retry", history[second]["folder"]])

    def test_missing_soak_time_and_missing_reopen_data_are_fatal(self):
        log = self.root / "ui.log"
        log.write_text("SNVERIFY notes=2 boards=1 bodies=2 cards=1\n")
        rows = [dict(pid=1, elapsedMs=n * 1800000, cycle=n, notes=n+1, boards=n, rssBytes=12345+n)
                for n in range(2)]
        path = self.root / "resources.jsonl"
        path.write_text("\n".join(json.dumps(row) for row in rows))
        with self.assertRaises(RuntimeError):
            journeys.health(self.root, 1801)
        self.assertEqual(journeys.health(self.root, 1800)["growthBytes"], 1)
        log.write_text("SNVERIFY notes=2 boards=1 bodies=1 cards=1\n")
        with self.assertRaises(RuntimeError):
            journeys.health(self.root, 1800)

    def test_pinned_local_release_rights(self):
        self.assertEqual(package.APP_RIGHTS, {"com.apple.security.device.audio-input": True})
        self.assertEqual(package.HELPER_RIGHTS, {
            "com.apple.application-identifier": "studio.shadowfetch.ShadowNotes.agent-helper"
        })

    def setUp(self):
        home = tempfile.TemporaryDirectory(prefix="synthetic-results-")
        self.addCleanup(home.cleanup)
        self.root = Path(home.name) / "Fixture"
        self.root.mkdir()
        self.case = "Fixture.DemoTests/testSample"
        self.text = ("Test Case '-[Fixture.DemoTests testSample]' started.\n"
                     "Test Case '-[Fixture.DemoTests testSample]' passed (0.01 seconds).\n"
                     "  Executed 1 test, with 0 failures (0 unexpected) in 0.01 (0.01) seconds\n")

    def problems(self, body, **opts):
        path = self.root / "tests.log"
        path.write_text(body)
        return results.inspect_log(path, [self.case], **opts)["problems"]

    def test_actual_case_and_nested_helper(self):
        (self.root / "a.swift").write_text(
            "final class DemoTests: XCTestCase {\n    final class Nested {}\n    func testSample() throws {}\n}\n")
        self.assertEqual(results.methods(self.root), {self.case})
        self.assertFalse(self.problems(self.text))

    def test_missing_or_duplicate_case_or_missing_summary_rejected(self):
        for body in ("", self.text + self.text, self.text.replace("testSample", "testDifferent"),
                     self.text.partition("  Executed")[0], self.text.replace("1 test", "0 tests"),
                     self.text.replace("started", "wasn't run")):
            with self.subTest(body=body):
                self.assertTrue(self.problems(body))

    def test_skip_or_failure_rejected_even_when_counted(self):
        self.assertTrue(self.problems(self.text.replace("passed", "skipped").replace(
            "with 0", "with 1 test skipped and 0")))
        self.assertTrue(self.problems(self.text.replace("passed", "failed").replace("0 failures", "1 failure")))

    def test_must_match_framework_and_process_exit(self):
        path = self.root / "report.json"
        row = dict(totalTestCount=1, passedTests=1, failedTests=0, skippedTests=0, expectedFailures=0)
        path.write_text(json.dumps(row))
        self.assertTrue(self.problems(self.text, ui_summary=path))
        success = self.text + "** TEST SUCCEEDED **\n"
        self.assertFalse(self.problems(success, ui_summary=path))
        path.write_text(json.dumps(dict(row, expectedFailures=1)))
        self.assertTrue(self.problems(success, ui_summary=path))


if __name__ == "__main__":
    unittest.main(verbosity=2)
