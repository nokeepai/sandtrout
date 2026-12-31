"""Uses temporary homes and real git. Nothing from the network, and no Node or npm needed."""

import contextlib
import io
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest
from unittest import mock

import workspace

SECRET = "sk-never-print-this"


class WorkspaceTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.home = Path(temp.name).resolve()
        self.repo = self.home / "work/demo"
        self.tools = {"git": shutil.which("git"), "npm": "/usr/bin/true"}
        self.disk = mock.Mock(free=workspace.FREE_GB * 1_000_000_000)
        env = {"HOME": str(self.home), "PATH": os.environ["PATH"], "GIT_CONFIG_NOSYSTEM": "1"}
        for patch in (mock.patch.dict(os.environ, env, clear=True),
                      mock.patch.object(workspace, "guest_problem", return_value=None),
                      mock.patch.object(workspace.shutil, "disk_usage", return_value=self.disk),
                      mock.patch.object(workspace, "which", side_effect=lambda name: self.tools.get(name)),
                      mock.patch.object(workspace.platform, "machine", return_value="x86_64")):
            patch.start()
            self.addCleanup(patch.stop)
        origin = self.home / "origin.git"
        self.git("init", "-q", "--bare", "-b", "main", str(origin), cwd=self.home)
        self.git("init", "-q", "-b", "main", str(self.repo), cwd=self.home)
        self.git("config", "user.name", "Test")
        self.git("config", "user.email", "test@example.invalid")
        self.git("remote", "add", "origin", str(origin))
        self.write(".gitignore", "node_modules\n.env\n")
        self.commit()
        self.git("push", "-q", "-u", "origin", "main")

    def git(self, *args, cwd=None):
        subprocess.run(["git", *args], cwd=cwd or self.repo, check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)

    def write(self, name, value):
        path = self.repo / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(value if isinstance(value, str) else json.dumps(value))
        return path

    def commit(self):
        self.git("add", "-A")
        self.git("commit", "-q", "-m", "change")

    def check(self, *args):
        out = io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(out):
            code = workspace.main(list(args or ("demo",)))
        return code, out.getvalue()

    def test_pushed_checkout_is_clean(self):
        code, out = self.check()
        self.assertEqual(code, 0, out)
        self.assertIn("branch main, level with origin/main", out)
        for word in ("uncommitted", "on no remote", "stashes", "secrets"):
            self.assertNotIn(word, out)
        self.assertEqual(self.check("--dir", str(self.repo))[0], 0)

    def test_space_on_the_guest_volume_is_required_even_for_clean_checkouts(self):
        self.disk.free -= 1
        code, out = self.check()
        self.assertEqual(code, 1)
        self.assertIn("4,999 MB free. Make at least 5 GB available", out)
        self.assertIn("result: 1 to fix", out)

    def test_unreadable_volume_is_a_readiness_failure(self):
        with mock.patch.object(workspace.shutil, "disk_usage", side_effect=OSError(SECRET)) as usage:
            code, out = self.check()
        usage.assert_called_once_with(self.repo)
        self.assertEqual(code, 1)
        self.assertIn("Couldn't check disk space", out)
        self.assertNotIn(SECRET, out)

    def test_work_that_is_only_here(self):
        self.git("worktree", "add", "-q", "-b", "side", str(self.home / "side"))
        (self.home / "side/new.txt").write_text("x")
        self.write("kept.txt", "x")
        self.git("add", "-A")
        self.git("stash")
        self.write("local.txt", "x")
        self.commit()
        self.write("loose.txt", "x")
        out = self.check()[1]
        for line in ("1 uncommitted paths", "1 other worktrees: 1 with uncommitted work", "1 commits are on no remote",
                     "1 stashes", "ahead 1 with origin/main"):
            self.assertIn(line, out)

    def test_repository_programs_never_run_and_index_stays(self):
        marker = self.home / "ran"
        self.write(".gitattributes", "*.txt filter=spy\n")
        tracked = self.write("a.txt", "one")
        self.commit()
        self.git("config", "filter.spy.clean", f"touch '{marker}'; cat")
        self.git("config", "filter.spy.required", "true")
        self.git("config", "core.fsmonitor", f"touch '{marker}'; false")
        tracked.write_text("two")
        index = (self.repo / ".git/index").read_bytes()
        out = self.check()[1]
        self.assertFalse(marker.exists())
        self.assertEqual((self.repo / ".git/index").read_bytes(), index)
        self.assertIn("1 uncommitted paths", out)
        self.git("status")
        self.assertTrue(marker.exists(), "the trap itself doesn't work")

    def test_secrets_are_counted_not_shown(self):
        self.write("deploy.pem", SECRET)
        self.write(".env.example", "KEY=")
        self.commit()
        self.write(".env", SECRET).chmod(0o644)
        self.write(".env.acme-client", SECRET).chmod(0o600)
        self.git("remote", "add", "other", f"https://user:{SECRET}@example.invalid/x.git")
        out = self.check()[1]
        for line in ("1 tracked files are named like secrets", "1 files named like secrets aren't ignored",
                     "1 ignored files", "1 of them are open", "address may hold a credential"):
            self.assertIn(line, out)
        for hidden in (SECRET, "acme-client", "example.invalid"):
            self.assertNotIn(hidden, out)

    def install(self, installed):
        self.write("package.json", {"engines": {"node": ">=24.0.0"}})
        self.write("package-lock.json", {"packages": {
            "": {}, "node_modules/a": {"version": "2.0.0"},
            "node_modules/b-darwin": {"version": "1.0.0", "os": ["darwin"], "optional": True}}})
        self.write("node_modules/.package-lock.json", {"packages": installed})
        with mock.patch.object(workspace, "node", return_value=iter(())):
            return self.check()

    def test_node_modules(self):
        good = {"node_modules/a": {"version": "2.0.0"}}
        self.assertIn("matches the lockfile", self.install(good)[1])
        code, out = self.install({"node_modules/a": {"version": "1.0.0"}})
        self.assertEqual(code, 1)
        self.assertIn("1 packages differ", out)
        code, out = self.install({**good, "node_modules/b-darwin": {"version": "1.0.0", "os": ["darwin"]}})
        self.assertEqual(code, 1)
        self.assertIn("another system (1 packages)", out)
        shutil.rmtree(self.repo / "node_modules")
        self.write("package.json", {"name": "demo"})
        self.assertIn("dependencies aren't installed", self.check()[1])

    def test_node_version(self):
        self.write(".node-version", "24\n")
        self.tools["node"] = "/unused/node"
        for have, wanted, levels in (("v26.15.1", ">=24.0.0", ["ok", "warn"]), ("v22.1.0", ">=24.0.0", ["FIX", "warn"]),
                                     ("v24.2.0", "^24.0.0", ["ok"]), ("v26.0.0", "^24.0.0", ["FIX", "warn"]),
                                     ("v24.2.0", "20 || 24", ["note"]), (None, ">=24", ["FIX"])):
            with self.subTest(have=have, wanted=wanted), mock.patch.object(workspace, "run", return_value=have):
                self.assertEqual([level for level, _ in workspace.node(self.repo, {"engines": {"node": wanted}})], levels)

    def test_missing_programs_and_mac_only(self):
        self.write("test/clip.test.mjs", "execFileSync('ffmpeg', [])\n")
        self.write("package.json", {"name": "demo"})
        self.write("App/main.swift", "import AppKit\n")
        self.commit()
        out = self.check()[1]
        self.assertIn("ffmpeg is missing, 1 files run it", out)
        self.assertRegex(out, r"warn\s+has an Apple app")
        (self.repo / "package.json").unlink()
        self.assertRegex(self.check()[1], r"FIX\s+has an Apple app")

    def test_refusals(self):
        (self.repo / "src").mkdir()
        (self.home / "plain").mkdir()
        for args in (("../demo",), ("missing",), ("--dir", str(self.repo / "src")), ("--dir", str(self.home / "plain"))):
            with self.subTest(args=args):
                self.assertEqual(self.check(*args)[0], 2)
        with mock.patch.object(workspace, "guest_problem", return_value="not a guest"):
            self.assertEqual(self.check()[0], 2)


if __name__ == "__main__":
    unittest.main()
