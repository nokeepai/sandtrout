"""Rehearse goal discovery, comparison and export with real Git and offline agent doubles."""
import json
import sqlite3
from pathlib import Path
import sys
import tempfile
import time
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parent))
import tako_goal as goal
import tako_automation as automation
from test_climb import run_git


PLAN = dict(metric="Reduce file size", method="bytes", baseline="Observe the project",
            checks=["Keep both rules"], paths=["site.css"], search="Desktop", holdout="Narrow display")


class Goals(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        self.root = Path(scratch.name)
        (self.root / "site.css").write_text("p { color: red; }\na { color: red; }\n")
        (self.root / "private").write_text("untouched")
        run_git(self.root, "init", "-q")
        run_git(self.root, "add", ".")
        run_git(self.root, "commit", "-qm", "base")
        self.calls, self.events, self.sides, self.phases = [], [], [], []
        self.plan = dict(PLAN)
        self.regression = self.unsafe = self.moved = self.noop = self.cancelled = False

    def agent(self, folder, prompt, role):
        self.assertNotEqual(folder, self.root)
        self.calls.append(role)
        if role == "planner":
            self.assertTrue((folder / "site.css").is_file())
            return json.dumps(self.plan)
        if role == "editor":
            self.assertNotIn("Narrow display", prompt)
            if self.unsafe:
                (folder / "private").write_text("changed")
            if not self.noop:
                (folder / "site.css").write_text("p,a{color:red}\n")
            return "Claim victory"
        self.assertEqual(role, "reviewer")
        self.assertEqual(sorted(p.name for p in folder.iterdir()), ["A", "B"])
        self.assertNotIn("Claim victory", prompt)
        sizes = [(folder / name / "site.css").stat().st_size for name in "AB"]
        winner = "AB"[sizes.index(min(sizes))]
        self.sides.append(winner)
        final = "Narrow display" in prompt
        if final and self.moved:
            (self.root / "private").write_text("concurrent work")
        checks = [not (final and self.regression)]
        return json.dumps(dict(winner=winner, a=None, b=None, checks=checks, evidence="Both rules preserved"))

    def run_goal(self, attempts=1):
        self.proofs = []
        def check():
            if self.cancelled:
                raise RuntimeError("Stopped")
        return goal.pursue(self.root, "Reduce size", dict(attempts=attempts), time.monotonic() + 60,
                           self.agent, check, self.events.append,
                           stage=lambda phase, number, text: self.phases.append(phase),
                           evidence=self.proofs.append)

    def test_export_replays_but_source_untouched(self):
        report = self.run_goal()
        self.assertEqual(self.calls, ["planner", "editor", "reviewer", "reviewer"])
        self.assertEqual(set(self.sides), {"A", "B"})
        self.assertIn("→ 15 (bytes)", report)
        self.assertEqual(self.proofs[-1]["size_change"], {"before": 36, "after": 15})
        self.assertTrue(all("size_change" not in item for item in self.proofs[:-1]))
        self.assertIn("+p,a{color:red}", report)
        self.assertEqual(run_git(self.root, "status", "--porcelain"), "")
        self.assertFalse((self.root / ".git/refs/heads/climb").exists())

    def test_a_later_failure_keeps_an_accepted_change(self):
        plain = self.agent
        def limited(folder, prompt, role):
            if role == "editor" and self.calls.count("editor"):
                self.calls.append(role)
                raise RuntimeError("Usage limit reached")
            return plain(folder, prompt, role)
        self.agent = limited
        report = self.run_goal(3)
        self.assertIn("+p,a{color:red}", report)
        self.assertIn("Attempt failed: Usage limit reached", report)
        self.calls.clear()
        self.agent = lambda f, p, r: limited(f, p, r) if self.calls.append("editor") is None else None
        with self.assertRaisesRegex(RuntimeError, "Usage limit"):
            self.run_goal(3)

    def test_a_reply_in_a_code_block_is_read(self):
        reply = json.dumps(PLAN)
        self.assertEqual(goal.plan_for(f"```json\n{reply}\n```\n"), PLAN)
        for wrong in (f"Here it is:\n```json\n{reply}\n```", f"```json\n{reply}\n```\n```json\n{reply}\n```"):
            with self.assertRaises(RuntimeError):
                goal.plan_for(wrong)

    def test_blocked_stops_before_writes(self):
        self.plan = {"blocked": "Need mobile traces"}
        result = self.run_goal()
        self.assertIn("Need mobile traces", result)
        self.assertEqual(self.phases, ["planning", "blocked"])
        self.assertEqual(self.calls, ["planner"])

    def test_attempt_limit_and_untrusted_input(self):
        for config in [None, {}, {"attempts": True}, {"attempts": 0}, {"attempts": 6},
                       {"attempts": 1, "command": "true"}]:
            with self.assertRaises(ValueError):
                goal.validate(config)
        for value in [dict(paths=["../oops"]), dict(paths=[".env"]), dict(checks=[]),
                      dict(paths=["."]), dict(search="narrow DISPLAY"), dict(method="script"),
                      dict(metric="--- patch ---"), dict(execute="true")]:
            with self.assertRaises(RuntimeError):
                goal.plan_for(json.dumps(dict(PLAN, **value)))
        with self.assertRaises(RuntimeError):
            goal.plan_for('{"blocked":"a","blocked":"b"}')

    def test_scope_and_misses(self):
        self.unsafe = True
        result = self.run_goal(5)
        self.assertNotIn("--- patch ---", result)
        self.assertIn("forbidden path", result)
        self.assertEqual(self.calls, ["planner", "editor", "editor"])

    def test_fresh_check_can_veto(self):
        self.regression = True
        report = self.run_goal()
        self.assertIn("Checks did not pass", report)
        self.assertEqual(self.phases[-2:], ["confirming", "unchanged"])
        self.assertNotIn("size_change", self.proofs[-1])
        self.assertNotIn("--- patch ---", report)

    def test_last_correction_vetoes_an_older_winner_even_when_second_edit_fails(self):
        accepted = []
        note = "Keep the selectors separate"

        def agent(folder, prompt, role):
            reply = self.agent(folder, prompt, role)
            if role == "editor" and self.calls.count("editor") == 2:
                accepted.append(note)
            if role == "reviewer":
                info = json.loads(prompt[len(goal.REVIEWER):])
                if info["case"] == PLAN["search"]:
                    self.assertNotIn("owner_directions", info)
                else:
                    self.assertEqual(info["owner_directions"], [note])
                    self.assertEqual(info["checks"][:-1], PLAN["checks"])
                    self.assertEqual(info["method"], PLAN["method"])
                    self.assertEqual(info["paths"], PLAN["paths"])
                    verdict = json.loads(reply)
                    verdict.update(checks=[True, False], evidence="The winner merged both selectors")
                    return json.dumps(verdict)
            return reply

        report = goal.pursue(self.root, "Reduce size", dict(attempts=2), time.monotonic() + 60,
                              agent, lambda: None, self.events.append, directions=lambda: list(accepted))
        self.assertEqual(self.calls, ["planner", "editor", "reviewer", "editor", "reviewer"])
        self.assertIn("Final check with 1 accepted direction", report)
        self.assertIn("Checks did not pass", report)
        self.assertNotIn(note, report)
        self.assertNotIn("--- patch ---", report)
        self.assertEqual(run_git(self.root, "status", "--porcelain"), "")

    def test_live_direction_check_must_be_present_even_on_a_size_win(self):
        plan = dict(PLAN, goal="Simplify")
        inputs = goal.review_criteria(plan, "search", ["Leave focus visible"])
        self.assertEqual(len(plan["checks"]), 1)
        verdict = dict(winner="B", a=None, b=None, checks=[True], evidence="Smaller")
        with self.assertRaises(RuntimeError):
            goal.decision(json.dumps(verdict), inputs, "B", [34, 23])
        verdict["checks"].append(True)
        self.assertTrue(goal.decision(json.dumps(verdict), inputs, "B", [34, 23])[0])

    def test_review_labels_subjective_result(self):
        self.plan.update(method="review", metric="Prefer simpler CSS")
        self.assertIn("Agent judgment", self.run_goal())
        self.assertNotIn("size_change", self.proofs[-1])

    def test_gzip_measured_by_host(self):
        self.plan.update(method="gzip")
        self.assertIn("gzip bytes", self.run_goal())
        change = self.proofs[-1]["size_change"]
        self.assertGreater(change["before"], change["after"])

    def test_missing_file(self):
        self.plan.update(paths=["absent"])
        with self.assertRaisesRegex(RuntimeError, "missing"):
            self.run_goal()
        self.assertEqual(self.calls, ["planner"])

    def test_no_changes(self):
        self.noop = True
        self.assertNotIn("--- patch ---", self.run_goal())
        self.assertEqual(self.calls, ["planner", "editor"])

    def test_stop_and_concurrent_edit(self):
        self.cancelled = True
        with self.assertRaisesRegex(RuntimeError, "Stopped"):
            self.run_goal()
        self.assertFalse(self.calls)
        self.cancelled = False
        self.moved = True
        with self.assertRaisesRegex(RuntimeError, "uncommitted"):
            self.run_goal()

    def test_agent_prose_and_incomplete_runs_cannot_announce_a_winner(self):
        db = sqlite3.connect(":memory:")
        self.addCleanup(db.close)
        automation.migrate(db)
        automation.event(db, "demo", 1, "progress", "Ready for review", "review")
        self.assertIsNone(automation.goal_phase(db, 1, "succeeded"))
        data = dict(phase="review", attempt=1, limit=3)
        automation.event(db, "demo", 1, "phase", "Done", "review", payload=json.dumps(data))
        for status in ("running", "failed", "timed_out", "interrupted"):
            self.assertIsNone(automation.goal_phase(db, 1, status))
        self.assertEqual(automation.goal_phase(db, 1, "succeeded"), data)

    def test_directions_follow_only_this_run(self):
        db = sqlite3.connect(":memory:")
        self.addCleanup(db.close)
        automation.migrate(db)
        for run, scope, state, text in [(1, "now", "submitted", "Preserve layout"),
                                        (1, "now", "rejected", "old"),
                                        (1, "next", "claimed", "once"),
                                        (2, "now", "submitted", "other")]:
            automation.event(db, "job", run, scope, text, state)
        carry = automation.with_guidance(db, 1, "goal")
        self.assertIn("Preserve layout", carry)
        for omitted in ("old", "once", "other"):
            self.assertNotIn(omitted, carry)

    def test_reviewer_must_back_decision(self):
        def passed(**changes):
            row = dict(winner="A", a=3, b=2, checks=[True], evidence="Rules checked")
            row.update(changes)
            return goal.decision(json.dumps(row), dict(PLAN, method="higher"), "A", None)[0]
        self.assertTrue(passed())
        for change in [dict(a=2), dict(a=True), dict(a=None), dict(winner="B"), dict(a=float("inf")),
                       dict(checks=[False]), dict(winner="tie")]:
            self.assertFalse(passed(**change))
        for change in [dict(checks=[]), dict(checks=[1]), dict(evidence=""), dict(evidence="--- patch ---")]:
            with self.assertRaises(RuntimeError):
                passed(**change)


if __name__ == "__main__":
    unittest.main(verbosity=2)
