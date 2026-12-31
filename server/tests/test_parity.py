"""What agents had in Sandtrout 0.2.0 and bugs seen in real use: on the brain they work, or are gone."""

import json
import sqlite3
import signal
import subprocess
import sys
import time
import unittest
import uuid
from pathlib import Path

from harness import SERVER, BrainCase, clean_env
from trout_server import board, facts, screen, work

SCREENS = Path(__file__).with_name("screens")


def shown(name):
    return (SCREENS / f"{name}.txt").read_text()


class ScreenTests(unittest.TestCase):
    """Screens copied from the real programs."""

    def test_claudes_own_grey_suggestion_is_an_empty_prompt(self):
        text = shown("claude-suggestion")
        self.assertIn("start item two", text)
        self.assertTrue(screen.read(text, "claude").is_free)

    def test_the_same_words_typed_by_the_owner_are_not(self):
        text = shown("claude-suggestion").replace("\x1b[2mstart item two", "start item two")
        self.assertEqual(screen.read(text, "claude").prompt, "start item two")

    def test_agys_list_of_running_commands_is_not_a_question(self):
        seen = screen.read(shown("agy-command-panel"), "agy")
        self.assertEqual((seen.prompt, seen.dialog, seen.busy), ("", False, True))

    def test_compacting_is_work_but_only_where_the_program_says_so(self):
        seen = screen.read(shown("claude-compacting"), "claude")
        self.assertEqual((seen.prompt, seen.busy, seen.is_compacting), ("", True, True))
        seen = screen.read(shown("codex-compacting"), "codex")
        self.assertEqual((seen.prompt, seen.busy, seen.is_compacting), ("", True, True))
        rule = "─" * 40
        self.assertFalse(screen.read(f"The log says: Compacting context\n{rule}\n› \n{rule}\n", "codex").is_compacting)

    def test_agy_asking_for_trust_waits_for_the_owner(self):
        seen = screen.read(shown("agy-trust"), "agy")
        self.assertEqual((seen.dialog, seen.about), (True, "trust"))

    def test_agys_real_question_still_is_one(self):
        self.assertTrue(screen.read(shown("agy-question"), "agy").dialog)
        self.assertEqual(screen.question(shown("agy-question")).text, "sleep 12")


class StatusTests(BrainCase):
    def test_an_agent_that_waits_for_its_own_command_has_not_finished(self):
        window = self.window()
        agent = self.start(window, "api")
        window.do("message.send", to="@api", text="background 14")
        waits = self.until(lambda: (a := self.record(window, "agent", agent["id"])).get("waits_for") and a)
        self.assertEqual((waits["state"], waits["waits_for"], waits["last_reply"]), ("working", ["the long tests"], "started the long tests"))
        self.until(lambda: len(self.prompts("api")) == 2, seconds=25)
        done = self.wait_state(window, agent["id"], "idle")
        self.assertIsNone(done["waits_for"])
        window.drain(window.ask("subscribe", epoch=window.hello["epoch"], after=0)["result"]["head"])
        states = [e["data"]["state"] for e in window.events if e["type"] == "agent.changed"]
        changes = [s for i, s in enumerate(states) if i == 0 or s != states[i - 1]]
        self.assertEqual(changes, ["starting", "idle", "working", "idle"])

    def test_an_agent_that_compacts_at_rest_works_and_ends_without_a_report(self):
        window = self.window()
        agent = self.start(window, "api")
        window.do("message.send", to="@api", text="compact 6")
        self.until(lambda: (a := self.record(window, "agent", agent["id"]))["state"] == "working" and a["activity"] == "compacts its conversation")
        self.assertIn("result", window.ask("agent.interrupt", agent="@api", request_id=str(uuid.uuid4())))
        self.wait_state(window, agent["id"], "idle")
        self.assertIsNone(self.record(window, "agent", agent["id"])["last_reply"])

    def test_a_message_reaches_an_agent_that_waits_for_its_own_command(self):
        window = self.window()
        self.start(window, "api")
        window.do("message.send", to="@api", text="background 60")
        self.until(lambda: self.record(window, "agent", self.id_of(window, "api")).get("waits_for"))
        sent = window.do("message.send", to="@api", text="hello")["message"]
        self.wait_message(window, sent["id"], "read")

    def test_an_agent_reaches_another_in_the_middle_of_its_turn(self):
        window = self.window()
        self.start(window, "api")
        self.start(window, "web")
        window.do("message.send", to="@api", text="work 8")
        self.until(lambda: self.record(window, "agent", self.id_of(window, "api"))["state"] == "working")
        window.do("message.send", to="@web", text='call send_message {"to": "@api", "text": "the word is banana"}')
        note = self.until(lambda: next((m for m in window.ask("snapshot")["result"]["messages"] if m["text"] == "the word is banana"), None))
        self.wait_message(window, note["id"], "read")
        self.assertEqual(self.record(window, "agent", self.id_of(window, "api"))["state"], "working")

    def test_an_old_closing_message_is_marked_as_old(self):
        window = self.window()
        agent = self.start(window, "api")
        self.start(window, "web")
        window.do("message.send", to="@api", text="say the first report")
        self.until(lambda: self.record(window, "agent", agent["id"])["last_reply"] == "the first report")
        window.do("message.send", to="@api", text="work 6")
        working = self.wait_state(window, agent["id"], "working")
        self.assertLess(working["last_reply_at"], working["turn_began_at"])
        window.do("message.send", to="@web", text='call read_agent {"agent": "@api"}')
        said = self.until(lambda: next((f["said"] for f in self.facts("web") if f.get("tool") == "read_agent"), None))
        self.assertIn("before its latest turn began", said)

    def id_of(self, window, label):
        return next(a["id"] for a in window.ask("snapshot")["result"]["agents"] if a["label"] == label)


class ClaimPathTests(unittest.TestCase):
    """The rules of 0.2.0."""

    def test_paths_start_at_the_repository(self):
        roots = ["/p/.claude/worktrees/x", "/p"]
        for raw, wanted in (("./src/auth/", "src/auth"), ("/p/src/a.ts", "src/a.ts"), ("/p/.claude/worktrees/x/src/a.ts", "src/a.ts"),
                            ("../else", None), ("/etc/passwd", None), ("", None), ("/p", None), ("a\nb", None), ("src/**/*.ts", "src/**/*.ts")):
            self.assertEqual(board.normalized(raw, roots), wanted, raw)

    def test_what_overlaps(self):
        for a, b in (("src", "src/a.ts"), ("src/a.ts", "src/a.ts"), ("src/*.ts", "src/a.ts"), ("src/**/*.ts", "src/b/c.ts"), ("src/*.ts", "src"), ("src/*.ts", "src/x/*.md"), ("*.md", "src/*.ts")):
            self.assertTrue(board.overlaps(a, b) and board.overlaps(b, a), (a, b))
        for a, b in (("src/a.ts", "src/ab.ts"), ("src", "srcs/a"), ("src/*.ts", "docs/a.ts"), ("src/*.ts", "docs/*.ts"), ("src/*.ts", "src/a.md")):
            self.assertFalse(board.overlaps(a, b) or board.overlaps(b, a), (a, b))


class ProjectCase(BrainCase):
    def setUp(self):
        super().setUp()
        subprocess.run(["git", "init", "-q", str(self.work)], check=True)
        subprocess.run(["git", "-C", str(self.work), "-c", "user.name=t", "-c", "user.email=t@example.com", "commit", "-qm", "start", "--allow-empty"], check=True)
        self.main = self.window()

    def team(self, agent, **args):
        """One team_board call by an agent, through its real tool."""
        before = len(self.said(agent))
        self.main.do("message.send", to=f"@{agent}", text="call team_board " + json.dumps(args))
        return self.until(lambda: self.said(agent)[before:])[0]

    def said(self, agent):
        return [f["said"] for f in self.facts(agent) if f.get("tool") == "team_board"]

    def listed(self, agent):
        self.main.do("message.send", to=f"@{agent}", text="call list_agents {}")
        return self.until(lambda: next((f["said"] for f in self.facts(agent) if f.get("tool") == "list_agents"), None))


class BoardTests(ProjectCase):
    def test_a_reserved_file_is_refused_to_everybody_in_the_project_whatever_the_group(self):
        for label in ("api", "web", "doc"):
            self.start(self.main, label)
        self.main.do("group.create", name="one", members=["@api"])
        self.main.do("group.create", name="two", members=["@web"])
        self.assertIn("Claimed for 120 min: src/auth", self.team("api", action="claim", paths=["./src/auth/"]))
        for other in ("web", "doc"):
            self.assertIn("NOT claimed: src/auth/login.ts is held by @api (src/auth)", self.team(other, action="claim", paths=["src/auth/login.ts"]))
        self.until(lambda: any("I'd like to edit src/auth/login.ts" in p for p in self.prompts("api")))
        self.assertIn("claims: src/auth", self.listed("web"))
        self.assertIn("Released src/auth", self.team("api", action="release"))
        self.assertIn("Claimed", self.team("web", action="claim", paths=["src/auth/login.ts"]))

    def test_the_holder_is_asked_once(self):
        self.start(self.main, "api")
        self.start(self.main, "web")
        self.team("api", action="claim", paths=["a.ts"])
        self.team("web", action="claim", paths=["a.ts"])
        self.team("web", action="claim", paths=["a.ts"])
        asked = [m for m in self.main.ask("snapshot")["result"]["messages"] if "I'd like to edit" in m["text"]]
        self.assertEqual(len(asked), 1)

    def test_each_group_has_its_own_notes_and_the_rest_share_the_projects(self):
        for label in ("api", "web", "doc"):
            self.start(self.main, label)
        group = self.main.do("group.create", name="one", members=["@api"])["group"]
        self.assertIn("note 1 on the #one board", self.team("api", action="note", text="the API is /v2", decision=True))
        self.assertIn("Already there, as note 1", self.team("api", action="note", text="the API is /v2"))
        self.team("web", action="note", text="tabs, not spaces")
        self.assertIn("tabs, not spaces", self.team("doc", action="read"))
        self.assertNotIn("/v2", self.team("doc", action="read"))
        mine = self.team("api", action="read")
        self.assertIn("DECISION: the API is /v2", mine)
        self.assertIn('board "project"', mine)
        self.assertIn("tabs, not spaces", self.team("api", action="read", board="project"))
        seen = self.main.ask("board.read", group="#one")["result"]
        self.assertEqual([(n["kind"], n["author"], n["text"]) for n in seen["notes"]], [("decision", "api", "the API is /v2")])
        self.main.do("group.delete", group=group["id"])
        self.assertIn("(#one) the API is /v2", self.team("api", action="read"))

    def test_notes_and_claims_outlast_a_restart_and_claims_end_with_their_agent(self):
        agent = self.start(self.main, "api")
        self.team("api", action="note", text="keep me")
        self.team("api", action="claim", paths=["src/*.ts"])
        self.stop_service()
        self.start_service()
        self.main = self.window()
        kept = self.main.ask("snapshot")["result"]
        self.assertEqual(([n["text"] for n in kept["notes"]], [c["path"] for c in kept["claims"]]), (["keep me"], ["src/*.ts"]))
        self.main.do("agent.stop", agent=agent["id"])
        self.until(lambda: not self.main.ask("snapshot")["result"]["claims"])

    def test_the_old_board_carries_over_once(self):
        saved = [{"author": "bravo", "text": "from 0.2.0", "date": "2026-12-01T10:00:00Z", "id": 7}, {"strange": True}, {"author": "x", "text": "no date"}]
        file = self.work / ".git/tako-board.json"
        file.write_text(json.dumps(saved))
        project = str(self.work)
        notes = self.main.ask("board.read", project=project)["result"]["notes"]
        self.assertEqual([(n["author"], n["text"]) for n in notes], [("bravo", "from 0.2.0"), ("x", "no date")])
        self.assertEqual(notes[0]["at"], 1796119200)
        self.main.do("board.remove", note=notes[0]["id"])
        self.stop_service()
        self.start_service()
        self.main = self.window()
        self.assertEqual(len(self.main.ask("board.read", project=project)["result"]["notes"]), 1)
        self.assertEqual(json.loads(file.read_text()), saved)
        mac = [*saved, {"author": "chat", "text": "from the Mac", "date": "2026-12-02T10:00:00Z", "id": 8}]
        self.assertEqual(self.main.do("board.import", project=project, source="mac:/Users/x/p/.git/tako-board.json", notes=mac)["imported"], 2)
        self.assertEqual(self.main.do("board.import", project=project, source="mac:/Users/x/p/.git/tako-board.json", notes=mac)["imported"], 0)

    def _old_notes(self, count):
        return [{"author": "bravo", "text": f"old {i}", "date": f"2026-05-01T10:{i // 60:02}:{i % 60:02}Z"} for i in range(count)]

    def _texts(self):
        return [n["text"] for n in self.main.ask("board.read", project=str(self.work))["result"]["notes"]]

    def _posts(self, *texts):
        for text in texts:
            self.main.do("board.post", project=str(self.work), text=text, decision=True)

    def test_old_notes_never_push_out_what_was_decided_since(self):
        decided, later = [f"decided {i}" for i in range(3)], [f"later {i}" for i in range(3)]
        self._posts(*decided)
        self.assertEqual(self.main.do("board.import", project=str(self.work), source="mac:p:1", notes=self._old_notes(197))["imported"], 197)
        self._posts(*later)
        texts = self._texts()
        self.assertEqual((len(texts), [t for t in texts if not t.startswith("old")]), (200, [*decided, *later]))
        self.assertNotIn("old 2", texts)
        self.assertIn("old 3", texts)

    def test_only_old_notes_that_stayed_are_counted(self):
        self._posts(*(f"new {i}" for i in range(198)))
        project = str(self.work)
        self.assertEqual(self.main.do("board.import", project=project, source="mac:p:1", notes=self._old_notes(5))["imported"], 2)
        self.assertEqual(self._texts()[-2:], ["old 3", "old 4"])
        self.assertEqual(self.main.do("board.import", project=project, source="mac:p:2", notes=self._old_notes(3))["imported"], 0)
        self.assertEqual(len([t for t in self._texts() if t.startswith("new")]), 198)

    def test_a_board_the_service_takes_over_itself_counts_as_old_too(self):
        self._posts("decided first")
        (self.work / ".git/tako-board.json").write_text(json.dumps(self._old_notes(205)))
        self.stop_service()
        self.start_service()
        self.main = self.window()
        self._posts("decided later")
        texts = self._texts()
        self.assertEqual((len(texts), "decided first" in texts, "decided later" in texts, "old 6" in texts, "old 7" in texts), (200, True, True, False, True))

    def test_a_new_agent_reads_the_latest_and_not_what_came_in_last(self):
        self._posts("the API is /v2")
        self.main.do("board.import", project=str(self.work), source="mac:p:1", notes=self._old_notes(9))
        self.start(self.main, "api", task="say hello")
        first = self.until(lambda: self.prompts("api"))[0]
        self.assertIn("the API is /v2", first)
        self.assertIn("old 8", first)
        self.assertNotIn("old 4", first)
        self.assertIn("the API is /v2", self.team("api", action="read"))

    def test_the_owner_writes_removes_and_releases(self):
        self.start(self.main, "api")
        note = self.main.do("board.post", project=str(self.work), text="ship on friday", decision=True)["note"]
        self.assertIn("ship on friday", self.team("api", action="read"))
        self.main.do("board.remove", note=note["id"])
        self.team("api", action="claim", paths=["a.ts"])
        claim = self.main.ask("board.read", project=str(self.work))["result"]["claims"][0]
        self.main.do("claim.release", claim=claim["id"])
        self.until(lambda: any("The user released your claim on a.ts" in p for p in self.prompts("api")))

    def test_a_new_agents_task_comes_with_the_board(self):
        self.main.do("board.post", project=str(self.work), text="the API is /v2")
        self.start(self.main, "api", task="say hello")
        first = self.until(lambda: self.prompts("api"))[0]
        self.assertTrue(first.startswith("say hello") and "the API is /v2" in first, first)


class FactTests(unittest.TestCase):
    """What the real programs write, cut down."""

    def test_which_commands_are_tests(self):
        for command in ("pytest -q", "cd a && npm test", "CI=1 pnpm --filter api test", "npx playwright test", "python3 -m unittest discover", "timeout 600 swift test",
                        "bash -c 'npm run test:unit'", "make -C dir test", "./node_modules/.bin/jest a", "(cd x; go test ./...) | tail"):
            self.assertTrue(facts.runs_tests(command), command)
        for command in ("ls tests/", "grep test a", 'git commit -m "add tests"', "echo 'open", "npm run build", ""):
            self.assertFalse(facts.runs_tests(command), command)

    def test_a_test_run_is_passed_failed_or_unknown_and_never_guessed(self):
        def run(program, name="PostToolUse", **more):
            found = facts.test_run({"hook_event_name": name, "tool_name": "Bash", "tool_input": {"command": "pytest"}, "program": program, **more}, 5.0)
            return found["passed"], found["summary"]
        self.assertEqual(run("claude", tool_response={"stdout": "x\n== 3 passed in 1s ==\n", "stderr": ""}), (True, "== 3 passed in 1s =="))
        self.assertEqual(run("claude", "PostToolUseFailure", error="Exit code 1\n1 failed, 2 passed"), (False, "1 failed, 2 passed"))
        self.assertEqual(run("agy", tool_response="Command exited with code 1.\n2 failed"), (False, "2 failed"))
        self.assertEqual(run("agy", tool_response="Command exited with code 0.\n"), (True, "tests passed"))
        self.assertEqual(run("codex", tool_response={"output": "3 passed", "metadata": {"exit_code": 0}}), (True, "3 passed"))
        self.assertEqual(run("codex", tool_response="something"), (None, "ended, but it isn't known how"))

    def test_todos_of_claude_and_codex(self):
        todos = facts.todos_after(None, {"hook_event_name": "TaskCreated", "task_id": "1", "task_subject": "write it"})
        todos = facts.todos_after(todos, {"hook_event_name": "TaskCreated", "task_id": "2", "task_subject": "test it"})
        todos = facts.todos_after(todos, {"hook_event_name": "TaskCompleted", "task_id": "1"})
        self.assertEqual(facts.todos_text({"todos": todos}), "todos 1/2: test it")
        plan = {"hook_event_name": "PostToolUse", "tool_name": "update_plan", "tool_input": {"plan": [{"step": "a", "status": "completed"}, {"step": "b", "status": "pending"}]}}
        self.assertEqual(facts.todos_text({"todos": facts.todos_after(None, plan)}), "todos 1/2: b")
        self.assertIsNone(facts.todos_text({"todos": facts.todos_after(None, {"hook_event_name": "PostToolUse", "tool_name": "Bash", "tool_input": {}})}))

    def test_codexs_log_knows_whether_the_tests_passed(self):
        def ran(command, code, at):
            return json.dumps({"timestamp": "2026-12-30T21:54:52.437Z", "type": "event_msg", "payload": {"type": "item_completed", "item": {
                "type": "CommandExecution", "command": ["/bin/bash", "-lc", command], "status": "failed" if code else "completed",
                "aggregated_output": "Ran 1 test in 0.000s\n\nFAILED (errors=1)\n" if code else "Ran 1 test\n\nOK\n", "exit_code": code}, "completed_at_ms": at}})
        failed = ran("python3 -m unittest test_tiny", 1, 1798667692436)
        self.assertEqual(facts.codex_test([failed, ran("ls", 0, 1798667693000), "{cut"]), {"passed": False, "summary": "FAILED (errors=1)", "at": 1798667692.436})
        self.assertTrue(facts.codex_test([failed, ran("pytest -q", 0, 1798667699000)])["passed"])
        self.assertIsNone(facts.codex_test([ran("ls", 0, 1), "{}"]))
        # The hook told of the same run a moment later, without its end; a newer run is not overwritten.
        run = facts.codex_test([failed])
        self.assertEqual(facts.newer_test({"passed": None, "summary": "x", "at": run["at"] + 0.1}, run), run)
        later = {"passed": None, "summary": "x", "at": run["at"] + 60}
        self.assertEqual(facts.newer_test(later, run), later)

    def test_usage_of_each_program_and_unknown_where_it_says_nothing(self):
        line = {"cost": {"total_cost_usd": 1.5}, "context_window": {"used_percentage": 42, "context_window_size": 200_000}, "rate_limits": {"five_hour": {"used_percentage": 12, "resets_at": 99}}}
        claude = facts.from_status_line(line, 7.0)
        self.assertEqual((claude["cost_usd"], claude["tokens"], claude["limits"]), (1.5, 84_000, [{"window": "5h", "used_percent": 12.0, "resets_at": 99.0}]))
        self.assertEqual(facts.from_status_line({"context_window": {"used_percentage": None}}, 7.0), {**facts.NO_USAGE, "at": 7.0})
        log = [json.dumps({"type": "turn_context", "payload": {"model": "gpt-5.5", "effort": "high"}}),
               json.dumps({"timestamp": "2026-12-30T20:00:00Z", "payload": {"type": "token_count", "info": {"last_token_usage": {"total_tokens": 50}, "model_context_window": 200},
                                                                             "rate_limits": {"primary": {"used_percent": 3, "window_minutes": 300}, "secondary": {"used_percent": 9, "window_minutes": 10080}}}}), "{cut"]
        usage, model = facts.from_codex_log(log)
        self.assertEqual((usage["context_percent"], usage["cost_usd"], [w["window"] for w in usage["limits"]], model), (25.0, None, ["5h", "week"], "gpt-5.5"))
        self.assertEqual(facts.from_codex_log(["{}"]), (None, None))
        self.assertIsNone(facts.from_agy({"command": {}}))

    def test_a_patch_is_cut_between_files(self):
        text = work.patch_text([("a", "x" * 50), ("b", "y" * 100), ("c", "z" * 10)], limit=80)
        self.assertIn("z" * 10, text)
        self.assertIn("left out, over 80 characters: b", text)


class ToolTests(ProjectCase):
    """wait_for, agent_changes, task_result and the facts, through an agent's real tools."""

    def call(self, agent, tool, /, seconds=20, **args):
        before = len([f for f in self.facts(agent) if f.get("tool") == tool])
        self.main.do("message.send", to=f"@{agent}", text=f"call {tool} " + json.dumps(args))
        return self.until(lambda: [f["said"] for f in self.facts(agent) if f.get("tool") == tool][before:], seconds=seconds)[0]

    def test_waiting_for_another_agent(self):
        self.start(self.main, "api")
        self.start(self.main, "web")
        self.main.do("message.send", to="@web", text="work 4")
        self.until(lambda: self.record(self.main, "agent", self.id_of("web"))["state"] == "working")
        self.assertIn("@web is idle", self.call("api", "wait_for", terminal="@web"))
        self.assertIn("Timed out after 1 s. not yet: @web is idle", self.call("api", "wait_for", terminal="@web", until="exited", timeout=1))
        self.assertIn("that's you", self.call("api", "wait_for", terminal="@api"))

    def test_waiting_for_a_line(self):
        self.start(self.main, "api")
        self.start(self.main, "web")
        self.main.do("message.send", to="@api", text='call wait_for {"terminal": "@web", "pattern": "ban+a[n]a", "timeout": 15}')
        self.until(lambda: self.record(self.main, "agent", self.id_of("api"))["state"] == "working")
        time.sleep(3)  # only lines that come after the wait began count
        self.tmux("send-keys", "-t", self.record(self.main, "agent", self.id_of("web"))["tmux"], "-l", "a banana here")
        self.assertIn("@web printed:", self.until(lambda: [f["said"] for f in self.facts("api") if f.get("tool") == "wait_for"])[0])

    def id_of(self, label):
        return next(a["id"] for a in self.main.ask("snapshot")["result"]["agents"] if a["label"] == label)

    def test_reading_anothers_changes(self):
        git = ["git", "-C", str(self.work), "-c", "user.name=t", "-c", "user.email=t@example.com"]
        (self.work / "a.txt").write_text("one\n")
        subprocess.run([*git, "add", "."], check=True)
        subprocess.run([*git, "commit", "-qm", "first"], check=True)
        self.start(self.main, "api")
        self.start(self.main, "web")
        self.assertIn("Uncommitted changes: none", self.call("web", "agent_changes", terminal="@api"))
        (self.work / "a.txt").write_text("two\n")
        (self.work / "new.txt").write_text("fresh\n")
        said = self.call("web", "agent_changes", terminal="@api", patch=True)
        for part in ("2 files, +1 −1, 1 new", "a.txt +1 −1", "new.txt (new)", "+two", "+fresh"):
            self.assertIn(part, said)
        self.assertNotIn("new.txt", self.call("web", "agent_changes", terminal="@api", paths=["a.txt"]))
        where = self.main.do("agent.start", kind="claude", label="doc", cwd=str(self.work), worktree=True)["agent"]
        self.wait_state(self.main, where["id"], "idle")
        tree = self.record(self.main, "agent", where["id"])["worktree"]
        git[2] = tree
        subprocess.run([*git, "commit", "-qm", "second", "--allow-empty"], check=True)
        said = self.call("web", "agent_changes", terminal="@doc")
        self.assertIn("Commits since", said)
        self.assertIn("second", said)

    def test_a_helpers_result_goes_to_whoever_started_it(self):
        self.start(self.main, "lead")
        self.main.do("group.create", name="team", members=["@lead"], lead="@lead")
        self.call("lead", "start_helper", label="hand", task='call task_result {"status": "blocked", "summary": "no key for the API", "tests": "none ran"}')
        said = self.until(lambda: next((p for p in self.prompts("lead") if "I'm blocked" in p), None))
        self.assertIn("I'm blocked: no key for the API", said)
        self.assertIn("Tests: none ran", said)

    def test_a_wait_the_agent_gave_up_is_over(self):
        agent = self.start(self.main, "api")
        self.start(self.main, "web")
        env = {**clean_env(), "TAKO_BRAIN_HOME": str(self.home), "TAKO_BRAIN_AGENT": agent["id"], "TAKO_BRAIN_TOKEN": self.agent_token(agent["id"])}
        side = subprocess.Popen([sys.executable, "-I", "-S", str(SERVER / "trout_server/agentside.py"), "mcp"], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True, env=env)
        self.addCleanup(side.communicate)

        def say(**message):
            side.stdin.write(json.dumps({"jsonrpc": "2.0", **message}) + "\n")
            side.stdin.flush()
        for number in range(8):
            say(id=number, method="tools/call", params={"name": "wait_for", "arguments": {"terminal": "@web", "until": "exited"}})
        time.sleep(1)
        # Other tools answer meanwhile.
        say(id=20, method="tools/call", params={"name": "list_agents", "arguments": {}})
        self.assertEqual(json.loads(side.stdout.readline())["id"], 20)
        say(id=21, method="tools/call", params={"name": "wait_for", "arguments": {"terminal": "@web"}})
        self.assertIn("8 of your waits", side.stdout.readline())
        for number in range(8):
            say(method="notifications/cancelled", params={"requestId": number})
        for _ in range(8):
            side.stdout.readline()
        time.sleep(0.5)
        say(id=22, method="tools/call", params={"name": "wait_for", "arguments": {"terminal": "@web"}})
        self.assertIn("@web is idle", side.stdout.readline())
        # Giving up while the service is away costs the agent only that wait.
        say(id=23, method="tools/call", params={"name": "wait_for", "arguments": {"terminal": "@web", "until": "exited"}})
        time.sleep(1)
        self.stop_service(signal.SIGKILL)
        time.sleep(1.2)
        say(method="notifications/cancelled", params={"requestId": 23})
        time.sleep(0.5)
        self.assertIsNone(side.poll())
        self.start_service()
        say(id=24, method="tools/call", params={"name": "list_agents", "arguments": {}})
        self.assertIn(24, [json.loads(side.stdout.readline())["id"] for _ in range(2)])

    def test_numbers_reach_the_owner_and_other_agents(self):
        agent = self.start(self.main, "api")
        self.start(self.main, "web")
        folder = self.home / "runtime" / agent["id"]
        command = json.loads((folder / "claude-settings.json").read_text())["statusLine"]["command"]
        env = {**clean_env(), "TAKO_BRAIN_HOME": str(self.home), "TAKO_BRAIN_AGENT": agent["id"], "TAKO_BRAIN_TOKEN": self.agent_token(agent["id"])}
        config = self.root / "config"
        config.mkdir()
        (config / "settings.json").write_text(json.dumps({"statusLine": {"command": "echo mine; cat >/dev/null"}}))
        line = json.dumps({"model": {"id": "claude-haiku-5-5"}, "cost": {"total_cost_usd": 0.5}, "context_window": {"used_percentage": 30, "context_window_size": 1000}})
        shown = subprocess.run(["sh", "-c", command], input=line, capture_output=True, text=True, env={**env, "CLAUDE_CONFIG_DIR": str(config)})
        self.assertEqual(shown.stdout, "mine\n")
        now = self.until(lambda: (a := self.record(self.main, "agent", agent["id"]))["usage"]["at"] and a)
        self.assertEqual((now["usage"]["cost_usd"], now["usage"]["context_percent"], now["model_now"], now["state"]), (0.5, 30, "claude-haiku-5-5", "idle"))
        self.assertIn("context 30% · $0.50", self.listed("web"))

    def test_a_restart_keeps_everything_and_takes_another_model(self):
        agent = self.start(self.main, "api")
        self.start(self.main, "web")
        self.main.do("group.create", name="team", members=["@api", "@web"], lead="@api")
        self.team("api", action="claim", paths=["a.txt"])
        self.main.do("agent.restart", agent=agent["id"], model="opus", mode="plan")
        now = self.until(lambda: (a := self.record(self.main, "agent", agent["id"]))["generation"] == 2 and a["state"] == "idle" and a)
        self.assertEqual((now["model"], now["mode"], now["conversation"], now["label"]), ("opus", "plan", agent["conversation"], "api"))
        everything = self.main.ask("snapshot")["result"]
        self.assertEqual((everything["groups"][0]["lead"], [c["path"] for c in everything["claims"]]), (agent["id"], ["a.txt"]))
        self.assertTrue([f for f in self.facts("api") if f.get("started")][-1]["resumed"])
        self.assertEqual(self.tmux("list-sessions", "-F", "#{session_name}").count(agent["id"][:8]), 1)
        self.assertIn("error", self.main.ask("agent.restart", agent="@api", mode="bypassPermissions", request_id="12345678"))

    def test_a_turn_is_stopped_only_while_there_is_one(self):
        agent = self.start(self.main, "api")
        self.assertEqual(self.main.ask("agent.interrupt", agent="@api", request_id="12345678")["error"]["code"], "not_running")
        self.main.do("message.send", to="@api", text="work 3")
        self.wait_state(self.main, agent["id"], "working")
        self.main.do("agent.interrupt", agent="@api")

    def test_a_resting_prompt_gets_no_key_while_its_command_runs(self):
        agent = self.start(self.main, "api")
        self.main.do("message.send", to="@api", text="background 60")
        self.until(lambda: self.record(self.main, "agent", agent["id"])["waits_for"])
        for hard in (False, True):
            self.assertEqual(self.main.ask("agent.interrupt", agent="@api", hard=hard, request_id=str(uuid.uuid4()))["error"]["code"], "not_running")

    def test_a_closed_agent_is_found_and_opened_again(self):
        agent = self.start(self.main, "api")
        self.main.do("message.send", to="@api", text="say the disk was full")
        self.until(lambda: self.record(self.main, "agent", agent["id"])["last_reply"])
        self.main.do("agent.stop", agent="@api")
        self.wait_state(self.main, agent["id"], "exited")
        self.main.do("agent.close", agent=agent["id"])
        self.assertIsNone(self.record(self.main, "agent", agent["id"]))
        self.assertEqual(self.main.ask("agent.closed", query="nothing like it")["result"]["agents"], [])
        found = self.main.ask("agent.closed", query="DISK full")["result"]["agents"]
        self.assertEqual([(a["id"], a["first_task"]) for a in found], [(agent["id"], "say the disk was full")])
        self.main.do("agent.reopen", agent=agent["id"])
        now = self.wait_state(self.main, agent["id"], "idle")
        self.assertEqual((now["conversation"], now["last_reply"]), (agent["conversation"], "the disk was full"))
        self.assertEqual(self.main.ask("agent.closed")["result"]["agents"], [])

    def test_a_conversation_from_outside_goes_on(self):
        self.start(self.main, "api", conversation="0a1b2c3d-0000-4000-8000-000000000000")
        self.assertTrue(self.facts("api")[0]["resumed"])

    def test_a_groups_messages_are_in_one_place(self):
        for label in ("api", "web", "doc"):
            self.start(self.main, label)
        self.main.do("group.create", name="team", members=["@api", "@web"], lead="@api")
        self.main.do("message.send", to="#team", text="say hello all")
        self.call("api", "send_message", to="@web", text="say between us")
        self.call("doc", "send_message", to="@web", text="say from outside")
        # @web's answer to @api is part of what they say to each other.
        entries = self.until(lambda: len(found := self.main.ask("group.history", group="#team")["result"]["history"]) > 2 and found)
        self.assertEqual([(e["text"], e["to_group"], sorted(t["label"] for t in e["targets"])) for e in entries],
                         [("say hello all", True, ["api", "web"]), ("say between us", False, ["web"]), ("Finished: between us", False, ["api"])])
        self.assertIn("@api to @web: say between us", self.call("web", "read_agent", agent="#team"))
        self.assertIn("only your own ring", self.call("doc", "read_agent", agent="#team"))

    def test_the_list_says_where_each_works_and_what_it_reserved(self):
        self.start(self.main, "api")
        self.start(self.main, "web")
        self.team("api", action="claim", paths=["a.txt"])
        said = self.call("web", "list_agents")
        self.assertIn(str(self.work), said)
        self.assertEqual(said.count("claims: a.txt"), 1)

    def test_the_changes_for_the_owners_card(self):
        self.start(self.main, "api")
        (self.work / "new.txt").write_text("fresh\n")
        found = self.main.ask("agent.changes", agent="@api", patch=True)["result"]["changes"]
        self.assertEqual((found["files"], found["uncommitted"], found["unpushed"]), ([{"path": "new.txt", "added": None, "removed": None, "is_new": True}], 1, 1))
        self.assertIn("+fresh", found["patch"])
        self.assertEqual(list(self.main.ask("agent.work")["result"]["work"].values()), [{"added": 0, "removed": 0, "files": 1, "uncommitted": 1}])

    def test_what_a_dialog_asks_and_why_an_agent_stopped_have_a_kind(self):
        rule = "─" * 40
        for text, kind in ((" Trust this folder?\n ❯ 1. Yes, I trust this folder\n enter to confirm", "trust"), (" 1. Sign in with ChatGPT\n › 2. key\n Press enter to continue", "sign_in"),
                           (" Do you want to proceed?\n ❯ 1. Yes\n enter to confirm", None)):
            self.assertEqual(screen.read(f"{rule}\n{text}", "claude").about, kind, text)
        other = self.start(self.main, "api")
        self.main.do("message.send", to="@api", text="fail Claude usage limit reached")
        self.assertEqual(self.wait_state(self.main, other["id"], "failed")["stop_kind"], "limit")
        self.main.do("message.send", to="@api", text="say fine again")
        self.assertIsNone(self.wait_state(self.main, other["id"], "idle")["stop_kind"])

    def test_an_agent_from_before_the_upgrade_gets_its_numbers_too(self):
        agent = self.start(self.main, "api")
        self.stop_service()
        db = sqlite3.connect(self.home / "brain.db")
        old = {k: v for k, v in json.loads(db.execute("SELECT data FROM records WHERE id = ?", (agent["id"],)).fetchone()[0]).items()
               if k not in ("last_reply_at", "turn_began_at", "waits_for", "todos", "tests", "result", "model_now")}
        with db:
            db.execute("UPDATE records SET data = ? WHERE id = ?", (json.dumps({**old, "usage": {"cost_usd": None, "tokens": None}}), agent["id"]))
        db.close()
        self.start_service()
        self.main = self.window()
        env = {**clean_env(), "TAKO_BRAIN_HOME": str(self.home), "TAKO_BRAIN_AGENT": agent["id"], "TAKO_BRAIN_TOKEN": self.agent_token(agent["id"])}
        subprocess.run([sys.executable, "-I", "-S", str(SERVER / "trout_server/agentside.py"), "statusline"], input='{"cost": {"total_cost_usd": 2}}', text=True,
                       env={**env, "CLAUDE_CONFIG_DIR": str(self.root)}, check=True)
        self.until(lambda: self.record(self.main, "agent", agent["id"])["usage"]["cost_usd"] == 2)
        self.main.do("message.send", to="@api", text="background 1")
        self.until(lambda: self.record(self.main, "agent", agent["id"]).get("waits_for"))
        self.wait_state(self.main, agent["id"], "idle")
        self.assertIn("last heard", self.listed("api"))

    def agent_token(self, agent_id):
        import hashlib
        import hmac
        generation = self.record(self.main, "agent", agent_id)["generation"]
        return hmac.new((self.home / "secret").read_bytes(), f"agent:{agent_id}:{generation}".encode(), hashlib.sha256).hexdigest()


class PlanTests(ProjectCase):
    def configure(self):
        super().configure()
        config = json.loads((self.home / "config.json").read_text())
        (self.home / "config.json").write_text(json.dumps({**config, "organizer": True, "actions": True}))

    def plan(self, **args):
        reply = self.main.ask("organizer.tool", name="plan", arguments=args, request_id=str(uuid.uuid4()))
        return reply["result"]["text"] if "result" in reply else reply["error"]["message"]

    def test_a_tasks_title_and_order_change_alone(self):
        brief = "a long brief that must stay"
        self.plan(action="add", tasks=[{"id": "a", "title": "first"}, {"id": "b", "title": "second", "deps": ["a"], "brief": brief}])
        self.assertIn("b [ready] better", self.plan(action="update", id="b", title="better", deps=[]))
        self.assertIn("after a", self.plan(action="update", id="b", deps=["a"]))
        self.assertIn("loop", self.plan(action="update", id="a", deps=["b"]))
        task = next(t for t in self.main.ask("snapshot")["result"]["tasks"] if t["id"] == "b")
        self.assertEqual((task["title"], task["brief"], task["deps"]), ("better", brief, ["a"]))

    def test_an_agent_the_plan_starts_joins_the_group(self):
        self.plan(action="add", tasks=[{"id": "a", "title": "build it", "folder": str(self.work), "group": "#web", "brief": "say hi"}])
        group = self.until(lambda: next((g for g in self.main.ask("snapshot")["result"]["groups"] if g["name"] == "web"), None))
        self.assertEqual(len(group["members"]), 1)


if __name__ == "__main__":
    unittest.main()
