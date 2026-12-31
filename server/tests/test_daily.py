"""What the owner needs every day: worktrees, closing agents, names, status and ports."""

import os
import subprocess
import time
import unittest
from pathlib import Path
from unittest import mock

from harness import BrainCase, clean_env


class DailyTests(BrainCase):
    def git(self, folder, *args):
        done = subprocess.run(["git", "-c", "user.name=t", "-c", "user.email=t@example.com", "-C", str(folder), *args], capture_output=True, text=True, env=clean_env())
        self.assertEqual(done.returncode, 0, done.stderr)
        return done.stdout.strip()

    def repo(self):
        """A checkout with a remote that has everything in it."""
        folder, remote = self.root / "shop", self.root / "remote.git"
        folder.mkdir()
        subprocess.run(["git", "init", "-q", "--bare", str(remote)], check=True, env=clean_env())
        self.git(folder, "init", "-q")
        (folder / "a.txt").write_text("one\n")
        (folder / ".gitignore").write_text(".env\nbuild/\n")
        (folder / ".env").write_text("X=1\n")
        self.git(folder, "add", ".")
        self.git(folder, "commit", "-qm", "first")
        self.git(folder, "remote", "add", "origin", str(remote))
        self.git(folder, "push", "-q", "origin", "HEAD")
        return folder

    def ended(self, window, folder, label):
        agent = window.do("agent.start", kind="claude", label=label, cwd=str(folder), worktree=True)["agent"]
        self.wait_state(window, agent["id"], "idle")
        window.do("agent.stop", agent=agent["id"])
        return self.wait_state(window, agent["id"], "exited")

    def test_the_owners_agent_can_have_a_worktree_and_closing_removes_it_once_all_is_pushed(self):
        window, folder = self.window(), self.repo()
        agent = self.ended(window, folder, "one")
        tree = Path(agent["worktree"])
        self.assertEqual((agent["project"], agent["cwd"], tree.is_dir()), (str(folder), str(tree), True))
        (tree / "build").mkdir()
        (tree / "build/out").write_text("made")
        (tree / ".env").write_text("X=1\n")  # the same as in the project
        done = window.do("agent.close", agent=agent["id"], request_id="close-once")
        self.assertEqual(done, {"removed": agent["id"], "worktree": "removed", "kept_because": None})
        self.assertEqual(window.do("agent.close", agent=agent["id"], request_id="close-once"), done)
        self.assertFalse(tree.exists())
        self.assertNotIn(agent["branch"], self.git(folder, "branch"))
        self.assertIsNone(self.record(window, "agent", agent["id"]))

    def test_a_worktree_with_anything_that_is_only_there_stays(self):
        window, folder = self.window(), self.repo()

        def commit(tree):
            (tree / "a.txt").write_text("two\n")
            self.git(tree, "commit", "-qam", "second")
        for change, why in ((lambda tree: (tree / "new.txt").write_text("x"), "not committed"), (commit, "1 commit not pushed"),
                            (lambda tree: (tree / ".env").write_text("X=2\n"), ".env is ignored")):
            agent = self.ended(window, folder, "one")
            change(Path(agent["worktree"]))
            done = window.do("agent.close", agent=agent["id"])
            self.assertEqual(done["worktree"], "kept")
            self.assertIn(why, done["kept_because"])
            self.assertTrue(Path(agent["worktree"]).is_dir())
            self.assertIn(agent["branch"], self.git(folder, "branch"))

    def test_a_branch_left_behind_stays_when_it_isnt_pushed(self):
        window, folder = self.window(), self.repo()
        agent = self.ended(window, folder, "one")
        tree = Path(agent["worktree"])
        (tree / "a.txt").write_text("two\n")
        self.git(tree, "commit", "-qam", "second")
        self.git(tree, "checkout", "-q", "--detach", "HEAD~1")
        self.assertEqual(window.do("agent.close", agent=agent["id"])["worktree"], "removed")
        self.assertIn(agent["branch"], self.git(folder, "branch"))

    def test_a_running_agent_or_a_shared_worktree_isnt_closed_away(self):
        window, folder = self.window(), self.repo()
        agent = self.ended(window, folder, "one")
        guest = window.do("agent.start", kind="claude", label="guest", cwd=agent["worktree"])["agent"]
        self.wait_state(window, guest["id"], "idle")
        self.assertEqual(window.ask("agent.close", request_id="close-guest", agent=guest["id"])["error"]["code"], "still_running")
        self.assertIn("@guest", window.do("agent.close", agent=agent["id"])["kept_because"])
        refused = window.ask("agent.start", request_id="no-repository", kind="claude", label="x", cwd=str(self.work), worktree=True)
        self.assertEqual(refused["error"]["code"], "no_repository")

    def test_an_agent_names_itself_until_the_owner_does(self):
        window = self.window()
        one = self.start(window, "one")
        window.do("message.send", to="@one", text='call rename_terminal {"label": "Auth Refactor"}')
        self.until(lambda: self.record(window, "agent", one["id"])["label"] == "auth-refactor")
        self.assertEqual(window.do("message.send", to="@one", text='call set_status {"text": "tests\\npass"}')["message"]["target"], one["id"])
        self.until(lambda: self.record(window, "agent", one["id"]).get("status") == "tests pass")
        window.do("message.send", to="@one", text="something else")
        self.until(lambda: self.record(window, "agent", one["id"]).get("status") is None, "its old status stands over the new work")
        window.do("agent.rename", agent=one["id"], label="mine")
        window.do("message.send", to="@mine", text='call rename_terminal {"label": "other"}')
        self.until(lambda: any("the user named you @mine" in f.get("said", "") for f in self.facts("one")))
        self.assertEqual(self.record(window, "agent", one["id"])["label"], "mine")

    def test_the_port_of_a_server_an_agent_left_running_is_shown_until_it_ends(self):
        window = self.window()
        one = self.start(window, "one")
        window.do("message.send", to="@one", text="serve")
        port = self.until(lambda: [f["port"] for f in self.facts("one") if "port" in f])[0]
        shown = self.until(lambda: self.record(window, "agent", one["id"]).get("ports"))
        self.assertEqual(shown, [{"port": port, "address": "127.0.0.1"}])
        subprocess.run(["pkill", "-f", f"tako-test-server-{one['id']}"], check=True)
        self.until(lambda: self.record(window, "agent", one["id"])["ports"] == [])


class SlowGitTests(BrainCase):
    def start_service(self):
        slow, path = self.root / "slow", os.environ["PATH"]
        slow.mkdir(exist_ok=True)
        (slow / "git").write_text(f'#!/bin/sh\n[ -f {slow}/on ] && sleep 3\nPATH="{path}" exec git "$@"\n')
        (slow / "git").chmod(0o755)
        with mock.patch.dict(os.environ, {"PATH": f"{slow}:{path}"}):
            super().start_service()

    def test_the_owners_message_does_not_wait_for_a_slow_question(self):
        window = self.window()
        one = self.start(window, "one")
        (self.root / "slow/on").touch()
        numbers = [window.send("agent.work")] + [window.send("agent.changes", agent=one["id"]) for _ in range(2)]
        began = time.time()
        sent = window.send("message.send", request_id="m1", to="@one", text="hello")
        answers = []
        while not answers or answers[-1]["id"] != sent:
            answers += [m for m in [window.next()] if "event" not in m]
        self.assertLess(time.time() - began, 1.5)
        self.assertEqual([a["id"] for a in answers], [sent], "it came first")
        while len(answers) < 4:
            answers += [m for m in [window.next()] if "event" not in m]
        self.assertEqual({a["id"] for a in answers}, {*numbers, sent}, "and each question has its answer")

    def test_a_window_that_leaves_with_questions_open_harms_nothing(self):
        window = self.window()
        one = self.start(window, "one")
        (self.root / "slow/on").touch()
        for _ in range(6):
            window.send("agent.changes", agent=one["id"])
        window.close()
        (self.root / "slow/on").unlink()
        self.assertEqual(self.window().do("agent.work")["work"].keys(), {one["id"]})
        self.assertNotIn("Traceback", self.service_log())


class WindowTests(BrainCase):
    def test_words_of_an_agent_elsewhere_are_not_the_owners(self):
        window = self.window()
        one = self.start(window, "one")
        window.do("group.create", name="shop", members=["@one"])
        window.do("group.pause", group="#shop")
        held = [window.do("message.send", to="@one", text="from the mac", written_by="@Bravo")["message"]["id"],
                window.do("group.post", group="#shop", text="to all", written_by="bravo")["messages"][0]]
        window.do("message.send", to="@one", text="mine")
        self.until(lambda: "mine" in self.prompts("one"))
        self.wait_state(window, one["id"], "idle")
        self.assertEqual([self.record(window, "message", m)["state"] for m in held], ["queued", "queued"])
        self.assertFalse(self.record(window, "message", held[1])["from_lead"])
        window.do("group.unpause", group="#shop")
        # Both waited, so they go in together.
        self.until(lambda: any("Message from @bravo: from the mac" in p and "to all" in p for p in self.prompts("one")))
        self.until(lambda: [self.record(window, "message", m)["state"] for m in held] == ["read", "read"])

    def test_restart_works_for_one_that_never_had_a_prompt(self):
        window = self.window()
        agent = self.start(window, "one")
        window.do("agent.stop", agent=agent["id"])
        self.wait_state(window, agent["id"], "exited")
        window.do("agent.resume", agent=agent["id"])
        self.wait_state(window, agent["id"], "idle")
        window.do("message.send", to="@one", text="say hello")
        self.until(lambda: self.record(window, "agent", agent["id"])["last_reply"] == "hello")


if __name__ == "__main__":
    unittest.main()
