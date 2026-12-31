"""End-to-end tests with real SQLite, the CLI, a scripted Codex and isolated git fixtures."""

import json
import os
from pathlib import Path
import sqlite3
import subprocess
import sys
import tempfile
import time
import unittest
import uuid

sys.path.insert(0, str(Path(__file__).resolve().parent))
from test_codex import FAKE
from test_climb import run_git

CLI = [sys.executable, "-IB", str(Path(__file__).resolve().with_name("tako-schedule"))]
EDIT = '''if scenario == "goal":
    if writable:
        Path("file.txt").write_text("simple")
        say("done")
    elif Path("A").is_dir():
        winner = "A" if Path("A/file.txt").read_text() == "simple" else "B"
        say(json.dumps(dict(winner=winner, a=None, b=None, checks=[True], evidence="Meaning preserved")))
    else:
        assert Path("file.txt").read_text() == "more complex"
        say(json.dumps(dict(method="bytes", metric="Shorter text", baseline="12 bytes",
                            paths=["file.txt"], checks=["Meaning"], search="One", holdout="Two")))
    complete()
elif scenario == "discuss":
    assert not writable
    assert str(Path.cwd()).find("tako-question-") >= 0
    say("Based on the run record")
    complete()
elif scenario == "edit":
    assert writable
    Path("size.txt").write_text("50\\n")
    say("reduced size")
    complete()
'''


class Automations(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.home = Path(tmp.name).resolve()
        self.work = self.home / "project"
        self.work.mkdir()
        (self.home / ".codex").mkdir()
        (self.home / ".codex/auth.json").write_text("{}")
        self.env = {"HOME": str(self.home), "PATH": f"{self.home}:/usr/local/bin:/usr/bin:/bin"}
        fake = self.home / "codex"
        fake.write_text(f"#!{sys.executable} -I\n" + FAKE.replace('if scenario in ("steer"', EDIT + 'if scenario in ("steer"'))
        fake.chmod(0o700)
        self.scenario = self.home / "scenario"
        self.scenario.write_text("noise")
        self.job = dict(name="speed", cwd="project", every_minutes=10, argv=[],
                        automation={"brief": "Measure first"}, timeout_seconds=30)
        self.cmd("create", data=self.job)
        self.thread = self.cmd("thread", "speed")

    def cmd(self, *args, data=None, bad=False, env=None):
        process = subprocess.run(CLI + list(args), env=env or self.env, capture_output=True, text=True,
                                 input=json.dumps(data), timeout=40)
        if bad:
            self.assertNotEqual(process.returncode, 0, process.stdout)
            return json.loads(process.stderr)["error"]
        self.assertEqual(process.returncode, 0, process.stderr)
        return json.loads(process.stdout)

    def request(self, scope, text, run_id=None):
        return dict(key=self.thread["key"], revision=self.thread["revision"], scope=scope, text=text,
                    request=str(uuid.uuid4()), run_id=run_id)

    def start(self, scenario):
        self.scenario.write_text(scenario)
        self.cmd("run", "speed")
        process = subprocess.Popen(CLI + ["serve", "--once"], env=self.env, stdout=subprocess.DEVNULL)
        self.addCleanup(process.wait, timeout=36)
        for _ in range(100):
            info = self.cmd("thread", "speed")
            if info["history"] and info["history"][0]["state"] == "running":
                self.assertTrue(info["online"])
                return process, info["history"][0]["id"]
            time.sleep(0.03)
        self.fail("No active run")

    def test_first_run_preview_is_current_and_can_be_used_only_once(self):
        before = self.thread["first_run"]
        self.assertEqual(before, self.cmd("list")["jobs"][0])
        self.assertFalse(before["enabled"])
        self.assertNotIn("argv", before)
        self.assertNotIn("automation", before)
        old = dict(action="run", control_id=before["control_id"])
        edit = dict(old, action="schedule", every_minutes=120, timeout_seconds=45)
        self.cmd("manage", "speed", data=edit)
        self.cmd("manage", "speed", data=old, bad=True)
        ready = self.cmd("thread", "speed")["first_run"]
        self.assertEqual(ready["every_minutes"], 120)
        start = dict(action="run", control_id=ready["control_id"])
        result = self.cmd("manage", "speed", data=start)
        self.assertTrue(result["queued"])
        self.assertFalse(result["enabled"])
        self.assertTrue(self.cmd("thread", "speed")["first_run"]["queued"])
        self.cmd("manage", "speed", data=start, bad=True)
        self.cmd("serve", "--once")
        self.cmd("manage", "speed", data=start, bad=True)
        finished = self.cmd("thread", "speed")
        self.assertNotIn("first_run", finished)
        self.assertEqual(len(finished["history"]), 1)
        self.assertFalse(self.cmd("list")["jobs"][0]["enabled"])

    def test_a_changed_note_invalidates_both_kinds_of_manual_start(self):
        initial = self.thread["control_id"]
        self.assertEqual(initial, self.thread["first_run"]["control_id"])
        note = self.request("next", "Keep this name")
        receipt = self.cmd("direct", "speed", data=note)
        version = self.cmd("thread", "speed")["control_id"]
        self.assertNotEqual(initial, version)
        self.cmd("manage", "speed", data=dict(action="run", control_id=initial), bad=True)
        self.assertEqual(receipt, self.cmd("direct", "speed", data=note))
        self.assertEqual(version, self.cmd("thread", "speed")["control_id"])
        self.cmd("direct", "speed", data=dict(self.request("withdraw", ""), note_id=receipt["id"]))
        old = dict(self.request("ask", "Start once"), control_id=version)
        self.assertIn("saved notes", self.cmd("direct", "speed", data=old, bad=True))
        ready = self.cmd("thread", "speed")
        self.assertFalse(ready["queued"])
        self.assertNotEqual(version, ready["control_id"])
        self.assertNotEqual(initial, ready["control_id"])
        ask = dict(old, control_id=ready["control_id"])
        first = self.cmd("direct", "speed", data=ask)
        self.assertEqual(first, self.cmd("direct", "speed", data=ask))
        self.assertTrue(self.cmd("thread", "speed")["queued"])

    def test_take_back_one_note_without_cancelling_the_run_or_replaying_it(self):
        first = self.request("ask", "Withdraw this direction")
        reserved = self.cmd("direct", "speed", data=first)
        keep = self.cmd("direct", "speed", data=self.request("next", "Only this instruction"))
        pending = self.cmd("thread", "speed")["pending_notes"]
        self.assertEqual([m["id"] for m in pending], [reserved["id"], keep["id"]])
        remove = dict(self.request("withdraw", ""), note_id=reserved["id"])
        for invalid in (True, None, 1 << 75, -1):
            self.cmd("direct", "speed", data=dict(remove, note_id=invalid), bad=True)
        receipt = self.cmd("direct", "speed", data=remove)
        self.assertEqual(self.cmd("direct", "speed", data=first), reserved)
        saved = self.cmd("thread", "speed")
        self.assertEqual(saved["pending_notes"], [pending[1]])
        self.assertTrue(saved["queued"])
        self.assertNotIn(first["text"], str(saved))
        self.cmd("serve", "--once")
        self.assertEqual(self.cmd("direct", "speed", data=remove), receipt)
        late = dict(self.request("withdraw", ""), note_id=keep["id"])
        self.assertIn("already used", self.cmd("direct", "speed", data=late, bad=True))
        self.assertEqual(self.cmd("thread", "speed")["pending_notes"], [])
        log = (self.home / "received").read_text()
        self.assertIn("Only this instruction", log)
        self.assertNotIn(first["text"], log)

    def test_delayed_instruction_cannot_cross_a_whole_timer_run(self):
        ask = dict(self.request("ask", "Start now"), after_run=0)
        receipt = self.cmd("direct", "speed", data=ask)
        self.cmd("serve", "--once")
        completed = self.cmd("thread", "speed")
        self.assertEqual(self.cmd("direct", "speed", data=ask), receipt)
        for scope in ("next", "ask", "always"):
            delayed = dict(self.request(scope, "Old context"), after_run=0)
            self.assertIn("Another run", self.cmd("direct", "speed", data=delayed, bad=True))
        fresh = self.cmd("thread", "speed")
        self.assertFalse(fresh["queued"])
        self.assertEqual(fresh["brief"], self.thread["brief"])
        self.assertEqual(fresh["events"], completed["events"])
        self.cmd("direct", "speed", data=dict(self.request("next", "Now"), after_run=fresh["history"][0]["id"]))

    def test_scopes_reconnect_and_previous_answer(self):
        edit = self.request("always", "Look at mobile only")
        self.cmd("direct", "speed", data=edit)
        self.cmd("direct", "speed", data=self.request("next", "stale"), bad=True)
        self.thread = self.cmd("thread", "speed")
        self.assertEqual(self.thread["revision"], 2)
        ask = self.request("ask", "One time only")
        response = self.cmd("direct", "speed", data=ask)
        self.assertEqual(response, self.cmd("direct", "speed", data=ask))
        self.cmd("direct", "speed", data=dict(ask, text="different"), bad=True)
        self.cmd("serve", "--once")
        self.assertEqual(self.cmd("thread", "speed")["result"], "the answer")
        self.assertEqual(response, self.cmd("direct", "speed", data=ask))
        self.assertFalse(self.cmd("thread", "speed")["queued"])
        self.cmd("run", "speed")
        self.cmd("serve", "--once")
        calls = [json.loads(line) for line in (self.home / "received").read_text().splitlines()]
        prompts = [c["params"]["input"][0]["text"] for c in calls if c.get("method") == "turn/start"]
        self.assertIn("One time only", prompts[0])
        self.assertNotIn("One time only", prompts[1])
        self.assertIn("Look at mobile only", prompts[1])
        self.assertIn("the answer", prompts[1])

    def test_one_round_trip_shows_updated_controls_and_retries_preserve_the_receipt(self):
        note = dict(self.request("next", "One instruction"), include_thread=True)
        reply = self.cmd("direct", "speed", data=note)
        thread = reply["thread"]
        self.assertEqual([n["id"] for n in thread["pending_notes"]], [reply["id"]])
        self.assertNotEqual(thread["control_id"], self.thread["control_id"])
        self.assertEqual(thread["control_id"], thread["first_run"]["control_id"])
        launch = dict(self.request("ask", "Go"), control_id=thread["control_id"], include_thread=True)
        queued = self.cmd("direct", "speed", data=launch)
        self.assertTrue(queued["thread"]["first_run"]["queued"])
        retry = self.cmd("direct", "speed", data=note)
        self.assertEqual(retry["id"], reply["id"])
        self.assertTrue(retry["thread"]["queued"])
        self.assertEqual(len(retry["thread"]["pending_notes"]), 2)
        old = self.cmd("direct", "speed", data=self.request("next", "Old CLI"))
        self.assertEqual(set(old), {"id"})

    def test_two_live_messages_and_late_steer(self):
        worker, run = self.start("early")
        self.cmd("direct", "speed", data=self.request("always", "change"), bad=True)
        self.cmd("direct", "speed", data=self.request("now", "wrong", run + 1), bad=True)
        for body in ("new plan", "refuse me"):
            receipt = self.cmd("direct", "speed", data=dict(self.request("now", body, run), include_thread=True))
            echoed = receipt["thread"]["events"][-1]
            self.assertEqual((echoed["id"], echoed["text"], echoed["state"]), (receipt["id"], body, "pending"))
        self.assertEqual(worker.wait(timeout=12), 0)
        info = self.cmd("thread", "speed", str(run))
        self.assertEqual(info["result"], "steered")
        self.assertEqual([e["state"] for e in info["events"] if e["scope"] == "now"], ["submitted", "rejected"])
        self.cmd("direct", "speed", data=self.request("now", "late", run), bad=True)

    def test_stop_terminates_worker_child_and_keeps_next(self):
        worker, run = self.start("hang")
        self.cmd("direct", "speed", data=self.request("next", "later"))
        self.cmd("direct", "speed", data=self.request("now", "first", run))
        for _ in range(100):
            if (self.home / "child").exists():
                break
            time.sleep(0.03)
        self.assertTrue((self.home / "child").exists())
        self.cmd("direct", "speed", data=self.request("stop", "", run))
        self.assertEqual(worker.wait(timeout=12), 0)
        info = self.cmd("thread", "speed")
        self.assertEqual(info["history"][0]["state"], "interrupted")
        self.assertFalse(info["stopping"])
        self.assertTrue(any(e["state"] == "pending" and e["text"] == "later" for e in info["events"]))
        self.scenario.write_text("noise")
        self.cmd("run", "speed")
        self.cmd("serve", "--once")
        self.assertIn("later", (self.home / "received").read_text())
        historic = self.cmd("thread", "speed", str(run))
        self.assertIn("Stopped", historic["result"])
        self.assertFalse(any(e["text"] == "later" for e in historic["events"]))

    def test_owner_and_recreated_job_isolation(self):
        stale = self.request("next", "private")
        other = self.home / "other"
        (other / "project").mkdir(parents=True)
        env = dict(self.env, HOME=str(other))
        self.cmd("create", data=self.job, env=env)
        self.cmd("direct", "speed", data=stale, env=env, bad=True)
        self.cmd("direct", "speed", data=stale)
        self.assertEqual(self.cmd("thread", "speed", env=env)["events"], [])
        self.cmd("remove", "speed")
        self.cmd("create", data=self.job)
        self.cmd("direct", "speed", data=stale, bad=True)

    def completed(self):
        self.cmd("run", "speed")
        self.cmd("serve", "--once")
        self.thread = self.cmd("thread", "speed")
        return self.thread["history"][0]["id"]

    def test_discussion_uses_selected_record_never_moves_timer_or_claims_saved_directions(self):
        self.cmd("direct", "speed", data=self.request("next", "Direction for that run only"))
        old = self.completed()
        edit = self.request("always", "New instructions")
        self.cmd("direct", "speed", data=edit)
        latest = self.completed()
        self.cmd("direct", "speed", data=self.request("next", "For next run only"))
        before = self.cmd("enable", "speed")
        ask = dict(self.request("question", "Explain the result", old), include_thread=True)
        self.cmd("direct", "speed", data=dict(ask, run_id=latest+1), bad=True)
        reply = self.cmd("direct", "speed", data=ask)
        qid = reply["id"]
        self.assertEqual(reply["thread"]["discussion"][-1]["id"], qid)
        self.assertEqual(reply["thread"]["run_brief"], "Measure first")
        self.assertEqual(reply["thread"]["pending_notes"], [])
        self.assertEqual(self.cmd("direct", "speed", data=ask)["id"], qid)
        self.cmd("direct", "speed", data=self.request("question", "too soon", old), bad=True)
        self.assertEqual(self.cmd("status", "speed")["job"]["question_run"], old)
        self.scenario.write_text("discuss")
        self.cmd("serve", "--once")
        after = self.cmd("status", "speed")
        self.assertEqual(before["next_at"], after["job"]["next_at"])
        self.assertEqual(before["last_run"], after["job"]["last_run"])
        self.assertEqual(len(after["history"]), 2)
        self.assertIsNone(after["job"]["question_run"])
        current = self.cmd("thread", "speed")
        self.assertEqual(current["discussion"], [])
        self.assertTrue(any(e["text"] == "For next run only" and e["state"] == "pending" for e in current["events"]))
        row = self.cmd("thread", "speed", str(old))["discussion"][0]
        self.assertEqual((row["state"], row["detail"]), ("answered", "Based on the run record"))
        config = json.loads((self.home / "launch").read_text())["config"]
        self.assertIn("shell_tool = false", config)
        self.assertIn("view_image = false", config)
        self.assertIn("goals = false", config)
        self.cmd("direct", "speed", data=self.request("question", "Tell me more", old))
        self.cmd("serve", "--once")
        prompts = [json.loads(line) for line in (self.home / "received").read_text().splitlines()]
        final = [m["params"]["input"][0]["text"] for m in prompts if m.get("method") == "turn/start"][-1]
        for expected in ["Measure first", "Explain the result", "Based on the run record", "Tell me more"]:
            self.assertIn(expected, final)
        self.assertNotIn("For next run only", final)
        self.assertIn("Direction for that run only", final)
        self.assertNotIn("New instructions", final)

    def test_discussion_cancellation_is_pinned_and_idempotent(self):
        run = self.completed()
        self.cmd("direct", "speed", data=self.request("question", "x"*2049, run), bad=True)
        ask = self.request("question", "Explain", run)
        qid = self.cmd("direct", "speed", data=ask)["id"]
        self.cmd("remove", "speed", bad=True)
        clarify = dict(self.request("clarify", "About the score", run), question_id=qid)
        self.cmd("direct", "speed", data=clarify)
        stop = dict(self.request("cancel_question", "", run), question_id=qid)
        self.cmd("direct", "speed", data=dict(stop, question_id=qid+1), bad=True)
        self.cmd("direct", "speed", data=stop)
        self.cmd("direct", "speed", data=stop)
        self.assertFalse(self.cmd("serve", "--once")["ran"])
        self.assertEqual([x["state"] for x in self.cmd("thread", "speed")["discussion"]], ["cancelled", "unconfirmed"])
        self.cmd("direct", "speed", data=self.request("question", "again", run))
        self.cmd("direct", "speed", data=dict(stop, request=str(uuid.uuid4())), bad=True)
        self.cmd("serve", "--once")  # "noise" emits a disallowed command in discussion mode
        self.assertEqual(self.cmd("thread", "speed")["discussion"][-1]["state"], "failed")

    def test_restart_never_replays_an_answer_and_settles_pending_steers(self):
        run = self.completed()
        ask = self.request("question", "what changed?", run)
        entry = self.cmd("direct", "speed", data=ask)
        self.cmd("direct", "speed", data=dict(self.request("clarify", "More", run), question_id=entry["id"]))
        with sqlite3.connect(self.home / ".tako-schedule/queue.db") as db:
            db.execute("UPDATE events SET state='answering' WHERE id=?", (entry["id"],))
        self.assertFalse(self.cmd("serve", "--once")["ran"])
        self.assertEqual(self.cmd("direct", "speed", data=ask), entry)
        result = self.cmd("thread", "speed")
        self.assertEqual([m["state"] for m in result["discussion"]], ["interrupted", "unconfirmed"])
        self.assertEqual(result["result"], "the answer")
        self.assertIsNone(self.cmd("list")["jobs"][0]["question_run"])

    def test_stopping_an_active_answer_does_not_interrupt_the_task_or_advance_history(self):
        run = self.completed()
        self.scenario.write_text("hang")
        entry = self.cmd("direct", "speed", data=self.request("question", "what changed?", run))
        worker = subprocess.Popen(CLI + ["serve", "--once"], env=self.env, stdout=subprocess.DEVNULL)
        self.addCleanup(worker.wait, timeout=15)
        for _ in range(300):
            if (self.home / "child").exists():
                break
            time.sleep(.04)
        self.assertTrue((self.home / "child").exists())
        self.cmd("direct", "speed", data=dict(self.request("cancel_question", "", run), question_id=entry["id"]))
        self.assertEqual(worker.wait(timeout=15), 0)
        result = self.cmd("thread", "speed")
        self.assertEqual(result["discussion"][0]["state"], "cancelled")
        self.assertEqual(result["history"], self.thread["history"])
        self.assertEqual(result["result"], "the answer")

    def test_discussion_accepts_live_corrections_for_the_open_answer_only(self):
        run = self.completed()
        qid = self.cmd("direct", "speed", data=self.request("question", "why?", run))["id"]
        self.scenario.write_text("steer")
        worker = subprocess.Popen(CLI + ["serve", "--once"], env=self.env, stdout=subprocess.DEVNULL)
        self.addCleanup(worker.wait, timeout=35)
        for _ in range(100):
            if self.cmd("thread", "speed")["discussion"][0]["state"] == "answering":
                break
            time.sleep(.03)
        for note in ["Only compare the mobile case", "refuse me"]:
            self.cmd("direct", "speed", data=dict(self.request("clarify", note, run), question_id=qid))
        self.assertEqual(worker.wait(timeout=12), 0)
        result = self.cmd("thread", "speed")
        self.assertEqual([x["state"] for x in result["discussion"]], ["answered", "submitted", "rejected"])
        self.assertEqual(result["discussion"][0]["detail"], "steered")
        self.assertEqual(result["result"], "the answer")
        self.cmd("direct", "speed", data=dict(self.request("clarify", "too late", run), question_id=qid), bad=True)

    def test_goal_through_worker(self):
        self.scenario.write_text("goal")
        (self.work / "file.txt").write_text("more complex")
        run_git(self.work, "init", "-q")
        run_git(self.work, "add", ".")
        run_git(self.work, "commit", "-qm", "base")
        job = dict(self.job, name="goal", automation=dict(brief="simplify", goal={"attempts": 1}))
        self.cmd("create", data=dict(job, automation=dict(job["automation"], climb={})), bad=True)
        self.cmd("create", data=job)
        self.assertEqual(self.cmd("status", "goal")["job"]["mode"], "goal")
        self.cmd("run", "goal")
        self.cmd("serve", "--once")
        info = self.cmd("thread", "goal")
        result = info["result"]
        self.assertEqual(info["timeout_seconds"], self.job["timeout_seconds"])
        self.assertEqual(info["run_brief"], "simplify")
        self.assertEqual(info["evidence"]["method"], "bytes")
        self.assertEqual(info["evidence"]["size_change"], {"before": 12, "after": 6})
        self.assertEqual(info["evidence"]["paths"], ["file.txt"])
        self.assertNotIn("goal", info["evidence"])
        self.assertIn("12 → 6 (bytes)", info["evidence"]["notes"][-1])
        self.assertNotIn("evidence", [e["scope"] for e in info["events"]])
        self.assertEqual([e["state"] for e in info["events"] if e["scope"] == "phase"],
                         ["planning", "editing", "comparing", "confirming", "review"])
        self.assertEqual(self.cmd("list")["jobs"][0]["last_run"]["goal"],
                         {"phase": "review", "attempt": 1, "limit": 1})
        self.assertEqual(info["history"][0], self.cmd("status", "goal")["job"]["last_run"])
        self.assertIn("12 → 6 (bytes)", result)
        self.assertIn("--- patch ---\n", result)
        self.assertEqual((self.work / "file.txt").read_text(), "more complex")
        calls = [json.loads(line) for line in (self.home / "received").read_text().splitlines()]
        roles = [c["params"]["sandbox"] for c in calls if c.get("method") == "thread/start"]
        self.assertEqual(roles, ["read-only", "workspace-write", "read-only", "read-only"])
        before = self.cmd("status", "goal")["job"]
        edit = dict(action="schedule", control_id=before["control_id"], every_minutes=30, timeout_seconds=3600)
        for invalid in [True, 0, 6]:
            self.cmd("manage", "goal", data=dict(edit, attempts=invalid), bad=True)
        updated = self.cmd("manage", "goal", data=dict(edit, attempts=4))
        self.assertEqual(updated["attempts"], 4)
        self.assertFalse(updated["enabled"])
        old = self.cmd("thread", "goal", str(info["history"][0]["id"]))
        self.assertEqual(old["history"], info["history"])
        self.assertEqual(old["result"], result)
        self.assertEqual(old["key"], info["key"])
        self.assertEqual(old["run_brief"], info["brief"])

    def test_climb_exports_verified_patch_without_touching_source(self):
        self.scenario.write_text("edit")
        (self.work / "size.txt").write_text("100\n")
        run_git(self.work, "init", "-q")
        run_git(self.work, "add", ".")
        run_git(self.work, "commit", "-qm", "base")
        scorer = self.home / "score"
        scorer.write_text(f"#!{sys.executable} -I\nimport json\n"
                          "print(json.dumps(dict(score=int(open('size.txt').read()),guardrails=dict(content=True))))\n")
        scorer.chmod(0o700)
        climb = dict(evaluator=str(scorer), attempts=1, paths=["size.txt"], min_gain=0.05, direction="lower")
        self.cmd("create", data=dict(self.job, name="climb", automation=dict(brief="reduce", climb=climb)))
        self.cmd("run", "climb")
        self.cmd("serve", "--once")
        result = self.cmd("thread", "climb")["result"]
        self.assertIn("--- patch ---", result)
        self.assertIn("+50", result)
        self.assertEqual((self.work / "size.txt").read_text(), "100\n")
        self.assertEqual(run_git(self.work, "status", "--porcelain"), "")


if __name__ == "__main__":
    unittest.main(verbosity=2)
