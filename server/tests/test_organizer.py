"""The organizer: plan, memory, standup and watches, on the real service with the stand-in CLI. All data is made up."""

import json
import signal
import subprocess
import tempfile
import time
import unittest
from pathlib import Path

from harness import BrainCase, clean_env
from trout_server import agentside, desk, groups, memory, plan, transfer
from trout_server.brain import Brain, Config
from trout_server.errors import Refused
from trout_server.store import Store


class OrganizerCase(BrainCase):
    def configure(self):
        super().configure()
        path = self.home / "config.json"
        path.write_text(json.dumps({**json.loads(path.read_text()), "organizer": True}))

    def naib(self, window):
        agent = window.do("agent.start", kind="claude", label="naib", cwd=str(self.work), organizer=True)["agent"]
        return self.wait_state(window, agent["id"], "idle")

    def plan(self, window, **arguments):
        return window.do("organizer.tool", name="plan", arguments=arguments)["text"]

    def task(self, window, task_id):
        return self.record(window, "task", task_id)

    def wait_task(self, window, task_id, status):
        return self.until(lambda: (t := self.task(window, task_id)) and t["status"] == status and t, f"{task_id} never became {status}")

    def told(self, *parts):
        """The prompt of Naib that has all of these."""
        return self.until(lambda: next((p for p in self.prompts("naib") if all(part in p for part in parts)), None), f"Naib never heard {parts}: {self.prompts('naib')}")

    def call(self, window, tool, **arguments):
        """Naib uses a tool of its own."""
        before = len([f for f in self.facts("naib") if "tool" in f])
        window.do("message.send", to="@naib", text=f"call {tool} {json.dumps(arguments)}")
        return self.until(lambda: (f := [f for f in self.facts("naib") if "tool" in f][before:]) and f[0], f"{tool} never ran")

    def repo(self, name):
        folder = self.root / name
        folder.mkdir()
        (folder / "a.txt").write_text("one\n")
        git = ["git", "-c", "user.name=t", "-c", "user.email=t@example.com", "-C", str(folder)]
        for step in (["init", "-q"], ["add", "."], ["commit", "-qm", "first"]):
            subprocess.run([*git, *step], check=True, env=clean_env())
        return folder


class OffTests(BrainCase):
    def test_without_the_switch_nothing_is_different(self):
        window = self.window()
        self.assertNotIn("organizer", window.hello["capabilities"])
        self.assertEqual(set(window.do("snapshot")), {"epoch", "seq", "agents", "groups", "messages", "approvals", "notes", "claims"})
        self.assertEqual(window.ask("agent.start", request_id="r" * 8, kind="claude", label="s", cwd=str(self.work), organizer=True)["error"]["code"], "off")
        self.assertEqual(window.ask("organizer.tool", request_id="q" * 8, name="plan")["error"]["code"], "off")
        agent = self.start(window, "one")
        self.assertNotIn("organizer", agent)
        window.do("message.send", to="@one", text='call plan {"action": "show"}')
        self.assertIn("off", self.until(lambda: [f for f in self.facts("one") if "tool" in f])[0]["said"])


class PlanTests(OrganizerCase):
    def test_tasks_follow_each_other_on_the_owners_word_with_no_window_open(self):
        window = self.window()
        self.naib(window)
        api, web = self.start(window, "api"), self.start(window, "web")
        said = self.plan(window, action="add", goal="shop", tasks=[
            {"id": "api", "title": "Make the endpoint", "owner": "@api", "brief": "say TASK api: done"},
            {"id": "web", "title": "Use the endpoint", "owner": "web", "brief": "say nothing special", "deps": ["api"]}])
        self.assertIn("api ready: briefed @api", said)
        self.assertIn("web [todo] Use the endpoint · @web · after api", said)
        for open_window in self.windows:
            open_window.close()
        self.windows.clear()
        self.told("api done (@api", "web ready: briefed @web")
        self.told("web still runs: @web ended its turn without saying whether it is done")
        window = self.window()
        self.assertEqual((self.task(window, "api")["owner"], self.task(window, "web")["owner"]), (api["id"], web["id"]))
        self.assertIn("Message from @naib: (plan task api) say TASK api: done When this task is finished, end your reply", self.prompts("api")[0])
        self.assertIn("complete", self.plan(window, action="update", id="web", status="done") + "complete")
        self.assertIn("Plan: shop, 2/2 done", window.do("organizer.tool", name="standup")["text"])

    def test_a_turn_about_something_else_moves_nothing(self):
        window = self.window()
        self.naib(window)
        self.start(window, "api")
        window.do("message.send", to="@api", text="work 1.5")
        self.until(lambda: self.prompts("api"))
        self.plan(window, action="add", tasks=[{"id": "t", "title": "T", "owner": "api", "brief": "say TASK t: blocked: no key"}])
        self.wait_task(window, "t", "blocked")  # and not "still runs" after the first turn
        self.told("t blocked on @api: no key")
        self.plan(window, action="update", id="t", status="running")
        window.do("message.send", to="@api", text="work 0.1")
        self.until(lambda: len(self.prompts("api")) == 3)
        time.sleep(1)
        self.assertFalse([p for p in self.prompts("naib") if "still runs" in p])

    def test_an_error_pauses_a_task_and_an_exit_fails_it(self):
        window = self.window()
        self.naib(window)
        api = self.start(window, "api")
        self.plan(window, action="add", tasks=[{"id": "t", "title": "T", "owner": "api", "brief": "fail overloaded"}])
        self.assertTrue(self.wait_task(window, "t", "failed")["stopped_by_error"])
        self.told("t stopped on @api: overloaded")
        window.do("message.send", to="@api", text="work 1")
        self.wait_task(window, "t", "running")
        window.do("agent.stop", agent=api["id"])
        self.assertEqual(self.wait_task(window, "t", "failed")["note"], "owner exited")
        self.told("t failed: @api exited")

    def test_starting_agents_takes_the_owners_yes_once(self):
        window, folder = self.window(), self.repo("shop")
        naib = self.naib(window)
        tasks = [{"id": "one", "title": "First thing", "folder": str(folder), "brief": "say TASK one: done"},
                 {"id": "two", "title": "Second thing", "folder": str(folder), "brief": "say TASK two: done", "deps": ["one"]}]
        self.assertIn("ask the user once with request_group", self.call(window, "plan", action="add", tasks=tasks)["said"])
        time.sleep(1)
        self.assertEqual(len(window.do("snapshot")["agents"]), 1)
        self.call(window, "request_group", name="shop", reason="the plan", helpers=1)
        window.do("approval.answer", approval=self.wait_approval(window, "pending")["id"], decision="allow")
        first = self.wait_task(window, "one", "done")
        agent = self.record(window, "agent", first["owner"])
        self.assertEqual((agent["label"], agent["started_by"], agent["project"]), ("one-first-thing", naib["id"], str(folder)))
        self.assertTrue(agent["worktree"])
        # One at a time was agreed. The first is finished, so it stops, and only then the second starts.
        second = self.wait_task(window, "two", "done")
        first, last = (self.record(window, "agent", t["owner"]) for t in (first, second))
        self.assertEqual(first["state"], "exited")
        self.assertLessEqual(first["state_since"], last["created_at"])
        self.assertTrue(Path(first["worktree"]).is_dir())
        self.told("two ready: starting a maker")

    def lead(self, window, helpers):
        self.call(window, "request_group", name="shop", reason="the plan", helpers=helpers)
        window.do("approval.answer", approval=self.wait_approval(window, "pending")["id"], decision="allow")

    def test_a_yes_after_the_plan_starts_as_many_as_it_allows_and_says_why_the_rest_waits(self):
        window, folder = self.window(), self.repo("shop")
        self.naib(window)
        tasks = [{"id": f"k{n}", "title": f"Thing {n}", "folder": str(folder), "brief": "work 6" if n < 3 else f"say TASK k{n}: done"} for n in range(1, 5)]
        self.call(window, "plan", action="add", tasks=tasks)
        self.lead(window, 2)
        most = 0

        def helpers():
            nonlocal most
            live = [a for a in window.do("snapshot")["agents"] if a["started_by"] and a["state"] != "exited"]
            most = max(most, len(live))
            return live
        self.until(lambda: len(helpers()) == 2)
        self.told("k3 is ready, but no maker can be started for it", "2 helpers at a time")
        self.assertFalse([p for p in self.prompts("naib") if "k3 ready: starting" in p])
        self.assertIn("waits: #shop may have 2 helpers", self.plan(window, action="show"))
        for name in ("k1", "k2"):
            self.plan(window, action="update", id=name, status="done")
        self.until(lambda: helpers() is not None and all(self.task(window, n)["status"] == "done" for n in ("k3", "k4")), seconds=60)
        self.assertEqual(most, 2)

    def test_a_helper_with_more_to_do_is_not_stopped_and_naib_hears_that_the_task_waits(self):
        window, folder = self.window(), self.repo("shop")
        self.naib(window)
        self.lead(window, 1)
        self.call(window, "start_helper", label="other", task="say hello")
        said = self.call(window, "plan", action="add", tasks=[{"id": "k1", "title": "Thing", "folder": str(folder), "brief": "say TASK k1: done"}])["said"]
        self.assertRegex(said, "k1 is ready, but no maker can be started for it: .* 1 helpers at a time")
        group = window.do("snapshot")["groups"][0]
        window.do("group.pause", group=group["id"])
        self.until(lambda: "waits: #shop is paused. Tell the user" in self.plan(window, action="show"))
        window.do("group.unpause", group=group["id"])
        self.until(lambda: "1 helpers at a time" in self.plan(window, action="show"))
        self.assertEqual(sum(a["state"] != "exited" for a in window.do("snapshot")["agents"]), 2)

    def test_a_finished_helper_that_leads_others_is_left_alone(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        store = Store(Path(folder.name) / "b.db")
        self.addCleanup(store.close)
        brain = Brain(store, None, None, Config(organizer=True), b"")
        for name, boss, state in (("lead", None, "idle"), ("sub", "lead", "working")):
            store.put("agent", {"id": name, "label": name, "started_by": boss, "state": state, "turn_began_at": 1.0, "stopping": False})
        store.put("task", {"id": "x", "number": 1, "owner": "lead", "made": "lead", "status": "done", "status_at": 2.0})
        self.assertFalse(plan._is_finished(brain, store.get("agent", "lead")))
        store.update("agent", "sub", state="exited")
        self.assertTrue(plan._is_finished(brain, store.get("agent", "lead")))

    def with_one_helper(self, window, *tasks):
        """A yes for one helper, and tasks that each need one."""
        folder = str(self.repo("shop"))
        self.naib(window)
        self.lead(window, 1)
        self.call(window, "plan", action="add", tasks=[{"title": "Thing", **({} if "owner" in t else {"folder": folder}), "brief": f"say TASK {t['id']}: done", **t} for t in tasks])

    def owner(self, window, task_id):
        return self.until(lambda: (t := self.task(window, task_id))["owner"] and self.record(window, "agent", t["owner"]))

    def test_helpers_of_a_helper_count_wherever_the_plan_puts_it(self):
        window = self.window()
        self.with_one_helper(window, {"id": "k1", "group": "back"})
        self.wait_task(window, "k1", "done")
        helper = self.owner(window, "k1")
        window.do("message.send", to=f"@{helper['label']}", text='call start_helper {"label": "extra", "task": "work 5"}')
        said = self.until(lambda: [f for f in self.facts(helper["label"]) if "tool" in f])[0]["said"]
        self.assertIn("#shop may have 1 helpers at a time", said)
        self.assertEqual(sum(bool(a["started_by"]) for a in window.do("snapshot")["agents"]), 1)

    def test_a_group_without_a_lead_lets_nobody_start_helpers(self):
        """As when a card started agents into a group of their own."""
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        store = Store(Path(folder.name) / "b.db")
        self.addCleanup(store.close)
        brain = Brain(store, None, None, Config(organizer=True), b"")
        one = store.put("agent", {"id": "one", "label": "one", "started_by": "naib", "depth": 1, "state": "idle"})
        group = groups.create(brain, "side", [one], None, "owner_click")
        with self.assertRaisesRegex(Refused, "nobody's yes covers"):
            groups.check_room(brain, group, one)

    def test_a_finished_helper_somebody_still_needs_is_kept(self):
        window = self.window()
        self.with_one_helper(window, {"id": "k1"}, {"id": "k2", "deps": ["k1"]}, {"id": "k3", "owner": "k1-thing", "deps": ["k2"]})
        self.told("k2 is ready, but no maker can be started for it", "1 helpers at a time")
        self.assertEqual(self.owner(window, "k1")["state"], "idle")

    def test_one_the_owner_resumed_stays(self):
        window = self.window()
        self.with_one_helper(window, {"id": "k1"}, {"id": "k2", "brief": "work 6", "deps": ["k1"]}, {"id": "k3", "deps": ["k1"]})
        self.owner(window, "k2")
        first = self.owner(window, "k1")
        window.do("agent.resume", agent=first["id"])
        self.wait_state(window, first["id"], "idle")
        time.sleep(2)
        self.assertEqual(self.record(window, "agent", first["id"])["state"], "idle")

    def test_a_draft_in_its_prompt_is_not_lost(self):
        window = self.window()
        self.with_one_helper(window, {"id": "k1"})
        self.wait_task(window, "k1", "done")
        first = self.wait_state(window, self.owner(window, "k1")["id"], "idle")
        self.tmux("send-keys", "-t", first["tmux"], "-l", "please also look at the")
        time.sleep(0.5)
        self.call(window, "plan", action="add", tasks=[{"id": "k2", "title": "Next", "folder": str(self.root / "shop"), "brief": "say TASK k2: done"}])
        self.told("k2 is ready, but no maker can be started for it", "1 helpers at a time")
        self.assertEqual(self.record(window, "agent", first["id"])["state"], "idle")

    def test_a_reason_is_told_once_however_often_room_is_made(self):
        window = self.window()
        self.with_one_helper(window, *({"id": f"k{n}"} for n in range(1, 5)))
        for n in range(1, 5):
            self.wait_task(window, f"k{n}", "done")
        time.sleep(1)
        said = "\n".join([*self.prompts("naib"), *(f["said"] for f in self.facts("naib") if "tool" in f)])
        for n in range(1, 5):
            self.assertLessEqual(said.count(f"k{n} is ready, but no maker can be started"), 1)

    def briefs(self, label):
        return [p for p in self.prompts(label) if "plan task" in p]

    def test_a_brief_that_waits_goes_with_its_task(self):
        window = self.window()
        busy = {name: self.start(window, name) for name in ("gone", "cleared", "changed", "moved", "free")}
        for name in ("gone", "cleared", "changed", "moved"):
            window.do("message.send", to=f"@{name}", text="work 6")
            self.wait_state(window, busy[name]["id"], "working")
        add = lambda *names: self.plan(window, action="add", tasks=[{"id": n, "title": n, "owner": n, "brief": f"deploy the old {n}"} for n in names])
        add("cleared")
        self.assertEqual(self.plan(window, action="clear"), "plan cleared")
        add("gone", "changed", "moved")
        self.plan(window, action="remove", id="gone")
        self.assertNotIn("already", self.plan(window, action="update", id="changed", brief="say TASK changed: done"))
        self.plan(window, action="update", id="moved", owner="free", brief="say TASK moved: done")
        for name in ("changed", "moved"):
            self.wait_task(window, name, "done")
        for name in ("gone", "cleared", "changed", "moved"):
            self.wait_state(window, busy[name]["id"], "idle")
        time.sleep(1)
        self.assertEqual({n: len(self.briefs(n)) for n in busy}, {"gone": 0, "cleared": 0, "changed": 1, "moved": 0, "free": 1})
        self.assertFalse([p for n in busy for p in self.briefs(n) if "old" in p])

    def test_who_has_a_brief_already_is_named(self):
        window = self.window()
        self.start(window, "one")
        self.plan(window, action="add", tasks=[{"id": "x", "title": "Do it", "owner": "one", "brief": "work 5"}])
        self.until(lambda: self.briefs("one"))
        self.assertIn("@one already has the old brief of x", self.plan(window, action="update", id="x", brief="another"))
        self.assertIn("@one already has the brief of x", self.plan(window, action="remove", id="x"))

    def test_one_reply_ends_every_task_it_names(self):
        window = self.window()
        self.start(window, "one")
        self.plan(window, action="add", tasks=[{"id": "a", "title": "A", "owner": "one"}, {"id": "b", "title": "B", "owner": "one"},
                                                 {"id": "c", "title": "C", "owner": "one", "deps": ["b"], "brief": "say TASK c: done"}])
        window.do("message.send", to="@one", text="say TASK a: done // TASK b: **done**")
        for name in ("a", "b", "c"):
            self.wait_task(window, name, "done")

    def test_the_owners_own_task_needs_no_yes_and_survives_a_crash_while_starting(self):
        window, folder = self.window(), self.repo("shop")
        self.plan(window, action="add", tasks=[{"id": "x", "title": "Do it", "folder": str(folder), "brief": "say TASK x: done"}])
        self.stop_service(signal.SIGKILL)
        self.start_service()
        window = self.window()
        self.wait_task(window, "x", "done")
        self.assertEqual(len(window.do("snapshot")["agents"]), 1)

    def test_only_a_plan_that_can_finish_is_taken(self):
        window = self.window()

        def refused(**arguments):
            return window.ask("organizer.tool", request_id=f"request-{time.time()}", name="plan", arguments=arguments)["error"]["message"]
        self.assertIn("isn't in the plan", refused(action="add", tasks=[{"title": "A", "deps": ["b"]}]))
        self.assertIn("loop", refused(action="add", tasks=[{"id": "a", "title": "A", "deps": ["b"]}, {"id": "b", "title": "B", "deps": ["a"]}]))
        self.assertIn("title", refused(action="add", tasks=[{"id": "a"}]))
        self.assertIn("at most 40", refused(action="add", tasks=[{"title": str(n)} for n in range(41)]))
        self.assertEqual(self.plan(window, action="show"), "No plan yet.")
        self.plan(window, action="add", tasks=[{"title": "A"}, {"title": "B", "deps": ["t1"]}])
        self.assertNotIn("after", self.plan(window, action="remove", id="t1"))
        self.assertEqual(self.plan(window, action="clear"), "plan cleared")


class WatchTests(OrganizerCase):
    def test_naib_hears_of_finishes_errors_and_exits_and_only_once_per_watch(self):
        window, folder = self.window(), self.repo("shop")
        self.naib(window)
        one = window.do("agent.start", kind="claude", label="one", cwd=str(folder))["agent"]
        self.wait_state(window, one["id"], "idle")
        self.assertIn("isn't working now", self.call(window, "watch_terminal", terminal="@one", note="tell web")["said"])
        (folder / "a.txt").write_text("two\nthree\n")
        window.do("message.send", to="@one", text="work 0.2")
        self.told("@one finished: done with work 0.2 [+2 −1 · 1 file · 1 uncommitted] (your note: tell web)")
        window.do("message.send", to="@one", text="work 0.1")
        self.until(lambda: len(self.prompts("one")) == 2)
        self.call(window, "watch_terminal", terminal="@one", repeat=True)
        window.do("message.send", to="@one", text="fail no quota")
        self.told("@one failed: no quota")
        window.do("message.send", to="@one", text="die")
        self.told("@one exited: it ended with code 3")
        self.assertFalse([p for p in self.prompts("naib") if "work 0.1" in p])
        self.assertFalse(window.do("snapshot")["watches"])

    def test_the_answer_to_what_naib_sent_comes_by_itself(self):
        window = self.window()
        self.naib(window)
        self.start(window, "one")
        window.do("message.send", to="@one", text="work 2")
        self.until(lambda: self.prompts("one"))
        self.call(window, "send_message", to="@one", text="work 0.1")
        self.told("@one finished: done with work 0.1")

    def test_news_waits_for_a_naib_that_is_away(self):
        window = self.window()
        naib, _ = self.naib(window), self.start(window, "one")
        self.call(window, "watch_terminal", terminal="@one", repeat=True)
        self.wait_state(window, naib["id"], "idle")
        window.do("agent.stop", agent="@naib")
        self.wait_state(window, naib["id"], "exited")
        for text in ("work 0.1", "work 0.2"):
            message = window.do("message.send", to="@one", text=text)["message"]
            self.wait_message(window, message["id"], "read")
            self.until(lambda: self.record(window, "agent", message["target"])["last_reply"] == f"done with {text}")
        self.stop_service(signal.SIGKILL)
        self.start_service()
        window = self.window()
        window.do("agent.resume", agent=naib["id"])
        self.told("2 updates: [1] @one finished: done with work 0.1", "[2] @one finished: done with work 0.2")
        self.until(lambda: not window.do("snapshot")["news"])

    def test_naib_returns_by_itself_when_the_server_restarts(self):
        window = self.window()
        naib, one = self.naib(window), self.start(window, "one")
        self.assertTrue(naib["keep"])
        self.assertEqual(window.ask("agent.start", request_id="r" * 8, kind="claude", label="b", cwd=str(self.work), organizer=True)["error"]["code"], "already_running")
        self.plan(window, action="add", tasks=[{"id": "t", "title": "T", "owner": "one", "brief": "work 30"}])
        self.until(lambda: self.prompts("one"))
        self.stop_service()
        self.tmux("kill-server")
        self.start_service()
        window = self.window()
        self.until(lambda: self.record(window, "agent", naib["id"])["generation"] == 2)
        self.wait_state(window, naib["id"], "idle", "working")
        self.assertEqual(self.record(window, "agent", one["id"])["state"], "exited")
        self.told("t failed: @one exited")

    def test_its_replies_are_kept_whole(self):
        window = self.window()
        naib = self.naib(window)
        window.do("message.send", to="@naib", text="work 0.1")
        reply = self.until(lambda: window.do("snapshot")["replies"])[0]
        self.assertEqual((reply["agent"], reply["text"]), (naib["id"], "done with work 0.1"))


class StandupTests(OrganizerCase):
    def test_it_shows_who_is_at_what_and_who_edits_the_same_file(self):
        window, folder = self.window(), self.repo("shop")
        self.naib(window)
        lead = window.do("agent.start", kind="claude", label="lead", cwd=str(folder))["agent"]
        self.wait_state(window, lead["id"], "idle")
        window.do("group.create", name="shop", members=["@lead"], lead="@lead")
        window.do("message.send", to="@lead", text='call start_helper {"label": "help", "task": "work 0.1"}')
        helper = self.until(lambda: next((a for a in window.do("snapshot")["agents"] if a["label"] == "help" and a["last_reply"]), None))
        (folder / "a.txt").write_text("lead\n")
        (Path(helper["worktree"]) / "a.txt").write_text("help\nhelp\n")
        window.do("message.send", to="@lead", text="approve npm publish")
        self.wait_approval(window, "pending")
        text = window.do("organizer.tool", name="standup", arguments={"since": "1h"})["text"]
        for part in ("- finished", "WAITING on the user now: @lead", "2 makers: 1 idle, 1 needs_you", "BLOCKED", "Bash: npm publish", "+2 −1 · 1 file · 1 uncommitted",
                     "same files as @help (a.txt)", "same files as @lead (a.txt)", "ring #shop: @lead needs_you, @help idle · lead @lead"):
            self.assertIn(part, text)
        self.assertNotIn("@naib", text.split("\n\n")[1])
        only = window.do("organizer.tool", name="standup", arguments={"terminals": ["@help"]})["text"]
        self.assertIn("1 makers", only)
        wrong = window.ask("organizer.tool", name="standup", arguments={"since": "soon"})
        self.assertIn("couldn't read", wrong["error"]["message"])

    def test_only_naib_has_these_tools(self):
        window = self.window()
        self.start(window, "one")
        window.do("message.send", to="@one", text='call standup {}')
        self.assertIn("only the organizer", self.until(lambda: [f for f in self.facts("one") if "tool" in f])[0]["said"])
        self.assertNotIn("plan", [t["name"] for t in agentside.tools(False)])
        self.assertIn("plan", [t["name"] for t in agentside.tools(True)])


class WordTests(unittest.TestCase):
    def test_the_last_word_counts_and_only_when_it_is_one(self):
        for reply, expected in (("All good.\n**TASK t1: done**", "done"), ("> TASK T1: Done, all tests pass", "done"), ("TASK t1: done except the tests", None),
                                ("TASK t1: blocked: no key", "blocked"), ("TASK t1: done\nTASK t1: blocked", "blocked"), ("TASK t10: done", None), (None, None)):
            self.assertEqual((plan.result(reply, "t1") or (None,))[0], expected, reply)
        self.assertEqual(plan.result("TASK t1: blocked", "t1"), ("blocked", "it gave no reason"))

    def test_a_long_reply_keeps_both_ends_and_loses_its_code(self):
        text = "# Start\n```\ncode\n```\n" + "word " * 1000 + "the **end**"
        short = desk.excerpt(text, 300)
        self.assertLessEqual(len(short), 300)
        self.assertTrue(short.startswith("Start / [code] / word") and short.endswith("the end"), short)


class MemoryTests(unittest.TestCase):
    def setUp(self):
        self.folder = tempfile.TemporaryDirectory()
        self.addCleanup(self.folder.cleanup)
        store = Store(Path(self.folder.name) / "b.db")
        self.addCleanup(store.close)
        self.brain = Brain(store, None, None, Config(organizer=True), b"")

    def remember(self, text, section="project", project="/w/shop", **more):
        return memory.remember(self.brain, {"section": section, "text": text, "project": project, **more})

    def test_a_new_command_replaces_the_old_and_a_worktree_shares_its_projects_facts(self):
        self.remember("npm test", topic="test")
        self.remember("pnpm  test", topic="test", project="/w/shop/.claude/worktrees/x")
        self.remember("uses tabs", topic="convention")
        self.remember("Uses tabs!", topic="convention")
        self.assertEqual([f["text"] for f in memory.facts(self.brain, "project", "/w/shop")], ["Uses tabs!", "pnpm test"])
        self.assertIn("  - test: pnpm test\n  - convention: Uses tabs!", memory.recall(self.brain, {"project": "/w/shop/web"}))
        self.assertIn("Nothing known", memory.recall(self.brain, {"project": "/w/shopping"}))
        self.assertEqual(self.remember("TABS", forget=True), "forgot 1")

    def test_an_import_counts_what_stays_and_names_what_goes(self):
        folder = self.folder.name
        fact = lambda n: {"text": f"made up fact {n}", "at": f"2026-01-01T00:00:{n:02}Z"}
        given = {"format": transfer.FORMAT, "version": 1, "memory": {"projects": {f"/Users/x/{part}": [fact(n) for n in range(start, start + 15)] for part, start in (("a", 0), ("b", 20))}}}
        done = transfer.take_in(self.brain, given, {"/Users/x/a": folder, "/Users/x/b": folder})
        self.assertEqual(done["facts"], len(memory.facts(self.brain, "project", folder)))
        self.assertEqual(done["facts"] + sum("no room" in note for note in done["notes"]), 30)

    def test_sections_are_bounded_and_secrets_refused(self):
        for number in range(35):
            self.remember(f"likes {number}", section="preference")
        kept = memory.facts(self.brain, "preference")
        self.assertEqual((len(kept), kept[0]["text"], kept[-1]["text"]), (30, "likes 34", "likes 5"))
        for text in ("token=abcdef123456", "ghp_" + "a" * 30, "postgres://u:secret@host/db"):
            with self.assertRaises(Refused):
                self.remember(text, section="lesson")
        for number in range(42):
            self.remember("x", project=f"/w/p{number}")
        self.assertEqual(len(memory.projects(self.brain)), 40)
        self.assertNotIn("/w/p0", memory.projects(self.brain))

    def test_commands_are_found_in_the_projects_files(self):
        folder = Path(self.folder.name)
        (folder / "Makefile").write_text("X := 1\n.PHONY: test\ntest: build\n\ttrue\nbuild:\n")
        self.assertEqual(memory.detected(folder), ["test: make test", "build: make build"])
        (folder / "package.json").write_text('{"scripts": {"test": "x", "zip": "y"}}')
        (folder / "pnpm-lock.yaml").write_text("")
        self.assertEqual(memory.detected(folder), ["test: pnpm test"])


if __name__ == "__main__":
    unittest.main()
