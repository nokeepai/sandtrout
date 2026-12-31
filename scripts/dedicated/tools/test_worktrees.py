"""Real git and real folders in a temporary home. Nothing from the network."""

import contextlib
import io
import os
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest import mock

import worktrees

OLD = 1_700_000_000


class WorktreeTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.home = Path(temp.name).resolve()
        (self.home / "shm").mkdir()
        env = {"HOME": str(self.home), "PATH": os.environ["PATH"], "GIT_CONFIG_NOSYSTEM": "1", "TAKO_SHM_DIR": str(self.home / "shm"),
               **{f"GIT_{who}_{what}": "test@example.invalid" for who in ("AUTHOR", "COMMITTER") for what in ("NAME", "EMAIL")}}
        patch = mock.patch.dict(os.environ, env, clear=True)
        patch.start()
        self.addCleanup(patch.stop)
        self.repo = self.home / "work/demo"
        self.git(self.home, "init", "-q", "--bare", "-b", "main", "origin.git")
        self.git(self.home, "init", "-q", "-b", "main", str(self.repo))
        (self.repo / ".gitignore").write_text("node_modules\n.env\nout\n")
        self.git(self.repo, "add", "-A")
        self.git(self.repo, "commit", "-qm", "one")
        self.git(self.repo, "remote", "add", "origin", str(self.home / "origin.git"))
        self.git(self.repo, "push", "-q", "-u", "origin", "main")

    def git(self, folder, *args):
        return subprocess.run(["git", *args], cwd=folder, check=True, capture_output=True, text=True).stdout

    def agent(self, name="fix-0a1b2c3d", folder=".claude/worktrees"):
        path = self.repo / folder / name
        self.git(self.repo, "worktree", "add", "-q", "-b", "worktree-" + name, str(path))
        return path

    def age(self, path):
        for item in (path, *(self.repo / ".git/worktrees" / path.name).rglob("*")):
            os.utime(item, (OLD, OLD))

    def run_it(self, *args):
        out = io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(out):
            code = worktrees.main(list(args))
        return code, out.getvalue()

    def test_a_finished_one_goes_only_when_asked_and_its_branch_stays(self):
        path = self.agent()
        (path / "node_modules/a").mkdir(parents=True)
        (path / "node_modules/a/index.js").write_text("x")
        (path / ".env").write_text("KEY=1")
        self.age(path)
        code, out = self.run_it()
        self.assertEqual(code, 0, out)
        self.assertIn("can go  fix-0a1b2c3d", out)
        self.assertTrue(path.exists())
        code, out = self.run_it("demo", "--remove")
        self.assertEqual(code, 0, out)
        self.assertIn("removed fix-0a1b2c3d", out)
        self.assertFalse(path.exists())
        self.assertIn("worktree-fix-0a1b2c3d", self.git(self.repo, "branch"))

    def assertKept(self, path, reason):
        code, out = self.run_it("--remove")
        self.assertEqual(code, 0, out)
        self.assertIn(f"keep    {path.name}: ", out)
        self.assertIn(reason, out)
        self.assertTrue(path.exists())

    def test_work_is_kept(self):
        for name, reason, make in (
                ("a-00000001", "1 uncommitted files", lambda p: (p / "new.txt").write_text("x")),
                ("b-00000002", "1 uncommitted files", lambda p: (p / ".gitignore").write_text("x")),
                ("c-00000003", "1 ignored files that may be work", lambda p: ((p / "out").mkdir(), (p / "out/report.md").write_text("x"))),
                ("d-00000004", "1 commits aren't on GitHub", lambda p: self.git(p, "commit", "-q", "--allow-empty", "-m", "x")),
                ("e-00000005", "on no branch", lambda p: self.git(p, "checkout", "-q", "--detach")),
                ("f-00000006", "locked", lambda p: self.git(self.repo, "worktree", "lock", str(p)))):
            with self.subTest(name=name):
                path = self.agent(name)
                make(path)
                self.age(path)
                self.assertKept(path, reason)

    def test_agents_that_may_come_back_are_kept(self):
        path = self.agent()
        self.age(path)
        launcher = self.home / ".tako/sessions/tako-0a1b2c3d.sh"
        launcher.parent.mkdir(parents=True)
        launcher.write_text("")
        self.assertKept(path, "still open in Tako")
        launcher.unlink()
        real = worktrees.run
        with mock.patch.object(worktrees, "run", side_effect=lambda c, **k: "" if c[0] == "tmux" else real(c, **k)):
            self.assertKept(path, "still open in Tako")
        inside = subprocess.Popen(["sleep", "30"], cwd=path)
        self.addCleanup(inside.wait)
        self.addCleanup(inside.kill)
        self.assertKept(path, "a program is running in it")

    def test_recent_unnamed_and_foreign_ones_are_kept(self):
        self.assertKept(self.agent(), "used 0 days ago")
        unnamed = self.agent("by-hand")
        self.age(unnamed)
        self.assertKept(unnamed, "still open")
        outside = self.home / "elsewhere-0a1b2c3e"
        self.git(self.repo, "worktree", "add", "-q", "-b", "other", str(outside))
        os.utime(outside, (OLD, OLD))
        self.assertNotIn("elsewhere", self.run_it("--remove")[1])
        self.assertTrue(outside.exists())

    def test_no_answer_means_keep(self):
        path = self.agent(folder=".tako/worktrees")
        self.age(path)
        with mock.patch.object(worktrees, "busy_folders", return_value=None):
            self.assertKept(path, "can't tell which folders are in use")
        real = worktrees.git
        with mock.patch.object(worktrees, "git", side_effect=lambda f, *a: None if a[0] == "status" else real(f, *a)):
            self.assertKept(path, "git can't read it")

    def test_a_setup_under_way_is_not_disturbed(self):
        path = self.agent()
        self.age(path)
        with (self.home / "shm/tako-worktree.lock").open("w") as held:
            worktrees.fcntl.flock(held, worktrees.fcntl.LOCK_EX)
            code, out = self.run_it("--remove")
        self.assertEqual(code, 1)
        self.assertIn("FAILED", out)
        self.assertTrue(path.exists())


if __name__ == "__main__":
    unittest.main()
