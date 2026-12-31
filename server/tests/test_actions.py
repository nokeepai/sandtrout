"""The shared actions, their card, the app's part, pages, schedules and the command a schedule runs."""

import json
import os
import re
import signal
import sqlite3
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path

import harness
from harness import COMMAND, SERVER, BrainCase, clean_env
from trout_server import agentside, memory, ports, schedules

SCHEDULE = [sys.executable, "-I", str(SERVER.parent / "scripts/dedicated/schedule/tako-schedule")]  # rebrand:keep: its name stays
ASK = {"name": "nightly", "kind": "claude", "brief": "say all fine", "when": {"every_minutes": 60}, "reason": "to know"}

MORNING = {"at": "09:00", "days": ["mon", "tue", "wed", "thu", "fri"], "zone": "Europe/Berlin"}


class ActionCase(BrainCase):
    settings = {"actions": True, "organizer": True}

    def configure(self):
        super().configure()
        harness.TMUX_FOLDER["HOME"] = str(self.root)  # the scheduler keeps its queue there
        self.addCleanup(harness.TMUX_FOLDER.pop, "HOME", None)
        path = self.home / "config.json"
        config = {**json.loads(path.read_text()), **self.settings}
        config["programs"]["tako-schedule"] = SCHEDULE  # rebrand:keep: its name stays
        path.write_text(json.dumps(config))

    def tool(self, window, label, tool, **arguments):
        before = len([f for f in self.facts(label) if "tool" in f])
        window.do("message.send", to="@" + label, text=f"call {tool} {json.dumps(arguments)}")
        return self.until(lambda: [f["said"] for f in self.facts(label) if "tool" in f][before:], f"{tool} never ran")[0]

    def request(self, window, label, action, **fields):
        return self.tool(window, label, "request_action", action=action, fields=fields)

    def card(self, window):
        return self.until(lambda: next((a for a in window.do("snapshot")["approvals"] if a["kind"] == "action" and a["state"] == "pending"), None), "no card")

    def answer(self, window, card, decision="allow", **more):
        return window.do("approval.answer", approval=card["id"], decision=decision, **more)["approval"]

    def hears(self, label, *parts):
        return self.until(lambda: next((p for p in self.prompts(label) if p.startswith("Message from Sandtrout") and all(part in p for part in parts)), None),
                          f"@{label} never heard {parts}: {self.prompts(label)}")

    def outcome(self, window, card, *outcomes):
        return self.until(lambda: (a := self.record(window, "approval", card["id"])) and a["outcome"] in outcomes and a, f"never {outcomes}")

    def edit(self, change):
        """Changes the stored records while the service is stopped, as time passing would."""
        self.stop_service(signal.SIGKILL)
        db = sqlite3.connect(self.home / "brain.db")
        with db:
            for record_id, data in db.execute("SELECT id, data FROM records WHERE kind = 'approval'").fetchall():
                db.execute("UPDATE records SET data = ? WHERE kind = 'approval' AND id = ?", (json.dumps(change(json.loads(data))), record_id))
        db.close()
        self.start_service()
        return self.window()


class OffTests(ActionCase):
    settings = {}

    def test_nothing_is_offered_or_shown(self):
        window = self.window()
        self.assertFalse({"actions", "organizer"} & set(window.hello["capabilities"]))
        self.assertNotIn("pages", window.do("snapshot"))
        self.start(window, "one")
        self.assertIn("off", self.request(window, "one", "page.list"))
        self.assertIn("off", self.tool(window, "one", "notify_user", text="hi"))
        for method in ("action.run", "mac.take", "settings.report"):
            self.assertEqual(window.ask(method, request_id="r" * 8, action="page.list")["error"]["code"], "off")
        self.assertNotIn("request_action", [t["name"] for t in agentside.tools(True, False)])


class CardTests(ActionCase):
    def test_an_invited_agent_moves_only_after_the_yes(self):
        window = self.window()
        lead, other = self.start(window, "lead"), self.start(window, "other")
        group = window.do("group.create", name="shop", members=["@lead"], lead="@lead")["group"]
        self.assertIn("The user was asked", self.tool(window, "lead", "invite_agents", agents=["@other"], reason="it knows the shop"))
        card = self.card(window)
        self.assertEqual((card["summary"], card["fields"]["reason"], card["runs_on"]), ("Let @other join #shop?", "it knows the shop", "brain"))
        self.assertEqual(self.record(window, "group", group["id"])["members"], [lead["id"]])
        first = self.answer(window, card, request_id="one-answer")
        self.assertEqual(self.answer(window, card, request_id="one-answer"), first)
        self.assertEqual((first["state"], first["outcome"]), ("allowed", "done"))
        self.assertEqual(self.record(window, "group", group["id"])["members"], [lead["id"], other["id"]])
        self.hears("lead", "The user said yes. Done", "@other")
        self.hears("other", "#shop, led by @lead")
        self.tool(window, "lead", "rename_group", new_name="Big Shop")
        self.assertIn("only the lead", self.tool(window, "other", "rename_group", new_name="mine"))
        self.assertIn("You left #big-shop", self.tool(window, "other", "leave_group"))

    def test_a_no_holds_for_every_agent_of_the_project_for_a_day(self):
        window = self.window()
        self.start(window, "one")
        self.start(window, "two")
        self.request(window, "one", "schedule.ask", **ASK)
        self.answer(window, self.card(window), "deny", reason="too much")
        self.hears("one", "said no", "too much")
        for label in ("one", "two"):
            self.assertIn("said no to this: too much", self.request(window, label, "schedule.ask", **{**ASK, "name": "other"}))
        window = self.edit(lambda a: {**a, "answered_at": a["answered_at"] - 86_401})
        self.assertIn("The user was asked", self.request(window, "two", "schedule.ask", **ASK))

    def test_three_open_requests_are_enough_and_the_same_one_makes_one_card(self):
        window = self.window()
        self.start(window, "one")
        for title in ("a", "b", "c", "d"):
            window.do("action.run", action="page.make", fields={"title": title, "html": "<p>", "project": str(self.work)})
        pages = [p["id"] for p in window.do("snapshot")["pages"]]
        for page in (pages[0], pages[0], pages[1], pages[2]):
            self.assertIn("The user was asked", self.request(window, "one", "page.pin", page=page))
        self.assertIn("still open", self.request(window, "one", "page.pin", page=pages[3]))
        self.assertEqual(len(window.do("snapshot")["approvals"]), 3)

    def test_what_changed_meanwhile_is_asked_again_and_what_is_gone_is_not_done(self):
        window = self.window()
        self.start(window, "lead")
        other = self.start(window, "other")
        window.do("group.create", name="shop", members=["@lead"], lead="@lead")
        self.tool(window, "lead", "invite_agents", agents=["@other"])
        card = self.card(window)
        window.do("group.create", name="own", members=["@other"])
        self.assertEqual(self.answer(window, card)["state"], "withdrawn")
        again = self.card(window)
        self.assertNotEqual(again["id"], card["id"])
        window.do("agent.stop", agent=other["id"])
        self.wait_state(window, other["id"], "exited")
        self.assertEqual(self.answer(window, again)["state"], "withdrawn")
        self.hears("lead", "it can't be done any more")

    def test_an_open_card_survives_a_restart_and_expires_after_a_day_without_being_a_no(self):
        window = self.window()
        self.start(window, "one")
        self.request(window, "one", "schedule.ask", **ASK)
        card = self.card(window)
        window = self.edit(lambda a: a)
        self.assertEqual(self.card(window)["id"], card["id"])
        window = self.edit(lambda a: {**a, "expires_at": time.time() - 1})
        self.hears("one", "That is not a no")
        self.assertIn("The user was asked", self.request(window, "one", "schedule.ask", **ASK))

    def test_only_known_actions_and_fields(self):
        window = self.window()
        self.start(window, "one")
        for said, action, fields in (("no action merge", "merge", {}), ("unknown field command", "schedule.ask", {**ASK, "command": "rm"}),
                                     ("only the organizer", "agent.stop", {"agent": "@one"}), ("only in your own project", "schedule.ask", {**ASK, "project": "/tmp"}),
                                     ("must be a time from", "schedule.ask", {**ASK, "when": {**MORNING, "at": "9"}}), ("days must be", "schedule.ask", {**ASK, "when": {**MORNING, "days": ["monday"]}}),
                                     ("must be a time zone", "schedule.ask", {**ASK, "when": {**MORNING, "zone": "Berlin"}})):
            self.assertIn(said, self.request(window, "one", action, **fields))
        self.assertIn("Asked.", self.request(window, "one", "group.lead", name="g", reason="r", helpers=2))

    def test_the_organizer_starts_and_stops_agents_on_one_card(self):
        window = self.window()
        window.do("agent.start", kind="claude", label="naib", cwd=str(self.work), organizer=True)
        self.until(lambda: any(a["state"] == "idle" for a in window.do("snapshot")["agents"]))
        self.request(window, "naib", "agent.start", project=str(self.work), group="team", agents=[{"label": "a", "task": "work 0.1"}, {"label": "b", "task": "work 0.1"}])
        card = self.card(window)
        self.assertEqual(len(window.do("snapshot")["agents"]), 1)
        self.answer(window, card, fields={**card["fields"], "agents": card["fields"]["agents"][:1]})
        self.hears("naib", "They changed the terms", "Started @a")
        self.hears("naib", "@a finished: done with work 0.1")
        now = window.do("snapshot")
        self.assertEqual(([a["label"] for a in now["agents"]], now["groups"][0]["name"]), (["naib", "a"], "team"))
        self.request(window, "naib", "agent.stop", agent="@a")
        self.answer(window, self.card(window))
        self.wait_state(window, now["agents"][1]["id"], "exited")


    def test_the_organizer_stops_a_turn_restarts_and_reopens_each_on_a_card(self):
        window = self.window()
        window.do("agent.start", kind="claude", label="naib", cwd=str(self.work), organizer=True)
        agent = self.start(window, "a")
        self.until(lambda: all(a["state"] == "idle" for a in window.do("snapshot")["agents"]))
        self.assertIn("isn't in a turn", self.tool(window, "naib", "interrupt_agent", agent="@a"))
        window.do("message.send", to="@a", text="work 5")
        self.wait_state(window, agent["id"], "working")
        self.tool(window, "naib", "interrupt_agent", agent="@a")
        card = self.card(window)
        self.assertIn("Stop the present turn of @a", json.dumps(card))
        self.answer(window, card)
        self.hears("naib", "was told to stop its turn")
        self.wait_state(window, agent["id"], "idle")

        self.tool(window, "naib", "restart_agent", agent="@a", model="opus")
        card = self.card(window)
        self.assertIn("Restart @a with model opus?", json.dumps(card))
        self.answer(window, card)
        now = self.until(lambda: (a := self.record(window, "agent", agent["id"]))["generation"] == 2 and a["state"] == "idle" and a)
        self.assertEqual((now["model"], now["conversation"]), ("opus", agent["conversation"]))

        window.do("agent.stop", agent=agent["id"])
        self.wait_state(window, agent["id"], "exited")
        window.do("agent.close", agent=agent["id"])
        self.assertIn(agent["id"][:8], self.tool(window, "naib", "session_history", query="work"))
        self.tool(window, "naib", "reopen_session", agent=agent["id"][:8])
        self.answer(window, self.card(window))
        self.assertEqual(self.wait_state(window, agent["id"], "idle")["conversation"], agent["conversation"])


class MacTests(ActionCase):
    def test_chrome_waits_for_one_window_and_the_answer_comes_back(self):
        window = self.window()
        self.start(window, "one")
        self.assertIn("waits for the user's Mac", self.tool(window, "one", "ask_chrome", task="read my orders"))
        self.assertIn("one task", self.tool(window, "one", "ask_chrome", task="and this"))
        waiting = window.do("snapshot")["approvals"][0]
        self.assertEqual((waiting["state"], waiting["runs_on"], waiting["outcome"], waiting["fields"]), ("allowed", "mac", None, {"task": "read my orders"}))
        token = subprocess.run([COMMAND, "--home", str(self.home), "client", "add", "mac"], env=clean_env(), capture_output=True, text=True).stdout.split("\n")[1]
        mac = self.window(token)
        mac.do("mac.take", approval=waiting["id"])
        self.assertEqual(window.ask("mac.take", request_id="second-one", approval=waiting["id"])["error"]["code"], "too_late")
        self.assertEqual(window.ask("mac.finish", request_id="not-its-own", approval=waiting["id"], worked=True)["error"]["code"], "not_found")
        window = self.edit(lambda a: {**a, "taken_at": a["taken_at"] - 1801})
        self.outcome(window, waiting, "uncertain")
        self.hears("one", "Nobody can say")
        self.window(token).do("mac.finish", approval=waiting["id"], worked=True, text="3 orders")
        self.hears("one", "Done", "3 orders")

    def test_a_notice_is_shown_late_but_not_after_a_day(self):
        window = self.window()
        self.start(window, "one")
        self.assertIn("Passed on", self.tool(window, "one", "notify_user", text="look at this"))
        notice = window.do("snapshot")["approvals"][0]
        window = self.edit(lambda a: {**a, "expires_at": time.time() - 1})
        self.outcome(window, notice, "failed")
        self.assertEqual(window.ask("mac.take", request_id="too-late-now", approval=notice["id"])["error"]["code"], "too_late")

    def test_a_setting_is_found_asked_for_and_changed_by_the_window_that_said_yes(self):
        window = self.window()
        self.start(window, "one")
        setting = {"key": "sound.done", "name": "Sound", "about": "Plays when a maker is done", "words": "noise ring", "value": "on", "allowed": ["on", "off"]}
        window.do("settings.report", settings=[setting], sources=[{"name": "orders_today", "sample": 12}])
        self.assertIn("sound.done = on", self.request(window, "one", "settings.search", words="ring done"))
        self.assertIn("can be on, off", self.request(window, "one", "settings.change", key="sound.done", value="loud"))
        self.assertIn("no such setting", self.request(window, "one", "settings.change", key="agents.mode", value="auto"))
        self.request(window, "one", "settings.change", key="sound.done", value="off")
        yes = self.answer(window, self.card(window))
        self.assertEqual((yes["state"], yes["outcome"]), ("allowed", None))
        window.do("mac.take", approval=yes["id"])
        window.do("mac.finish", approval=yes["id"], worked=True, text="on → off")
        self.hears("one", "The user said yes. Done", "on → off")

    def test_no_window_sees_a_yes_with_terms_the_owner_didnt_agree_to(self):
        window = self.window()
        self.start(window, "one")
        setting = {"key": "theme", "name": "Theme", "about": "Colours", "words": "dark", "value": "Day", "allowed": ["Day", "Night", "Clear"]}
        window.do("settings.report", settings=[setting], sources=[])
        self.request(window, "one", "settings.change", key="theme", value="Night")
        card, now = self.card(window), window.do("snapshot")
        window.do("subscribe", epoch=now["epoch"], after=now["seq"])
        self.answer(window, card, fields={**card["fields"], "value": "Clear"})
        taken = window.do("mac.take", approval=card["id"])["approval"]
        self.assertEqual((taken["action"], taken["state"], taken["fields"]["value"]), ("settings.change", "allowed", "Clear"))
        told = [e["data"] for e in window.drain(window.do("snapshot")["seq"]) if e["type"] == "approval.changed" and e["data"]["state"] == "allowed"]
        self.assertTrue(told)
        self.assertEqual({t["fields"]["value"] for t in told}, {"Clear"})
        self.assertIn("Clear", told[0]["summary"])


class PageTests(ActionCase):
    def test_a_page_keeps_its_versions_and_only_its_maker_changes_it(self):
        window = self.window()
        self.start(window, "one")
        self.start(window, "two")
        self.assertIn("version 1", self.request(window, "one", "page.make", title="Orders", html="<p>1</p>"))
        page = window.do("snapshot")["pages"][0]
        self.assertNotIn("html", page)
        self.assertIn("only they can change", self.request(window, "two", "page.update", page=page["id"], version=1, html="x"))
        for version in range(1, 12):
            window.do("action.run", action="page.update", fields={"page": page["id"], "version": version, "html": f"<p>{version + 1}</p>"})
        self.assertIn("version 12 by now", self.request(window, "one", "page.update", page=page["id"], version=1, html="x"))
        self.assertIn("<p>12</p>", self.request(window, "two", "page.read", page=page["id"]))
        old = window.do("action.run", action="page.read", fields={"page": page["id"], "version": 3})
        self.assertEqual(old["html"], "<p>3</p>")
        self.assertEqual(window.ask("action.run", request_id="gone-by-now", action="page.read", fields={"page": page["id"], "version": 2})["error"]["code"], "not_found")
        big = window.ask("action.run", request_id="too-large-page", action="page.make", fields={"title": "t", "html": "x" * 100_001, "project": "/tmp"})
        self.assertEqual(big["error"]["code"], "too_large")

    def test_a_page_with_a_key_is_refused_and_the_key_is_not_repeated(self):
        window = self.window()
        self.start(window, "one")
        key = "sk-ant-" + "x" * 24
        said = self.request(window, "one", "page.make", title="Orders", html=f"<p>{key}</p>")
        self.assertIn("the page seems to contain an API key", said)
        self.assertNotIn(key, said)
        self.assertEqual(window.do("snapshot")["pages"], [])
        self.request(window, "one", "page.make", title="Orders", html="<p>1</p>")
        page = window.do("snapshot")["pages"][0]
        refused = window.ask("action.run", request_id="page-with-key", action="page.update", fields={"page": page["id"], "version": 1, "html": f"<p>{key}</p>"})
        self.assertEqual((refused["error"]["code"], self.record(window, "page", page["id"])["version"]), ("secret", 1))

    def test_a_secret_is_what_the_app_takes_for_one(self):
        source = (SERVER.parent / "Sources/Sandtrout/Model/SecretScan.swift").read_text()
        theirs = re.findall(r'^ +\("([^"]+)", #"(.*)"#\),$', source, re.MULTILINE)
        self.assertGreater(len(theirs), 5)
        self.assertEqual([(what, pattern.pattern) for what, pattern in memory._SECRETS], theirs)

    def test_data_needs_a_source_and_a_yes(self):
        window = self.window()
        self.start(window, "one")
        self.request(window, "one", "page.make", title="Orders", html="<p>1</p>")
        page = window.do("snapshot")["pages"][0]
        self.assertIn("no data named orders_today", self.request(window, "one", "page.use_data", page=page["id"], data=["orders_today"]))
        window.do("settings.report", sources=[{"name": "orders_today", "sample": "12"}])
        self.assertIn("orders_today: 12", self.request(window, "one", "page.list"))
        self.request(window, "one", "page.use_data", page=page["id"], data=["orders_today"])
        self.answer(window, self.card(window))
        self.assertEqual(self.record(window, "page", page["id"])["data"], ["orders_today"])

    def test_only_the_owner_takes_back_what_a_page_got(self):
        window = self.window()
        self.start(window, "one")
        run = lambda action, **fields: window.do("action.run", action=action, fields={"page": page["id"], **fields})
        page = window.do("action.run", action="page.make", fields={"title": "Orders", "html": "<p>1</p>\r\n<p>2</p>", "project": str(self.work)})["page"]
        self.assertEqual(run("page.read")["html"], "<p>1</p>\r\n<p>2</p>")
        window.do("settings.report", sources=[{"name": "orders", "sample": "12"}, {"name": "users", "sample": "3"}])
        run("page.pin")
        run("page.use_data", data=["orders", "users"])
        for action, more in (("page.unpin", {}), ("page.drop_data", {"data": ["users"]}), ("page.delete", {})):
            self.assertIn("only the user does that", self.request(window, "one", action, page=page["id"], **more))
        self.assertNotIn("page.delete", self.request(window, "one", "page.nothing"))
        self.assertFalse(run("page.unpin")["page"]["pinned"])
        self.assertEqual(run("page.drop_data", data=["users", "never_had"])["page"]["data"], ["orders"])
        folder = self.home / "pages" / page["id"]
        self.assertTrue(folder.exists())
        run("page.delete")
        self.assertEqual((window.do("snapshot")["pages"], folder.exists()), ([], False))
        self.assertEqual(window.ask("action.run", request_id="gone-page", action="page.read", fields={"page": page["id"]})["error"]["code"], "not_found")


class ScheduleTests(ActionCase):
    def configure(self):
        super().configure()
        path = self.home / "config.json"
        config = json.loads(path.read_text())
        config.setdefault("environment", {})["codex"] = {"STAND_IN_API_KEY": "none"}  # counts as signed in
        path.write_text(json.dumps(config))

    def scheduler(self, *words):
        done = subprocess.run([*SCHEDULE, *words], env=clean_env(), capture_output=True, text=True)
        return json.loads(done.stdout or done.stderr)

    def ask_for_one(self, window):
        self.request(window, "one", "schedule.ask", **ASK)
        self.outcome(window, self.answer(window, self.card(window)), "done")
        return schedules.version_of(self.scheduler("status", "nightly")["job"], self.record(window, "schedule", "nightly"))

    def test_it_runs_an_agent_after_the_yes_and_its_words_come_back(self):
        window = self.window()
        self.start(window, "one")
        self.request(window, "one", "schedule.ask", **ASK)
        self.assertEqual(self.scheduler("list")["jobs"], [])
        done = self.outcome(window, self.answer(window, self.card(window)), "done")
        self.assertIn("every hour, at most 10 minutes", done["outcome_text"])
        version = schedules.version_of(self.scheduler("status", "nightly")["job"], self.record(window, "schedule", "nightly"))
        self.assertIn(f"nightly [on] version {version}", self.request(window, "one", "schedule.list"))
        self.request(window, "one", "schedule.run_now", name="nightly", version=version)
        self.outcome(window, self.answer(window, self.card(window)), "done")
        self.scheduler_once()
        self.assertEqual(self.scheduler("status", "nightly")["history"][0]["state"], "succeeded")
        said = self.request(window, "one", "schedule.result", name="nightly")
        self.assertIn("all fine", said)
        ran = next(a for a in window.do("snapshot")["agents"] if a["label"] == "nightly")
        self.wait_state(window, ran["id"], "exited")

    def scheduler_once(self):
        done = subprocess.run([*SCHEDULE, "serve", "--once"], env=clean_env(), capture_output=True, text=True, timeout=60)
        self.assertEqual(done.returncode, 0, done.stderr)

    def test_a_change_needs_the_version_that_was_read_and_a_pause_nothing(self):
        window = self.window()
        self.start(window, "one")
        version = self.ask_for_one(window)
        self.assertIn("name nightly", self.request(window, "one", "schedule.ask", **ASK).replace("schedule nightly", "name nightly"))
        self.assertIn("is paused", self.request(window, "one", "schedule.pause", name="nightly"))
        self.assertIn("by now", self.request(window, "one", "schedule.change", name="nightly", version="old", stop_after=20))
        self.request(window, "one", "schedule.change", name="nightly", version=version, stop_after=20, brief="say new")
        self.outcome(window, self.answer(window, self.card(window)), "done")
        job = self.scheduler("status", "nightly")["job"]
        self.assertEqual((job["timeout_seconds"], job["enabled"]), (1200, False))
        self.assertEqual(self.record(window, "schedule", "nightly")["brief"], "say new")
        self.request(window, "one", "schedule.resume", name="nightly", version=schedules.version_of(job, self.record(window, "schedule", "nightly")))
        self.outcome(window, self.answer(window, self.card(window)), "done")
        self.assertTrue(self.scheduler("status", "nightly")["job"]["enabled"])

    def test_a_time_of_day_is_on_the_card_and_kept_by_other_changes(self):
        window = self.window()
        self.start(window, "one")
        self.request(window, "one", "schedule.ask", **{**ASK, "when": {**MORNING, "days": MORNING["days"][::-1]}})
        card = self.card(window)
        self.assertIn("at 09:00 Monday to Friday (Europe/Berlin)", card["summary"])
        self.outcome(window, self.answer(window, card, fields={**card["fields"], "when": {**MORNING, "days": ["mon", "sun"]}}), "done")
        job = self.scheduler("status", "nightly")["job"]
        self.assertEqual((job["when"], job["enabled"]), ({**MORNING, "days": ["mon", "sun"]}, True))
        change = lambda version, **fields: window.do("action.run", action="schedule.change", fields={"name": "nightly", "version": version, **fields})
        listed = lambda: window.do("action.run", action="schedule.list", fields={})
        change(listed()["schedules"][0]["version"], stop_after=20)
        self.assertEqual(self.scheduler("status", "nightly")["job"]["when"]["at"], "09:00")
        old = listed()["schedules"][0]["version"]
        change(old, when={**MORNING, "at": "10:00"})
        self.assertNotEqual(listed()["schedules"][0]["version"], old)
        self.assertIn("at 10:00 Monday to Friday", listed()["text"])
        change(listed()["schedules"][0]["version"], when={"every_minutes": 60})
        self.assertIsNone(self.scheduler("status", "nightly")["job"]["when"])

    def test_the_owner_makes_one_for_claude_and_codex_and_deletes_it(self):
        window = self.window()
        self.start(window, "one")
        run = lambda action, **fields: window.do("action.run", action=action, fields=fields)
        for kind in ("claude", "codex"):
            run("schedule.ask", name=f"by-{kind}", kind=kind, brief="say all fine", when={**MORNING, "days": list(schedules.WEEK)}, project=str(self.work))
        shown = {job["name"]: job for job in run("schedule.list")["schedules"]}
        self.assertEqual({name: (job["kind"], job["when"]["at"], job["enabled"], job["signed_in"]) for name, job in shown.items()},
                         {"by-claude": ("claude", "09:00", True, True), "by-codex": ("codex", "09:00", True, True)})
        self.assertIn("only the user does that", self.request(window, "one", "schedule.delete", name="by-codex"))
        run("schedule.run_now", name="by-claude", version=shown["by-claude"]["version"])
        busy = window.ask("action.run", request_id="delete-busy", action="schedule.delete", fields={"name": "by-claude"})
        self.assertEqual(busy["error"]["code"], "running")
        run("schedule.delete", name="by-codex")
        self.assertEqual([job["name"] for job in self.scheduler("list")["jobs"]], ["by-claude"])
        self.assertIsNone(self.record(window, "schedule", "by-codex"))
        self.scheduler_once()
        self.scheduler("disable", "by-claude")
        self.scheduler("remove", "by-claude")
        run("schedule.delete", name="by-claude")
        self.assertIsNone(self.record(window, "schedule", "by-claude"))

    def test_agents_read_that_failures_paused_it(self):
        window = self.window()
        self.start(window, "one")
        self.ask_for_one(window)
        db = sqlite3.connect(self.root / ".tako-schedule/queue.db", isolation_level=None)  # rebrand:keep: its name stays
        self.addCleanup(db.close)
        config = json.loads(db.execute("SELECT config FROM jobs").fetchone()[0])
        db.execute("UPDATE jobs SET config=?, next_at=1", (json.dumps({**config, "argv": ["/bin/false"], "failures": 2}),))
        self.scheduler_once()
        self.assertIn("nightly [paused after 3 failures in a row]", self.request(window, "one", "schedule.list"))
        self.assertIn("Paused after 3 failures in a row", self.request(window, "one", "schedule.result", name="nightly"))

    def test_a_run_out_of_time_says_what_it_waited_for(self):
        window = self.window()
        run = lambda action, **fields: window.do("action.run", action=action, fields=fields)
        run("schedule.ask", name="push", kind="claude", brief="approve git push", when={"every_minutes": 60}, project=str(self.work), stop_after=1)
        db = sqlite3.connect(self.root / ".tako-schedule/queue.db", isolation_level=None)  # rebrand:keep: its name stays
        self.addCleanup(db.close)
        config = json.loads(db.execute("SELECT config FROM jobs").fetchone()[0])
        db.execute("UPDATE jobs SET config=?, next_at=1", (json.dumps({**config, "timeout_seconds": 4}),))
        self.scheduler_once()
        expected = "while it waited for your answer to: Bash: git push"
        self.assertIn(expected, run("schedule.result", name="push")["log"])
        ran = next(a for a in window.do("snapshot")["agents"] if a["label"] == "push")
        self.until(lambda: self.record(window, "agent", ran["id"])["state"] == "exited", seconds=40)
        self.assertIn(expected, run("schedule.result", name="push")["log"])

    def test_a_stop_in_the_middle_is_looked_at_and_never_repeated(self):
        window = self.window()
        self.start(window, "one")
        self.ask_for_one(window)
        window = self.edit(lambda a: {**a, "outcome": "running"})
        self.outcome(window, window.do("snapshot")["approvals"][0], "done")
        window = self.edit(lambda a: {**a, "outcome": "running", "action": "schedule.run_now"})
        self.outcome(window, window.do("snapshot")["approvals"][0], "uncertain")
        self.assertFalse(self.scheduler("status", "nightly")["job"]["queued"])


class RunTests(ActionCase):
    settings = {}

    def begin(self, brief, label="job"):
        self.root.joinpath("brief").write_text(brief)
        with open(self.root / "brief") as given:
            return subprocess.Popen([COMMAND, "--home", str(self.home), "run", "claude", "--label", label], cwd=self.work, env=clean_env(),
                                    stdin=given, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)

    def agent(self, window, *states):
        return self.until(lambda: next((a for a in window.do("snapshot")["agents"] if a.get("run") == "job" and a["state"] in states), None))

    def test_it_prints_the_closing_words_and_fails_when_the_turn_did(self):
        window = self.window()
        for brief, code, said in (("say hello there", 0, "hello there"), ("fail overloaded", 1, "its turn failed: overloaded"), ("die", 1, "the maker ended")):
            run = self.begin(brief)
            out, err = run.communicate(timeout=30)
            self.assertEqual((run.returncode, said in out), (code, True), out + err)
            self.agent(window, "exited")
        self.assertEqual(len(window.do("snapshot")["agents"]), 1)  # one is kept to look at

    def test_the_agent_goes_with_its_command_but_not_with_the_brain(self):
        window = self.window()
        run = self.begin("work 4")
        self.agent(window, "working")
        self.stop_service(signal.SIGKILL)
        self.start_service()
        self.assertEqual(run.communicate(timeout=40)[0], "done with work 4\n")
        window = self.window()
        self.agent(window, "exited")
        run = self.begin("work 60")
        self.agent(window, "working")
        run.kill()
        run.communicate()
        self.until(lambda: self.agent(window, "exited"), seconds=30)


class LoadTests(ActionCase):
    def test_the_numbers_match_the_servers_and_an_agent_sees_its_own_project(self):
        window = self.window()
        one = self.start(window, "one")
        window.do("agent.start", kind="claude", label="far", cwd=str(self.root))
        load = window.do("action.run", action="server.load")["load"]
        self.assertEqual({a["label"] for a in load["agents"]} - {"far"}, {"one"})
        free = subprocess.run(["free", "-b"], capture_output=True, text=True, env={**os.environ, "LC_ALL": "C"}).stdout.split("\n")[1].split()
        self.assertEqual(load["memory_total"], int(free[1]))
        self.assertLess(abs(load["memory_used"] - (int(free[1]) - int(free[6]))), 2 * 1024 ** 3)
        self.assertLessEqual(load["memory_used"], load["everything_else"] + sum(a["memory"] for a in load["agents"]) + 1)
        said = self.tool(window, "one", "server_load")
        self.assertIn("@one", said)
        self.assertNotIn("@far", said)
        self.assertIsNotNone(one)

    def test_addresses_are_read_as_the_kernel_writes_them(self):
        self.assertEqual([ports._address(raw) for raw in ("0100007F", "00000000", "00000000000000000000000001000000")], ["127.0.0.1", "0.0.0.0", "::1"])


class SetupTests(ActionCase):
    settings = {}

    def test_one_command_sets_it_up_and_says_what_is_missing(self):
        """With stand-ins for systemctl and loginctl: this never touches the real ones."""
        fakes = self.root / "fakes"
        fakes.mkdir()
        for name in ("systemctl", "loginctl"):
            (fakes / name).write_text(f'#!/bin/sh\necho "{name} $*" >> "{self.root}/calls"\n[ "$1" = show-user ] && echo Linger=no\n'
                                      f'case "$*" in "is-"*" tako-schedule@"*) [ -e "{self.root}/theirs" ];; *) exit 0;; esac\n')  # rebrand:keep: its name stays
            (fakes / name).chmod(0o755)
        env = clean_env(PATH=f"{fakes}:{os.environ['PATH']}", XDG_STATE_HOME=str(self.root / "state"))
        # Any other data folder leaves the service alone.
        other = subprocess.run([COMMAND, "--home", str(self.home), "setup", "--on", "actions", "--off", "organizer"], env=env, capture_output=True, text=True)
        self.assertIn("the service is left alone", other.stderr)
        self.assertFalse([c for c in (self.root / "calls").read_text().splitlines() if "enable" in c.replace("is-enabled", "") or "restart" in c])
        (self.root / "calls").unlink()
        (self.root / "state").mkdir()
        (self.root / "state/tako-brain").symlink_to(self.home)  # rebrand:keep: its name stays
        done = subprocess.run([COMMAND, "--home", str(self.home), "setup", "--git-name", "Made Up", "--git-email", "made@up.example", "--on", "actions", "--json"],
                              env=env, capture_output=True, text=True)
        checks = {c["what"]: c["ok"] for c in json.loads(done.stdout)}
        self.assertEqual((checks["service answers"], checks["git knows who commits"], checks["runs when nobody is logged in"]), (True, True, False), done.stderr)
        calls = (self.root / "calls").read_text().splitlines()
        self.assertEqual([c for c in calls if " is-" not in c][:3], ["systemctl --user enable trout-server", "systemctl --user restart trout-server", "loginctl enable-linger"])
        self.assertIn("systemctl --user enable --now trout-schedule", calls)
        self.assertTrue(checks["scheduled tasks run"])
        # The administrator's scheduler for the same user has the queue: a second one isn't turned on.
        (self.root / "theirs").touch()
        (self.root / "calls").unlink()
        done = subprocess.run([COMMAND, "--home", str(self.home), "setup", "--json"], env=env, capture_output=True, text=True)
        warned = next(c for c in json.loads(done.stdout) if c["what"] == "one scheduler for this user")
        self.assertIn("disable --now tako-schedule@", warned["fix"])  # rebrand:keep: its name stays
        self.assertNotIn("enable --now", (self.root / "calls").read_text())
        done = subprocess.run([COMMAND, "--home", str(self.home), "setup", "--off", "actions", "--json"], env=env, capture_output=True, text=True)
        self.assertIn("systemctl --user disable --now trout-schedule", (self.root / "calls").read_text())
        self.assertIn("Scheduled tasks go on: they run in tako-schedule@", done.stderr)  # rebrand:keep: its name stays
        # The stand-in says it still runs, so it is named.
        self.assertIn("no scheduled tasks run while actions are off", [c["what"] for c in json.loads(done.stdout) if not c["ok"]])
        subprocess.run([COMMAND, "--home", str(self.home), "setup", "--on", "actions"], env=env, capture_output=True, text=True)
        config = json.loads((self.home / "config.json").read_text())
        self.assertEqual((config["actions"], config["tmux_socket"], config["environment"]["all"]["GIT_COMMITTER_EMAIL"]), (True, self.tmux_socket, "made@up.example"))
        self.assertIn("FAKE_LOG", config["environment"]["all"])
        bad = subprocess.run([COMMAND, "--home", str(self.home), "setup", "--git-email", "no address"], env=env, capture_output=True, text=True)
        self.assertNotEqual(bad.returncode, 0)
        (self.home / "config.json").write_text("{")
        for command in ("setup", "doctor"):
            bad = subprocess.run([COMMAND, "--home", str(self.home), command], env=env, capture_output=True, text=True)
            self.assertRegex(bad.stderr, r"^trout-server: .*config.json can't be read: .*\n$")

    def test_a_cli_that_is_missing_or_words_that_are_no_json_get_one_plain_sentence(self):
        config = json.loads((self.home / "config.json").read_text())
        (self.home / "config.json").write_text(json.dumps({**config, "programs": {**config["programs"], "codex": ["no-such-cli"], "claude": ["sh", "-c", "exit 127"]}}))
        self.stop_service()
        self.start_service()
        window = self.window()
        self.assertEqual(window.ask("agent.start", request_id="r" * 8, kind="codex", label="c", cwd=str(self.work))["error"]["code"], "not_installed")
        broken = window.do("agent.start", kind="claude", label="broken", cwd=str(self.work))["agent"]
        self.wait_state(window, broken["id"], "exited")
        shown = subprocess.run([COMMAND, "--home", str(self.home), "status"], env=clean_env(), capture_output=True, text=True).stdout
        self.assertRegex(shown, "@broken .* exited .* 127")
        run = lambda *words: subprocess.run([COMMAND, "--home", str(self.home), *words], env=clean_env(), capture_output=True, text=True).stderr
        damaged = self.root / "damaged.json"
        damaged.write_text("{")
        for words, says in (((("action", "page.list", "{")), "that isn't JSON"), (("import", str(damaged)), "is damaged"),
                            (("import", str(self.root / "none")), "can't be read"), (("action", "page.list", '{"a": "\\ud83d"}'), "")):
            said = run(*words)
            self.assertIn(says, said)
            self.assertEqual(said.count("\n"), 1, said)
        half = window.ask("agent.start", request_id="half-emoji", kind="claude", label="x", cwd=str(self.work), task="hi \ud83d")
        self.assertIn("half a character", half["error"]["message"])

    def test_doctor_names_an_agent_without_sign_in_and_an_untried_codex(self):
        """With stand-ins and a home of its own: no real sign-in is looked at."""
        fakes, home = self.root / "fakes", self.root / "home"
        (home / ".codex").mkdir(parents=True)
        fakes.mkdir()
        for name, says in (("codex", "codex-cli 0.180.0"), ("claude", ""), ("systemctl", ""), ("loginctl", "")):
            (fakes / name).write_text(f"#!/bin/sh\necho {says}\n")
            (fakes / name).chmod(0o755)
        (self.home / "config.json").write_text("{}")
        env = clean_env(PATH=f"{fakes}:/usr/bin:/bin", HOME=str(home))
        doctor = lambda: subprocess.run([COMMAND, "--home", str(self.home), "doctor"], env=env, capture_output=True, text=True).stdout.splitlines()
        said = doctor()
        self.assertIn("no   codex is signed in: on this server, run: codex login --device-auth", said)
        self.assertIn("no   claude is signed in: on this server, run: claude auth login", said)
        self.assertIn("ok   codex is a version tried with Sandtrout", said)
        self.assertFalse([line for line in said if "agy is signed in" in line])  # it isn't installed, which is said
        (home / ".codex/auth.json").touch()
        (fakes / "codex").write_text("#!/bin/sh\necho codex-cli 9.9.9\n")
        said = doctor()
        self.assertIn("ok   codex is signed in", said)
        self.assertIn("no   codex is a version tried with Sandtrout: 9.9.9 isn't; tried: 0.180.0. It may work all the same", said)

    def test_doctor_says_whether_agents_can_push_to_github(self):
        """As its agents find gh: in the home's .local/bin, and without a token of whoever runs doctor."""
        home, fakes = self.root / "home", self.root / "fakes"
        for folder in (home / ".local/bin", fakes):
            folder.mkdir(parents=True)
        for name in ("systemctl", "loginctl"):
            (fakes / name).write_text("#!/bin/sh\n")
            (fakes / name).chmod(0o755)
        gh = home / ".local/bin/gh"
        gh.write_text('#!/bin/sh\necho "Token: gho_made_up"\n[ "$1 $2" = "auth status" ] && [ -n "$GH_TOKEN" ]\n')
        gh.chmod(0o755)
        (self.home / "config.json").write_text("{}")
        env = clean_env(PATH=f"{fakes}:/usr/bin:/bin", HOME=str(home), GH_TOKEN="of-the-caller")
        doctor = lambda: subprocess.run([COMMAND, "--home", str(self.home), "doctor"], env=env, capture_output=True, text=True).stdout
        said = doctor()
        self.assertIn("ok   makers find gh", said)
        self.assertRegex(said, "no   makers are signed in to GitHub: .* gh auth login")
        self.assertNotIn("gho_made_up", said)
        (self.home / "config.json").write_text(json.dumps({"environment": {"all": {"GH_TOKEN": "made-up"}}}))
        said = doctor()
        self.assertIn("ok   makers are signed in to GitHub", said)
        self.assertNotIn("made-up", said)
        (self.home / "config.json").write_text(json.dumps({"environment": {"all": {"PATH": str(fakes)}}}))
        self.assertIn("no   makers find gh", doctor())


class InstallerTests(unittest.TestCase):
    def test_the_installer_brings_a_scheduler_that_works(self):
        """In a home of its own, with a stand-in for systemctl."""
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        fakes, home = Path(folder.name) / "fakes", Path(folder.name) / "home"
        for folder in (fakes, home):
            folder.mkdir()
        (fakes / "systemctl").write_text('#!/bin/sh\n[ "$2" != is-active ]\n')
        (fakes / "systemctl").chmod(0o755)
        env = {key: value for key, value in clean_env(PATH=f"{fakes}:{os.environ['PATH']}", HOME=str(home)).items() if key != "XDG_CONFIG_HOME"}
        done = subprocess.run([str(SERVER / "install.sh")], env=env, capture_output=True, text=True)
        self.assertEqual(done.returncode, 0, done.stderr)
        # rebrand:keep-start: the old names go on working
        self.assertEqual({path.name: path.is_symlink() for path in (home / ".config/systemd/user").glob("*.service")},
                         {"trout-server.service": False, "tako-brain.service": True, "trout-schedule.service": False, "tako-schedule.service": True})
        for name in ("trout-schedule", "tako-schedule"):
            listed = subprocess.run([str(home / ".local/bin" / name), "list"], env=env, capture_output=True, text=True)
            self.assertEqual(json.loads(listed.stdout), {"worker_online": False, "jobs": []}, listed.stderr)
        # rebrand:keep-end
        installed = home / ".local/share/trout-server/current"
        self.assertEqual({path.name for path in (installed / "schedule").glob("*.cjs")}, {"score-pages.cjs"})
        found = subprocess.run([sys.executable, "-c", "from trout_server import schedules; print(schedules.OWN.exists())"], cwd=installed, capture_output=True, text=True)
        self.assertEqual(found.stdout, "True\n", found.stderr)


if __name__ == "__main__":
    unittest.main()
