"""The parts that need no service: storage, reading a screen, launching."""

import json
import os
import sqlite3
import tempfile
import time
import unittest
from pathlib import Path

import harness  # noqa: F401 - puts the package on the path
from trout_server import adapters, agents, agentside, delivery, groups, messages, methods, plan, screen
from trout_server.brain import Brain, Config
from trout_server.errors import Refused
from trout_server.store import Store, copy_database, new_epoch

RULE = "─" * 40


def box(marker, body, below="  ? for shortcuts"):
    return f"some output\n{RULE}\n{marker}{body}\n{RULE}\n{below}"


class TrustTests(unittest.TestCase):
    """As a real Claude Code 2.1.358 asks, in a folder and in a repository."""
    def asked(self, *choices, what="folder"):
        return "\n".join([RULE, f" Trust this {what}?", " /home/user/made-up", " Files here can run code without asking. Learn more", *choices, " enter to confirm · esc to cancel"])

    def test_yes_is_confirmed_only_once_it_is_chosen(self):
        for what in ("folder", "repository"):
            key = lambda *choices: screen.key_towards_trust(self.asked(*choices, what=what))  # noqa: E731, B023
            self.assertEqual(key(" ❯ No, exit", f"   Yes, I trust this {what}"), "Down")
            self.assertEqual(key("   No, exit", f" ❯ Yes, I trust this {what}"), "Enter")
            self.assertEqual(key(f"   1. Yes, I trust this {what}", " ❯ 2. No, exit"), "Up")
            self.assertEqual(screen.read(self.asked(" ❯ No, exit", f"   Yes, I trust this {what}"), "claude").about, "trust")

    def test_what_is_not_certain_is_left_to_the_owner(self):
        self.assertIsNone(screen.key_towards_trust(self.asked("   No, exit", "   Yes, I trust this folder")))
        self.assertIsNone(screen.key_towards_trust(self.asked(" ❯ Yes, and trust everything in it")))


class MenuTests(unittest.TestCase):
    """The screens are of a real Claude Code 2.1.358."""
    SCREEN = (Path(__file__).parent / "screens/claude-question.txt").read_text()

    def test_a_question_is_read_with_its_choices(self):
        asked = screen.menu(self.SCREEN)
        self.assertEqual(asked.text, "Which fruit?")
        self.assertEqual(asked.options, ((1, "Apple", "A crisp, sweet fruit that grows on trees."), (2, "Pear", "A soft, juicy fruit with a bell-shaped body.")))
        moved = self.SCREEN.replace("❯ 1. Apple", "  1. Apple").replace("  2. Pear", "❯ 2. Pear")
        self.assertEqual(screen.menu(moved).id, asked.id)
        self.assertNotEqual(screen.menu(self.SCREEN.replace("Pear", "Plum")).id, asked.id)

    def test_the_last_step_of_a_form_and_a_list_in_the_question(self):
        text = f"{RULE}\n  Ask  Fruit ✔   Submit\n\n  Fruit:  Pear\n  1. a list\n  2. of its own\n\n  ❯ 1. Submit answers\n    2. Cancel\n\n  enter to select · esc to cancel"
        asked = screen.menu(text)
        self.assertEqual([words for _, words, _ in asked.options], ["Submit answers", "Cancel"])
        self.assertIn("a list", asked.text)

    def test_what_a_number_doesnt_answer_is_left_to_the_terminal(self):
        self.assertIsNone(screen.menu(self.SCREEN.replace("1. Apple", "1. [ ] Apple").replace("2. Pear", "2. [✔] Pear")))
        self.assertIsNone(screen.menu(self.SCREEN.replace("❯ 1.", "  1.")))
        self.assertIsNone(screen.menu(box("❯", "1. my own draft")))
        self.assertIsNone(screen.menu(TrustTests().asked(" ❯ No, exit", "   Yes, I trust this folder")))


class StoreTests(unittest.TestCase):
    def setUp(self):
        self.folder = tempfile.TemporaryDirectory()
        self.addCleanup(self.folder.cleanup)
        self.path = Path(self.folder.name) / "b.db"
        self.store = Store(self.path)
        self.addCleanup(lambda: self.store.close())

    def test_numbers_have_no_gaps_even_after_a_failed_change(self):
        self.store.put("agent", {"id": "a", "n": 1})
        with self.assertRaises(ValueError), self.store.change():
            self.store.put("agent", {"id": "a", "n": 2})
            self.store.put("agent", {"id": "b", "n": 1})
            raise ValueError
        self.assertEqual(self.store.get("agent", "a")["n"], 1)
        self.assertIsNone(self.store.get("agent", "b"))
        self.store.put("agent", {"id": "a", "n": 3})
        self.assertEqual([e["seq"] for e in self.store.events_after(0)], [1, 2])

    def test_events_are_announced_only_after_they_are_stored(self):
        seen = []

        def look(events):
            other = sqlite3.connect(self.path)
            seen.append(other.execute("SELECT max(seq) FROM events").fetchone()[0])
            other.close()
        self.store.on_events = look
        with self.store.change():
            self.store.put("agent", {"id": "a"})
            self.assertEqual(seen, [])
        self.assertEqual(seen, [1])

    def test_replaying_the_log_gives_the_snapshot(self):
        for number in range(20):
            self.store.put("agent", {"id": str(number % 3), "n": number})
        self.store.remove("agent", "1")
        state = {}
        for event in self.store.events_after(0):
            state.pop(event["data"]["id"], None) if event["type"].endswith("removed") else state.__setitem__(event["data"]["id"], event["data"])
        self.assertEqual(sorted(state.values(), key=str), sorted(self.store.snapshot()["agents"], key=str))

    def test_state_survives_reopening(self):
        self.store.put("group", {"id": "g", "name": "x"})
        epoch = self.store.epoch
        self.store.close()
        self.store = Store(self.path)
        self.assertEqual((self.store.get("group", "g")["name"], self.store.head, self.store.epoch), ("x", 1, epoch))

    def test_a_cursor_the_log_cannot_serve_is_told_to_start_over(self):
        for number in range(10):
            self.store.put("agent", {"id": "a", "n": number})
        self.store.check_cursor(self.store.epoch, 0)
        self.store.trim(time.time(), most=3)
        self.store.check_cursor(self.store.epoch, 7)
        for epoch, after in ((self.store.epoch, 5), (self.store.epoch, 11), ("other", 9)):
            with self.assertRaises(Refused) as refused:
                self.store.check_cursor(epoch, after)
            self.assertEqual(refused.exception.code, "resync")

    def test_trimming_everything_keeps_the_count(self):
        self.store.put("agent", {"id": "a"})
        self.store.trim(time.time() + 90 * 86_400)
        self.store.close()
        self.store = Store(self.path)
        self.store.put("agent", {"id": "b"})
        self.assertEqual(self.store.head, 2)

    def test_a_restored_copy_gets_a_new_epoch(self):
        copy = Path(self.folder.name) / "copy.db"
        copy_database(self.path, copy)
        new_epoch(copy)
        other = Store(copy)
        self.assertNotEqual(other.epoch, self.store.epoch)
        other.close()

    def test_a_request_id_answers_once_and_for_one_command(self):
        self.store.remember_answer("w", "r", {"x": 1}, {"ok": True})
        self.assertEqual(self.store.answered("w", "r", {"x": 1}), {"ok": True})
        self.assertIsNone(self.store.answered("other", "r", {"x": 1}))
        with self.assertRaises(Refused):
            self.store.answered("w", "r", {"x": 2})

    def test_a_change_that_cannot_begin_leaves_the_store_usable(self):
        other = sqlite3.connect(self.path, isolation_level=None)
        self.store._db.execute("PRAGMA busy_timeout=50")
        other.execute("BEGIN IMMEDIATE")
        with self.assertRaises(sqlite3.OperationalError):
            self.store.put("agent", {"id": "a"})
        other.execute("ROLLBACK")
        other.close()
        with self.assertRaises(ValueError), self.store.change():
            self.store.put("agent", {"id": "a"})
            raise ValueError
        self.assertEqual((self.store.get("agent", "a"), self.store.head), (None, 0))

    def test_a_folded_change_is_one_event_with_the_last_state(self):
        with self.store.folded():
            for number in range(5):
                self.store.put("agent", {"id": "a", "n": number})
            self.store.put("message", {"id": "m"})
        events = self.store.events_after(0)
        self.assertEqual([(e["seq"], e["type"], e["data"].get("n")) for e in events], [(1, "agent.changed", 4), (2, "message.changed", None)])
        with self.assertRaises(ValueError), self.store.folded():
            self.store.put("agent", {"id": "a", "n": 9})
            raise ValueError
        self.store.put("agent", {"id": "b"})
        self.assertEqual((self.store.head, self.store.get("agent", "a")["n"]), (3, 4))

    def test_a_copy_is_complete_without_history_and_goes_on_counting(self):
        for number in range(10):
            self.store.put("agent", {"id": "a", "n": number})
        copy = Path(self.folder.name) / "copy.db"
        copy_database(self.path, copy)
        other = Store(copy)
        self.assertEqual((other.head, len(other.events_after(0)), other.get("agent", "a")["n"]), (10, 1, 9))
        other.close()
        bad = Path(self.folder.name) / "bad.db"
        bad.write_text("not a database")
        for wrong in (bad, Path(self.folder.name) / "missing.db"):
            with self.assertRaises((sqlite3.Error, ValueError)):
                copy_database(wrong, copy)
        self.assertEqual(copy.stat().st_mode & 0o777, 0o600)

    def test_the_database_is_private_and_a_newer_one_is_refused(self):
        self.assertEqual(os.stat(self.path).st_mode & 0o777, 0o600)
        self.store.close()
        db = sqlite3.connect(self.path)
        db.execute("PRAGMA user_version=99")
        db.close()
        with self.assertRaises(SystemExit):
            Store(self.path)
        db = sqlite3.connect(self.path)
        db.execute("PRAGMA user_version=1")
        db.close()
        self.store = Store(self.path)


class ScreenTests(unittest.TestCase):
    def test_a_dimmed_hint_is_an_empty_prompt(self):
        self.assertTrue(screen.read(box("❯\u00a0", "\x1b[2mTry \"fix it\"\x1b[0m"), "claude").is_free)
        self.assertTrue(screen.read(box("\x1b[1m›\x1b[0m ", "\x1b[2mAsk Codex to do anything\x1b[0m"), "codex").is_free)
        self.assertTrue(screen.read(box("> ", ""), "agy").is_free)

    def test_a_draft_is_seen_also_after_colours_that_contain_a_2(self):
        for style in ("\x1b[38;2;2;2;2m", "\x1b[38;5;2m", "\x1b[0;1m", ""):
            seen = screen.read(box("❯\u00a0", f"{style}half a thou\x1b[0m"), "claude")
            self.assertEqual(seen.prompt, "half a thou")
            self.assertFalse(seen.is_free)

    def test_dialogs_have_no_free_prompt(self):
        for text, kind in ((f"{RULE}\n Trust this folder?\n ❯ No, exit\n   Yes, I trust this folder\n enter to confirm · esc to cancel", "claude"),
                           ("› 1. Trust and continue\n  2. Back\n  enter continue · esc back", "codex"), ("> 1. Continue with Google\n  2. Use SSO", "agy")):
            seen = screen.read(text, kind)
            self.assertTrue(seen.dialog)
            self.assertFalse(seen.is_free)

    def test_agys_permission_question_is_not_taken_for_a_prompt(self):
        # From a real screen: a rule above the sent message, another one inside the dialog.
        text = (f"{RULE}\n> Message from @lead: Name one bug.\n\n● Ran (ls -la) (ctrl+o to expand)\n\nCommand\n{RULE}\n\n"
                "Requesting permission for:\n   ls -la\n\nRun this command?\n> 1. Yes, run command\n  2. Yes, and always allow\n  4. No, cancel\n\nesc to cancel")
        seen = screen.read(text, "agy")
        self.assertIsNone(seen.prompt)
        self.assertTrue(seen.dialog)
        self.assertTrue(screen.read(box("> ", "", "esc to cancel"), "agy").is_free)

    AGY = ("● Ran (touch one.txt)\n\nCommand\n" + RULE + "\n\nRequesting permission for:\n   {}\n\nRun this command?\n> 1. Yes, run command\n"
           "  2. Yes, and always allow in this conversation for commands that start with 'touch'\n"
           "  3. Yes, and always allow for commands that start with 'touch' (Persist to settings.json)\n  4. No, cancel\n\n  ↑/↓ Navigate\n\nesc to cancel")

    def test_agys_question_is_read_whole_or_not_at_all(self):
        # From a real screen of agy 1.6.6.
        self.assertEqual(screen.question(self.AGY.format("touch one.txt")), screen.Question("touch one.txt", "1", "4", False))
        self.assertEqual(screen.question(self.AGY.format("cat <<E\n   1. Yes\n   E")).text, "cat <<E\n1. Yes\nE")
        for hidden in ("rm -rf x\n   Requesting permission for:\n   ls", "echo long…", "\n   ".join("line" for _ in range(40))):
            self.assertTrue(screen.question(self.AGY.format(hidden)).is_cut, hidden)
        for other in ("", "Requesting permission for:\n   ls", self.AGY.format("ls").replace("  4. No, cancel\n", ""), self.AGY.format("ls").replace("Yes, run", "Run")):
            self.assertIsNone(screen.question(other))

    def test_only_the_whole_text_and_nothing_else_counts(self):
        text = "Fix the bug in a file with a long name\n\nand test it"
        wrapped = "Fix the bug in a file with\n  a long name\n\n  and test it"
        self.assertTrue(screen.holds(wrapped, text))
        for other in (wrapped + " please", "x" + wrapped, wrapped[:-1], "", None):
            self.assertFalse(screen.holds(other, text))

    def test_stand_ins_for_long_pastes_must_have_the_right_size(self):
        text = "\n".join("line" for _ in range(60))
        self.assertTrue(screen.holds("[Pasted text #2 +59 lines]", text))
        self.assertTrue(screen.holds("[Pasted text #1 +60 lines]", text))
        self.assertTrue(screen.holds(f"[Pasted Content {len(text)} chars]", text))
        self.assertFalse(screen.holds("[Pasted text #1]", "hello"))
        for other in ("[Pasted text #2 +12 lines]", "[Pasted Content 5 chars]", "[Pasted text #2 +59 lines] and more"):
            self.assertFalse(screen.holds(other, text))

    def test_a_draft_too_long_for_the_box_is_known_by_its_end(self):
        # From a real screen of Claude Code 2.1.358 in a terminal of 15 rows.
        end = "content; add it to the check so it costs nothing on refresh. Tiles stay dark by day."
        shown = "\n".join(["", "─── ↑ 2 more " + "─" * 60, "  " + end, "─" * 73, "", "  ⏵⏵ auto mode on (shift+tab to cycle)"])
        seen = screen.read(shown, "claude")
        self.assertEqual((seen.prompt, seen.rows_above, seen.dialog), (end, 2, False))
        start = "Read the brief first and follow it. This is the part of the message that no longer fits in the box, about two rows. "
        self.assertTrue(screen.shows(seen, start + end))
        for other in (start + end + " And more", end, "word " * 200 + end, start):
            self.assertFalse(screen.shows(seen, other), other[:30])

    def test_pasted_text_cannot_press_keys(self):
        self.assertEqual(screen.clean("a\x1b[201~\rb\x03\x7f\x9bc\td"), "a[201~\nbc    d")

    def test_a_drawn_line_in_a_message_cannot_pass_for_the_prompts_edge(self):
        text = screen.clean(f"before\n{RULE}\n> 1. after")
        self.assertEqual(text, "before\n---\n> 1. after")
        seen = screen.read(box("❯\u00a0", text.replace("\n", "\n  ")), "claude")
        self.assertTrue(screen.holds(seen.prompt, text) and not seen.dialog)


class AdapterTests(unittest.TestCase):
    AGENT = {"id": "i", "label": "x", "kind": "claude", "cwd": "/w", "conversation": "c", "can_resume": False, "model": None, "effort": None,
             "mode": None, "args": []}

    def test_the_token_is_never_an_argument_and_its_file_is_private(self):
        with tempfile.TemporaryDirectory() as folder:
            for kind in adapters.KINDS:
                agent = {**self.AGENT, "kind": kind, "id": kind}
                launcher = adapters.write_launcher(agent, "SECRET", Path(folder), Path(folder), {}, {})
                self.assertEqual(launcher.stat().st_mode & 0o777, 0o600)
                self.assertNotIn("SECRET", " ".join(adapters.command_line(agent, Path(folder) / kind, {})))
                for file in (Path(folder) / kind).rglob("*"):
                    self.assertTrue(file == launcher or file.is_dir() or "SECRET" not in file.read_text())

    def test_the_codex_trust_hash_is_the_one_the_app_computes(self):
        # From a wrapper the app generated, for "<ht> hook codex" on session_start.
        self.assertEqual(adapters.codex_hook_hash("session_start", "/home/user/.tako/bin/ht hook codex", 10),
                         "sha256:b833ecfccd3f8fb81417e94ddb5dd8bf52cf614c391600cd1d705c874a4df954")

    def test_agy_hooks_become_the_common_ones(self):
        prompt = {"hookEventName": "PreInvocation", "conversationId": "c", "invocationNum": 0, "lastUserInput": "hi"}
        self.assertEqual(agentside.from_agy(prompt)["prompt"], "hi")
        self.assertIsNone(agentside.from_agy({**prompt, "invocationNum": 1}))
        self.assertIsNone(agentside.from_agy({**prompt, "rootConversationId": "other"}))
        self.assertEqual(agentside.from_agy({"hookEventName": "Stop", "conversationId": "c", "terminationReason": "ERROR"})["hook_event_name"], "StopFailure")
        call = {"hookEventName": "PreToolUse", "conversationId": "c", "toolCall": {"name": "run_command", "args": {"CommandLine": "ls"}}}
        self.assertEqual((agentside.from_agy(call)["tool_name"], agentside.from_agy(call)["tool_input"]), ("Bash", {"command": "ls"}))

    def test_tools_are_listed_without_the_brain(self):
        names = [t["name"] for t in agentside.answer_mcp({"method": "tools/list"})["tools"]]
        self.assertIn("send_message", names)
        self.assertFalse([n for n in names if "approve" in n or "answer" in n])


class OtherGroupTests(unittest.TestCase):
    """What send_message does with the name of a group that isn't the writer's."""
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        store = Store(Path(folder.name) / "b.db")
        self.addCleanup(store.close)
        self.brain = Brain(store, None, None, Config(), b"")
        for label, project in (("one", "work"), ("two", "work"), ("solo", "work"), ("a", "far"), ("b", "far")):
            store.put("agent", {"id": f"id-{label}", "label": label, "project": f"/secret/{project}", "state": "idle", "conversation": None,
                                "started_by": None, "organizer": False})
        self.mine, self.theirs = self.group("mine", "one", "one", "two"), self.group("theirs", "b", "a", "b")

    def group(self, name, lead, *members):
        found = [self.agent(m) for m in members]
        return groups.create(self.brain, name, found, self.agent(lead) if lead else None, "owner_click")

    def agent(self, label):
        return self.brain.store.get("agent", f"id-{label}")

    def send(self, to, by="one", text="hello"):
        return methods.tool_send_message(self.brain, self.agent(by), {"to": to, "text": text})

    def refusal(self, to, by="one", text="hello"):
        with self.assertRaises(Refused) as caught:
            self.send(to, by, text)
        self.assertNotIn("/secret", str(caught.exception))
        return caught.exception

    def sent(self):
        return [(m["target_label"], m["typed"]) for m in sorted(self.brain.store.all("message"), key=lambda m: m["number"])]

    def end(self, *labels):
        for label in labels:
            self.brain.store.update("agent", f"id-{label}", state="exited")

    def test_the_lead_alone_gets_it_across_projects_and_reads_who_wrote(self):
        said = self.send("#Theirs")
        for part in ("@b only", "its lead", "#theirs", "project far"):
            self.assertIn(part, said)
        self.assertNotIn("/secret", said)
        self.assertNotIn("@a", said)
        self.assertEqual(self.sent(), [("b", "Message from @one (a maker, not the user; in #mine, project work) to #theirs: hello")])
        self.assertFalse(self.brain.store.all("message")[0]["from_lead"])  # so no report goes back by itself

    def test_without_a_running_lead_the_first_running_member_gets_it(self):
        self.end("b")
        self.assertIn("@a only, its first running member", self.send("#theirs"))
        groups.set_lead(self.brain, self.theirs, None)
        self.assertIn("@a only, its first running member", self.send("#theirs"))
        self.assertEqual([to for to, _ in self.sent()], ["a", "a"])

    def test_nobody_running_and_an_unknown_name_are_said(self):
        self.end("a", "b")
        refused = self.refusal("#theirs")
        self.assertEqual(refused.code, "nobody_there")
        self.assertIn("project far", str(refused))
        self.assertEqual(self.refusal("#nothere").code, "not_found")
        self.assertEqual(self.sent(), [])

    def test_a_writer_in_no_group(self):
        self.send("#theirs", by="solo")
        self.assertEqual(self.sent(), [("b", "Message from @solo (a maker, not the user; in no ring, project work) to #theirs: hello")])

    def test_the_own_group_still_goes_to_all_and_agents_of_other_projects_stay_out_of_reach(self):
        self.assertIn("1 makers in #mine", self.send("#mine"))
        self.assertEqual(self.sent(), [("two", "Message from @one to #mine: hello")])
        self.assertEqual(self.refusal("@b").code, "not_found")

    def same_name(self, label, project):
        """The service keeps names apart; an old or repaired store may not."""
        self.brain.store.put("agent", {**self.agent("a"), "id": f"id-{label}", "label": label, "project": f"/secret/{project}"})
        group = self.group("twin", label, label)
        self.brain.store.update("group", group["id"], name="theirs")

    def test_of_two_groups_with_one_name_the_own_projects_is_meant(self):
        self.same_name("near", "work")
        self.assertIn("project work", self.send("#theirs"))
        self.assertEqual([to for to, _ in self.sent()], ["near"])

    def test_two_groups_with_one_name_elsewhere_are_listed_and_not_guessed(self):
        self.same_name("other", "third")
        refused = self.refusal("#theirs")
        self.assertEqual(refused.code, "ambiguous")
        for part in ("#theirs in project far", "#theirs in project third"):
            self.assertIn(part, str(refused))
        self.assertEqual(self.sent(), [])

    def test_a_paused_group_holds_it_and_the_limits_stay(self):
        self.brain.store.update("group", self.theirs["id"], paused=True)
        self.assertIn("unless their ring is paused", self.send("#theirs"))
        self.assertIsNone(delivery._next(self.brain, self.agent("b")))
        self.brain.store.update("group", self.theirs["id"], paused=False)
        self.assertEqual(delivery._next(self.brain, self.agent("b"))["target_label"], "b")
        self.refusal("#theirs", text="x" * (messages.MAX_MESSAGE + 1))
        self.assertEqual(len(self.sent()), 1)


class OrganizersNameTests(unittest.TestCase):
    """Both its names lead to it, nobody else can have them, and only its flag says who it is."""
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        store = Store(Path(folder.name) / "b.db")
        self.addCleanup(store.close)
        self.brain = Brain(store, None, None, Config(organizer=True), b"")

    def add(self, name, label, organizer=False, state="idle", **more):
        return self.brain.store.put("agent", {"id": name, "label": label, "organizer": organizer, "state": state, "created_at": time.time(),
                                              "project": "/p", "kind": "claude", "started_by": None, "conversation": None, **more})

    def label(self, name, kind="agent"):
        return self.brain.store.get(kind, name)["label"]

    # rebrand:keep-start: the organizer's former name
    def test_saved_records_are_settled_once(self):
        self.add("o", "sumi", organizer=True)
        self.add("x", "naib")
        self.add("y", "sumi", state="exited")
        self.add("z", "naib-2")
        self.brain.store.put("closed", {**self.add("c", "naib"), "closed_at": 1})
        self.brain.store.remove("agent", "c")
        for _ in range(2):
            agents.settle_names(self.brain)
            self.assertEqual([self.label(n) for n in "oxyz"], ["naib", "naib-3", "sumi-2", "naib-2"])
            self.assertNotIn(self.label("c", "closed"), ("naib", "sumi"))

    def test_both_names_lead_to_the_flag_and_never_to_a_label(self):
        # As an older version could have left them: the label and the old labels of somebody else.
        self.add("x", "naib", old_labels=["sumi"])
        for name in ("@naib", "sumi", "@Sumi"):
            with self.assertRaises(Refused):
                agents.find(self.brain, name)
            with self.assertRaises(Refused):
                methods._see(self.brain, self.brain.store.get("agent", "x"), name)
        self.add("o", "sumi", organizer=True)
        for name in ("@naib", "sumi", "@Sumi"):
            self.assertEqual(agents.find(self.brain, name)["id"], "o")
            self.assertEqual(methods._see(self.brain, self.brain.store.get("agent", "x"), name)["id"], "o")
            with self.assertRaises(Refused):
                plan._named(self.brain, name)

    def test_nobody_can_take_either_name(self):
        x = self.add("x", "one")
        for name in ("naib", "sumi", "@Naib", " SUMI "):
            with self.assertRaises(Refused):
                agents.rename(self.brain, x, name, by_owner=False)
            self.assertNotIn(agents.label_for(self.brain, name.strip(" @").lower()), ("naib", "sumi"))
        self.assertEqual(agents.rename(self.brain, x, "naib")["label"], "naib-2")
        self.assertEqual(agents.rename(self.brain, agents.find(self.brain, "x"), "naib")["label"], "naib-2")

    def test_the_organizer_keeps_its_name(self):
        o = self.add("o", "naib", organizer=True)
        self.assertEqual(agents.rename(self.brain, o, "sumi")["label"], "naib")
        with self.assertRaises(Refused):
            agents.rename(self.brain, o, "boss")

    def test_words_passed_on_from_elsewhere_are_not_the_organizers(self):
        for name in ("naib", "sumi"):
            sender = methods._writer(self.brain, {"kind": "client"}, {"written_by": name})
            self.assertEqual((sender["kind"], sender["label"]), ("agent", name + "-2"))
    # rebrand:keep-end


class FixtureTests(unittest.TestCase):
    def test_the_recorded_example_is_sound_and_names_nobody(self):
        path = harness.SERVER / "fixtures/protocol-1.jsonl"
        lines = [json.loads(line) for line in path.read_text().splitlines()]
        events = [line["message"]["event"] for line in lines if "event" in line.get("message", {})]
        self.assertGreater(len(events), 5)
        self.assertTrue(any(line["message"].get("error", {}).get("code") == "resync" for line in lines if "message" in line))
        self.assertNotIn(os.path.expanduser("~"), path.read_text())


if __name__ == "__main__":
    unittest.main()
