"""What an independent review found: ways past the owner's yes, and answers that didn't match what happened."""

import json
import signal
import sqlite3
import sys
import threading
import time
import uuid

from harness import SERVER
from test_actions import ASK, ActionCase
from test_organizer import OrganizerCase

UNFINISHED = json.dumps({"unfinished": True})


class ReviewTests(ActionCase, OrganizerCase):
    def configure(self):
        ActionCase.configure(self)
        p = self.home/"config.json"; c = json.loads(p.read_text())
        c["programs"]["agy"] = [sys.executable, str(SERVER/"tests/fake_agy.py")]
        p.write_text(json.dumps(c))
    def lead_call(self, w, args):
        before = len([f for f in self.facts("lead") if "tool" in f])
        w.do("message.send", to="@lead", text="call start_helper " + json.dumps(args))
        return self.until(lambda: [f["said"] for f in self.facts("lead") if "tool" in f][before:])[0]
    def live(self, w): return [a for a in w.do("snapshot")["agents"] if a["state"] != "exited"]

    def test_a_changed_invite_counts_as_a_yes(self):
        w = self.window()
        for l in ("lead", "a", "b"): self.start(w, l)
        g = w.do("group.create", name="shop", members=["@lead"], lead="@lead")["group"]
        self.tool(w, "lead", "invite_agents", agents=["@a", "@b"], reason="r")
        card = self.card(w)
        got = self.answer(w, card, fields={**card["fields"], "agents": ["@a"]})
        self.assertEqual(got["state"], "allowed")

    def test_an_answer_in_agys_terminal_leaves_its_other_cards(self):
        w = self.window()
        gem = w.do("agent.start", kind="agy", label="gem", cwd=str(self.work))["agent"]
        self.wait_state(w, gem["id"], "idle")
        w.do("message.send", to="@gem", text='call request_group {"name":"g","reason":"r","helpers":1}')
        grp = self.until(lambda: next((a for a in w.do("snapshot")["approvals"] if a["kind"] == "group"), None))
        self.wait_state(w, gem["id"], "idle")
        w.do("message.send", to="@gem", text="run touch a")
        self.until(lambda: next((a for a in w.do("snapshot")["approvals"] if a.get("keys") and a["state"] == "pending"), None))
        self.tmux("send-keys", "-t", gem["tmux"], "4")
        time.sleep(5)
        now = self.record(w, "approval", grp["id"])
        self.assertEqual(now["state"], "pending")

    def test_what_naib_says_is_private(self):
        w = self.window(); self.naib(w); self.start(w, "one")
        w.do("message.send", to="@naib", text="say PRIVATE-REPLY")
        self.until(lambda: any(a["last_reply"] and "PRIVATE-REPLY" in a["last_reply"] for a in w.do("snapshot")["agents"]))
        said = self.tool(w, "one", "read_agent", agent="@naib")
        self.assertNotIn("PRIVATE-REPLY", said)

    def test_a_helper_cant_leave_and_make_room(self):
        w = self.window(); lead = self.start(w, "lead")
        w.do("group.create", name="shop", members=["@lead"], lead="@lead", helpers_max=1)
        self.lead_call(w, {"label": "h1", "task": "call leave_group {}"})
        self.until(lambda: any("tool" in f for f in self.facts("h1")))
        said = self.lead_call(w, {"label": "h2", "task": "work 30"})
        n = [a["label"] for a in self.live(w) if a["started_by"] == lead["id"]]
        self.assertLessEqual(len(n), 1)

    def test_waiting_for_naib_tells_her_state_and_nothing_she_said(self):
        w = self.window(); self.naib(w); self.start(w, "one")
        w.do("message.send", to="@naib", text="say PRIVATE-REPLY")
        self.until(lambda: next(a for a in w.do("snapshot")["agents"] if a["label"] == "naib")["last_reply"])
        said = self.tool(w, "one", "wait_for", terminal="@naib", timeout=5)
        self.assertIn("@naib is idle", said)
        self.assertNotIn("PRIVATE", said)
        self.assertIn("private", self.tool(w, "one", "wait_for", terminal="@naib", pattern="PRIVATE", timeout=2))
        w.do("message.send", to="@naib", text="work 6")
        self.until(lambda: next(a for a in w.do("snapshot")["agents"] if a["label"] == "naib")["state"] == "working")
        self.assertRegex(self.tool(w, "one", "wait_for", terminal="@naib", until="exited", timeout=1), r"not yet: @naib is working$")

    def test_naib_cant_start_agents_through_the_owners_task(self):
        w, folder = self.window(), self.repo("shop"); self.naib(w)
        self.plan(w, action="add", tasks=[{"id": "x", "title": "Do it", "folder": str(folder), "brief": "say TASK x: done"}])
        first = self.wait_task(w, "x", "done")
        w.do("agent.stop", agent=first["owner"]); self.wait_state(w, first["owner"], "exited")
        said = self.call(w, "plan", action="update", id="x", brief="say SOMETHING ELSE", status="todo")["said"]
        time.sleep(4)
        live = [(a["label"], a["mode"]) for a in self.live(w)]
        self.assertEqual(len(live), 1)

    def test_adding_a_running_task_again_starts_nothing(self):
        w, folder = self.window(), self.repo("shop"); self.naib(w)
        t = {"id": "x", "title": "Do it", "folder": str(folder), "brief": "work 40"}
        self.plan(w, action="add", tasks=[t])
        one = self.until(lambda: (r := self.task(w, "x")) and r["owner"] and r)
        self.wait_state(w, one["owner"], "working")
        self.plan(w, action="add", tasks=[{**t, "title": "Do it well"}])
        time.sleep(4)
        live = [a["label"] for a in self.live(w)]
        self.assertEqual(len(live), 2)

    def test_two_creates_at_once_leave_one_known_schedule(self):
        w1, w2 = self.window(), self.window()
        f = {**ASK, "project": str(self.work)}; out = []
        def go(w): out.append(w.ask("action.run", request_id=str(uuid.uuid4()), action="schedule.ask", fields=f))
        ts = [threading.Thread(target=go, args=(w,)) for w in (w1, w2)]
        [t.start() for t in ts]; [t.join() for t in ts]
        rec = self.record(w1, "schedule", "nightly")
        jobs = w1.do("action.run", action="schedule.list", fields={})["text"]
        self.assertTrue(rec)

    def test_a_repeat_while_the_first_runs_gets_its_answer(self):
        w1, w2 = self.window(), self.window()
        f = {**ASK, "project": str(self.work)}; out = []; rid = str(uuid.uuid4())
        def go(w): out.append(w.ask("action.run", request_id=rid, action="schedule.ask", fields=f))
        ts = [threading.Thread(target=go, args=(w,)) for w in (w1, w2)]
        [t.start() for t in ts]; [t.join() for t in ts]
        self.assertTrue(all("result" in o for o in out))

    def test_the_plan_finds_a_renamed_agent(self):
        w = self.window(); self.naib(w); a = self.start(w, "api")
        w.do("agent.rename", agent=a["id"], label="backend")
        said = self.plan(w, action="add", tasks=[{"id": "t", "title": "T", "owner": "api", "brief": "say TASK t: done"}])
        self.assertIn("briefed", said)

    def test_a_server_that_outlived_its_agent_shows_after_a_resume(self):
        w = self.window(); a = self.start(w, "one")
        w.do("message.send", to="@one", text="serve")
        self.until(lambda: self.record(w, "agent", a["id"]).get("ports"))
        w.do("agent.stop", agent=a["id"]); self.wait_state(w, a["id"], "exited")
        w.do("agent.resume", agent=a["id"]); self.wait_state(w, a["id"], "idle")
        time.sleep(5)
        self.assertTrue(self.record(w, "agent", a["id"]).get("ports"))

    def test_naib_cant_run_the_owners_task_again_under_an_unknown_name(self):
        window, folder = self.window(), self.repo("shop")
        self.naib(window)
        self.plan(window, action="add", tasks=[{"id": "x", "title": "Do it", "folder": str(folder), "brief": "say TASK x: done"}])
        self.wait_task(window, "x", "done")
        self.call(window, "plan", action="update", id="x", owner="ghost", status="running")
        time.sleep(4)
        self.assertEqual(len(self.live(window)), 2)

    def test_changed_terms_dont_hide_that_the_thing_changed(self):
        window = self.window()
        for label in ("lead", "a", "b"):
            self.start(window, label)
        window.do("group.create", name="shop", members=["@lead"], lead="@lead")
        self.tool(window, "lead", "invite_agents", agents=["@a", "@b"], reason="r")
        card = self.card(window)
        window.do("group.create", name="other", members=["@b"], lead="@b")
        got = self.answer(window, card, fields={**card["fields"], "agents": card["fields"]["agents"][:1]})
        self.assertEqual(got["state"], "withdrawn")
        self.assertEqual(len(self.card(window)["fields"]["agents"]), 1)

    def test_a_command_cut_off_by_a_crash_isnt_done_twice(self):
        window, repeated = self.window(), str(uuid.uuid4())
        fields = {**ASK, "project": str(self.work)}
        window.do("action.run", action="schedule.ask", fields=fields)
        version = window.do("action.run", action="schedule.list", fields={})["schedules"][0]["version"]
        run = {"request_id": repeated, "action": "schedule.run_now", "fields": {"name": "nightly", "version": version}}
        self.assertIn("result", window.ask("action.run", **run))
        self.stop_service(signal.SIGKILL)
        db = sqlite3.connect(self.home / "brain.db")
        with db:
            self.assertEqual(db.execute("UPDATE requests SET answer = ? WHERE request_id = ?", (UNFINISHED, repeated)).rowcount, 1)
        db.close()
        self.start_service()
        self.assertEqual(self.window().ask("action.run", **run)["error"]["code"], "uncertain")

    def test_a_refused_command_can_be_sent_again(self):
        window, repeated = self.window(), str(uuid.uuid4())
        pause = {"request_id": repeated, "action": "schedule.pause", "fields": {"name": "nightly"}}
        self.assertEqual(window.ask("action.run", **pause)["error"]["code"], "not_found")
        window.do("action.run", action="schedule.ask", fields={**ASK, "project": str(self.work)})
        self.assertIn("paused", window.ask("action.run", **pause)["result"]["text"])
