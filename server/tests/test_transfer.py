"""Moving the organizer's memory and plan. Everything here is made up."""

import json
import subprocess
import unittest

from harness import COMMAND, clean_env
from test_organizer import OrganizerCase

# As the Mac app writes its own files: ISO dates, absent keys for nothing, UUIDs as text.
MEMORY = {"projects": {"/Users/made/up/shop": [{"text": "pnpm test", "topic": "test", "at": "2026-11-02T10:00:00Z"}, {"text": "uses tabs", "topic": "convention", "at": "2026-11-01T10:00:00Z"}],
                       "/Users/made/up/lost": [{"text": "make", "topic": "build", "at": "2026-11-01T10:00:00Z"}]},
          "preferences": [{"text": "likes short answers", "at": "2026-11-01T10:00:00Z"}, {"text": "token=abcdef123456", "at": "2026-11-01T10:00:00Z"}],
          "lessons": [{"text": "look in /Users/made/up/notes first", "at": "2026-11-01T10:00:00Z"}]}
PLAN = {"goal": "open the shop", "tasks": [
    {"id": "api", "title": "Endpoint", "owner": "bravo", "ownerID": "7B0C1A52-0000-4000-8000-000000000000", "deps": [], "status": "running", "ownerWorked": True, "announced": True},
    {"id": "web", "title": "Page", "deps": ["api"], "status": "todo", "folder": "/Users/made/up/shop/web", "brief": "build it", "ownerWorked": False, "announced": False},
    {"id": "docs", "title": "Docs", "deps": [], "status": "todo", "folder": "/Users/made/up/lost", "ownerWorked": False, "announced": False}]}


class TransferTests(OrganizerCase):
    def run_cli(self, *words, code=0):
        done = subprocess.run([COMMAND, "--home", str(self.home), *map(str, words)], env=clean_env(), capture_output=True, text=True)
        self.assertEqual(done.returncode, code, done.stdout + done.stderr)
        return done.stdout + done.stderr

    def test_the_macs_files_come_over_once_with_what_stayed_behind_listed(self):
        window, mac = self.window(), self.root / "mac"
        mac.mkdir()
        (self.work / "shop/web").mkdir(parents=True)
        (mac / "organizer-memory.json").write_text(json.dumps(MEMORY))
        (mac / "organizer-plan.json").write_text(json.dumps(PLAN))
        arguments = ("import", mac, "--map", f"/Users/made/up/shop={self.work}/shop")
        before = window.do("snapshot")
        checked = self.run_cli(*arguments, "--check")
        self.assertIn("Would take over 4 facts and 3 tasks", checked)
        self.assertEqual({**window.do("snapshot")}, before)
        said = self.run_cli(*arguments)
        self.assertEqual(said.replace("Took", "Would take").splitlines()[1:], checked.splitlines()[1:])
        for part in ("not on this server: /Users/made/up/lost (1 facts left out)", "task docs has no folder now", "a password or token", "api was running on the Mac",
                     "names a folder of the Mac: look in /Users/made/up/notes first"):
            self.assertIn(part, said)
        self.assertNotIn("abcdef123456", said)
        self.assertEqual(len(list((self.home / "backups").glob("*before-import.db"))), 1)
        recalled = window.do("organizer.tool", name="recall", arguments={"project": f"{self.work}/shop"})["text"]
        self.assertIn("test: pnpm test", recalled)
        board = window.do("organizer.tool", name="plan", arguments={"action": "show"})["text"]
        self.assertIn("api [blocked] Endpoint · @bravo", board)
        self.assertIn(f"new maker in {self.work}/shop/web", board)
        again = self.run_cli(*arguments)
        self.assertIn("Took over 0 facts and 0 tasks", again)
        self.assertIn("there is one here already", again)
        self.assertEqual(window.do("snapshot")["agents"], [])

    def test_the_notes_come_along_and_older_ones_stay(self):
        window = self.window()
        data = {"format": "tako.organizer", "version": 1, "memory": {}, "plan": {}, "notes": "# Open threads\nask about the shop\ntoken=abcdef123456\n"}
        folder = self.home / "organizer"
        self.assertTrue(window.do("organizer.import", data=data, check=True)["has_notes"])
        self.assertFalse((folder / "notes.md").exists())
        said = window.do("organizer.import", data=data)
        self.assertIn("1 lines of the notes", " ".join(said["notes"]))
        self.assertEqual((folder / "notes.md").read_text(), "# Open threads\nask about the shop\n")
        self.assertFalse(window.do("organizer.import", data=data)["has_notes"])
        window.do("organizer.import", data={**data, "notes": "new"})
        self.assertEqual((folder / "notes.md").read_text(), "new\n")
        self.assertEqual([f.read_text() for f in folder.glob("notes-*.md")], ["# Open threads\nask about the shop\n"])
        self.assertEqual(window.do("organizer.export")["notes"], "new\n")

    def test_folders_of_the_mac_are_matched_by_name_for_a_person_to_confirm(self):
        window, shop = self.window(), self.repo("shop")
        window.do("agent.start", kind="claude", label="bravo", cwd=str(shop))
        data = {"format": "tako.organizer", "version": 1, "memory": MEMORY, "plan": PLAN}
        found = window.do("organizer.import", data=data, check=True)
        folders = {f["path"]: f for f in found["folders"]}
        self.assertEqual(set(folders), {"/Users/made/up/shop", "/Users/made/up/lost"})  # the task's own is inside the shop
        self.assertEqual((folders["/Users/made/up/shop"]["guess"], folders["/Users/made/up/shop"]["here"]), (str(shop), None))
        self.assertIsNone(folders["/Users/made/up/lost"]["guess"])
        self.assertIn(str(shop), found["checkouts"])
        again = window.do("organizer.import", data=data, maps={"/Users/made/up/shop": str(shop)}, check=True)
        self.assertEqual(next(f["here"] for f in again["folders"] if f["path"].endswith("shop")), str(shop))

    def test_a_task_whose_agent_runs_here_goes_on(self):
        window = self.window()
        agent = window.do("agent.start", kind="claude", label="bravo", cwd=str(self.work))["agent"]
        self.wait_state(window, agent["id"], "idle")
        window.do("organizer.import", data={"format": "tako.organizer", "version": 1, "memory": {}, "plan": PLAN})
        task = self.task(window, "api")
        self.assertEqual((task["status"], task["owner"]), ("running", agent["id"]))

    def test_no_part_of_a_plan_or_the_notes_brings_a_secret(self):
        window, key = self.window(), "sk-ant-api03-" + "A1b2C3d4" * 6
        plan = {"goal": key, "tasks": [{"id": "one", "title": "use " + key, "note": key, "brief": key, "deps": [], "status": "todo"}]}
        notes = "fine\n-----BEGIN MADE UP PRIVATE KEY-----\nbm90IGEga2V5\n-----END MADE UP PRIVATE KEY-----\nalso fine"
        window.do("organizer.import", data={"format": "tako.organizer", "version": 1, "memory": {}, "plan": plan, "notes": notes})
        out = window.do("organizer.export")
        self.assertNotIn(key, str(out))
        self.assertEqual(out["notes"].split(), ["fine", "also", "fine"])
        self.assertEqual(out["plan"]["tasks"][0]["title"], "Task one")

    def test_a_moved_plan_goes_on_after_the_owners_yes_to_the_group(self):
        window = self.window()
        plan = {"tasks": [{"id": "one", "title": "One", "deps": [], "status": "todo", "folder": str(self.work), "brief": "do it"},
                          {"id": "two", "title": "Two", "deps": ["one"], "status": "todo", "folder": str(self.work), "brief": "then this"}]}
        window.do("organizer.import", data={"format": "tako.organizer", "version": 1, "memory": {}, "plan": plan})
        self.naib(window)
        self.assertEqual([a["label"] for a in window.do("snapshot")["agents"]], ["naib"])
        self.call(window, "request_group", name="shop", reason="the plan", helpers=2)
        asked = self.until(lambda: next((a for a in window.do("snapshot")["approvals"] if a["state"] == "pending"), None), "no card")
        self.assertEqual(self.task(window, "one")["status"], "todo")
        window.do("approval.answer", approval=asked["id"], decision="allow")
        self.until(lambda: self.task(window, "one")["owner"], "the first step never began")
        self.assertEqual(self.task(window, "two")["status"], "todo")

    def test_naib_starts_in_a_folder_of_its_own(self):
        window = self.window()
        agent = window.do("agent.start", kind="claude", label="naib", organizer=True, task="you moved here")["agent"]
        self.assertEqual(agent["cwd"], str((self.home / "organizer").resolve()))
        # The handoff is the app's, not something the user said.
        self.assertEqual([m["sender"]["kind"] for m in window.do("snapshot")["messages"]], ["tako"])  # rebrand:keep: saved in messages
        # Claude asks whether it can trust that folder, with No chosen.
        self.until(lambda: self.prompts("naib"), "the handoff never arrived")
        self.assertEqual([f["chosen"] for f in self.facts("naib") if "trust_key" in f], [0, 1])

    def test_a_folder_an_agent_is_started_in_is_trusted(self):
        window, folder = self.window(), self.root / "stranger"
        folder.mkdir()
        window.do("agent.start", kind="claude", label="api", cwd=str(folder), task="begin")
        self.until(lambda: "begin" in self.prompts("api"), "the brief never arrived")
        self.assertEqual([f["chosen"] for f in self.facts("api") if "trust_key" in f], [0, 1])

    def test_a_long_brief_and_an_unknown_kind_dont_hold_up_the_rest(self):
        window, long = self.window(), "Do this. " * 1200
        plan = {"tasks": [{"id": "big", "title": "Big", "brief": long, "deps": []}, {"id": "odd", "title": "Odd", "kind": "gemini", "deps": ["big"]}]}
        data = {"format": "tako.organizer", "version": 1, "memory": MEMORY, "plan": plan}
        file = self.home / "briefs/big.md"
        checked = window.do("organizer.import", data=data, check=True)
        self.assertFalse(file.exists())
        done = window.do("organizer.import", data=data)
        self.assertEqual((checked["notes"], done["tasks"]), (done["notes"], 2))
        self.assertEqual(file.read_text(), long)
        self.assertTrue(any("odd was meant for gemini" in note for note in done["notes"]))
        self.assertEqual({t["id"]: t["brief"] for t in window.do("snapshot")["tasks"]}["big"], f"Read {file} and do what it says.")
        window.do("organizer.tool", name="plan", arguments={"action": "clear"})
        bad = window.ask("organizer.import", request_id="names-the-task", data={**data, "plan": {"tasks": [{"id": "x", "title": "", "deps": []}]}})
        self.assertIn("task x:", bad["error"]["message"])

    def test_an_export_reads_back_the_same_and_keeps_the_macs_shape(self):
        window = self.window()
        for number in range(3):
            window.do("organizer.tool", name="remember", arguments={"section": "lesson", "text": f"lesson {number}"})
        window.do("organizer.tool", name="remember", arguments={"section": "project", "project": str(self.work), "topic": "test", "text": "make test"})
        window.do("organizer.tool", name="plan", arguments={"action": "add", "goal": "g", "tasks": [{"id": "a", "title": "A"}, {"id": "b", "title": "B", "deps": ["a"]}]})
        file = self.root / "out.json"
        self.run_cli("export", file)
        self.assertEqual(file.stat().st_mode & 0o777, 0o600)
        out = json.loads(file.read_text())
        self.assertEqual(set(out["plan"]["tasks"][1]), {"id", "title", "deps", "status", "ownerWorked", "announced"})
        self.assertRegex(out["memory"]["lessons"][0]["at"], r"^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ$")  # what Swift's .iso8601 reads
        window.do("organizer.tool", name="plan", arguments={"action": "clear"})
        window.do("organizer.tool", name="remember", arguments={"section": "lesson", "text": "lesson", "forget": True})
        self.assertIn("Took over 3 facts and 2 tasks", self.run_cli("import", file))
        back = window.do("organizer.export")
        self.assertEqual({p["text"] for p in back["memory"]["lessons"]}, {"lesson 0", "lesson 1", "lesson 2"})
        self.assertEqual({**back["plan"]["tasks"][0], "announced": True}, out["plan"]["tasks"][0])  # a ready task is told of again after the move
        self.assertEqual((back["plan"]["tasks"][1], back["plan"]["goal"]), (out["plan"]["tasks"][1], "g"))

    def test_a_broken_file_changes_nothing(self):
        window, file = self.window(), self.root / "bad.json"
        before = window.do("snapshot")["facts"]
        for memory, plan in (({"preferences": [{"text": "ok", "at": "2026-11-01T10:00:00Z"}, {"text": "no date"}]}, {}),
                             ({"preferences": [{"text": "ok", "at": "2026-11-01T10:00:00Z"}]}, {"tasks": [{"id": "a", "title": "A", "deps": ["gone"]}]})):
            file.write_text(json.dumps({"format": "tako.organizer", "version": 1, "memory": memory, "plan": plan}))
            self.run_cli("import", file, code=1)
            self.assertEqual(window.do("snapshot")["facts"], before)
        file.write_text("{}")
        self.assertIn("isn't an export", self.run_cli("import", file, code=1))


if __name__ == "__main__":
    unittest.main()
