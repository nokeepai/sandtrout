"""Mobile Goal tests use real Git and synthetic timings. No service, browser or build is run."""
from pathlib import Path
import json
import os
import sys
import tempfile
import time
import unittest
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent))
import tako_climb as work
import tako_goal as goal
import tako_pages as pages
from test_climb import run_git


class MobileGoals(unittest.TestCase):
    def setUp(self):
        # As the worker runs; Ubuntu's own default leaves files open to the group.
        self.addCleanup(os.umask, os.umask(0o077))
        scratch = tempfile.TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        self.home = Path(scratch.name).resolve()
        self.lab = self.home / "page-speed"
        self.lab.mkdir(mode=0o700)
        node = self.home / ".local/share/tako-tools/node-v26-linux-test"
        for folder in (self.lab / "npm-cache/_cacache", self.home / ".cache/ms-playwright",
                       self.lab / "node_modules", node / "bin"):
            folder.mkdir(mode=0o700, parents=True)
        node.chmod(0o700)
        for filename in ("node", "npm"):
            (node / "bin" / filename).touch(mode=0o700)
        (self.home / ".local/node").symlink_to(node)
        self.script = self.home / "score-pages.cjs"
        self.script.write_text("// test asset")
        self.repo = self.home / "work/web"
        self.repo.mkdir(parents=True)
        self.config = dict(origin="https://site.example", search=["/a", "/b", "/c"], holdout=["/d", "/e", "/f"])
        self.reference = {p: dict.fromkeys(pages.FINGERPRINTS, "0" * 64)
                          for p in self.config["search"] + self.config["holdout"]}
        self.write("pages.json", self.config)
        self.write("reference.json", self.reference)
        self.write("package-lock.json", {})
        for change in (mock.patch.object(pages, "LAB", self.lab),
                       mock.patch.object(pages, "SCRIPT", self.script),
                       mock.patch.object(Path, "home", return_value=self.home)):
            change.start()
            self.addCleanup(change.stop)

    def write(self, name, doc):
        (self.lab / name).write_text(json.dumps(doc))

    def pin(self):
        (self.repo / "page.css").write_text("initial")
        run_git(self.repo, "init", "-q")
        run_git(self.repo, "add", ".")
        run_git(self.repo, "commit", "-qm", "baseline")
        self.base = run_git(self.repo, "rev-parse", "HEAD").strip()
        self.token = pages.fingerprint("work/web", self.base, ["page.css"])
        self.write("goal.json", dict(folder="work/web", base=self.base, paths=["page.css"], token=self.token))

    def test_a_file_others_may_change_is_named_with_its_fix(self):
        self.pin()
        lock = self.lab / "package-lock.json"
        lock.chmod(0o664)
        with self.assertRaisesRegex(ValueError, "package-lock.json. Run: chmod go-w"):
            pages.fingerprint("work/web", self.base, ["page.css"])

    def test_registration_is_opt_in_and_pins_the_project_reference_and_protocol(self):
        paths = dict(folders=["work/web"], truncated=False)
        self.assertNotIn("mobile", pages.available(paths.copy()))
        self.pin()
        self.assertEqual(pages.available(paths.copy())["mobile"]["token"], self.token)
        pages.verify(self.repo, self.token, self.base)
        for folder, token, base in [(self.home, self.token, self.base), (self.repo, "0" * 64, self.base),
                                    (self.repo, self.token, "1" * 40)]:
            with self.assertRaises(ValueError):
                pages.verify(folder, token, base)
        self.script.write_text("updated implementation")
        self.assertNotIn("mobile", pages.available(paths.copy()))
        self.assertIn("mobile_problem", pages.available(paths.copy()))
        self.script.write_text("// test asset")
        self.write("reference.json", {**self.reference, "/a": dict.fromkeys(pages.FINGERPRINTS, "3" * 64)})
        with self.assertRaises(ValueError):
            pages.verify(self.repo, self.token)

    def test_separate_pages_and_locked_inputs_are_required(self):
        for subset in [["/a", "/b", "/c"], ["/d", "/e", "/f/"], ["/d", "/e"], ["/d", "/e", "//elsewhere"]]:
            with self.assertRaises(ValueError):
                pages.routes(dict(self.config, holdout=subset), self.reference)
        with self.assertRaises(ValueError):
            pages.routes(dict(self.config, origin="file:///etc"), self.reference)
        with self.assertRaises(ValueError):
            pages.routes(self.config, {**self.reference, "/a": {}})
        path = self.lab / "pages.json"
        path.chmod(0o666)
        with self.assertRaises(ValueError):
            pages.read_file(path)
        path.unlink()
        path.symlink_to(self.script)
        with self.assertRaises(ValueError):
            pages.read_file(path)

    def test_only_a_registered_check_can_select_the_mobile_measure(self):
        for value in [True, "", "/usr/bin/program", "a" * 65]:
            with self.assertRaises(ValueError):
                goal.validate({"attempts": 2, "mobile": value})
        plan = json.dumps(dict(metric="LCP", baseline="measure", method="mobile_lcp", paths=["page.css"],
                               checks=["content"], search="common", holdout="rare"))
        for approval in [None, [], ["another.css"]]:
            with self.assertRaises(RuntimeError):
                goal.plan_for(plan, approval)
        with self.assertRaises(RuntimeError):
            goal.plan_for(plan.replace("mobile_lcp", "bytes"), ["page.css"])
        self.assertEqual(goal.plan_for(plan, ["page.css"])["method"], "mobile_lcp")

    def test_both_stages_must_use_namespaces_and_never_mount_home(self):
        for building in (True, False):
            args = pages.sandbox(self.home, self.repo, building)
            self.assertEqual(args[0], "/usr/bin/bwrap")
            for flag in ["--unshare-net", "--unshare-user", "--unshare-pid", "--disable-userns", "--clearenv"]:
                self.assertIn(flag, args)
            self.assertNotIn(str(self.home), args)
            self.assertNotIn("--share-net", args)
            self.assertEqual("--bind" in args, building)
            self.assertEqual("/lab/reference.json" in args, not building)
            self.assertEqual(str(self.lab / "npm-cache/_cacache") in args, building)
            self.assertNotIn(str(self.home / ".npm/_cacache"), args)
            self.assertNotIn(".codex", str(args))
        with mock.patch.object(pages, "BWRAP", self.home / "missing"), mock.patch.object(pages.subprocess, "Popen") as start:
            with self.assertRaisesRegex(RuntimeError, "bubblewrap"):
                pages.invoke(mock.Mock(), ["npm"], "Build")
            start.assert_not_called()

    def test_neither_a_cache_nor_the_node_link_can_expose_the_home_directory(self):
        for folder, building in [(self.lab / "npm-cache/_cacache", True), (self.home / ".cache/ms-playwright", False),
                                 (self.lab / "node_modules", False), (self.home / ".local/node", False)]:
            if folder.is_symlink():
                folder.unlink()
            else:
                folder.rmdir()
            folder.symlink_to(self.home)
            with self.assertRaises(ValueError):
                pages.sandbox(self.home, self.repo, building)
            folder.unlink()
            folder.mkdir(mode=0o700)

    def test_noise_and_one_regressing_reserved_page_veto_a_gain(self):
        run = mock.Mock(config={}, base="base")
        baseline = work.Comparison([100, 100, 100], [100, 108, 97], [0, -.08, .03], "")
        with mock.patch.object(work, "compare", return_value=baseline):
            pages.calibrate(run)
            self.assertAlmostEqual(run.config["threshold"], 0.08)
        for gains in [[.06, .07, .1], [.1, .2, -.01], [0, .2, .3]]:
            result = work.Comparison([], [], gains, "")
            with mock.patch.object(work, "compare", return_value=result):
                self.assertIsNone(pages.compare(run, "a", "b", "holdout")[0])

    def invoke(self, run, args, action, capture=False):
        if not capture:
            self.assertIn("--unshare-net", args)
            if action == "Site build":
                root = Path(args[args.index("--bind") + 1])
                (root / "dist").mkdir()
                (root / "dist/page.txt").write_text((root / "page.css").read_text())
                self.builds += 1
            return
        if args[-2] == "record":
            self.assertEqual(args[-1], "--stdout")
            self.assertNotIn("/lab/reference.json", args)
            self.assertNotIn("--bind", args)
            return json.dumps(self.reference).encode()
        self.assertEqual(args[-1], "--prebuilt")
        self.assertNotIn("--bind", args)
        self.phases.append(args[-2])
        folder = Path(args[args.index("/work/dist") - 1])
        changed = (folder / "page.txt").read_text() == "edited"
        guards = dict.fromkeys(pages.GUARDS, True)
        if self.regression and changed and args[-2] == "holdout":
            guards["seo"] = False
        return json.dumps(dict(score=900 if changed else 1000, guardrails=guards)).encode()

    def agent(self, directory, prompt, role):
        if role == "planner":
            self.assertIn("mobile_lcp", prompt)
            return json.dumps(dict(method="mobile_lcp", metric="mobile", baseline="pending",
                                   checks=["Keep all headings"], paths=["page.css"], search="common", holdout="rare"))
        if role == "editor":
            self.assertNotIn("rare", prompt)
            (directory / "page.css").write_text("edited")
            return "ready"
        criteria = json.loads(prompt[len(goal.REVIEWER):])
        times = criteria["mobile_lcp_ms"]
        better = min(times, key=lambda side: times[side][0])
        self.assertEqual((directory / better / "page.css").read_text(), "edited")
        return json.dumps(dict(winner=better, checks=[True], evidence="Headings unchanged", a=None, b=None))

    def test_preparation_publishes_only_after_all_six_checks_and_never_replaces_a_profile(self):
        self.pin()
        manifest = self.lab / "goal.json"
        manifest.unlink()
        (self.lab / "reference.json").unlink()
        self.regression = False
        self.phases, self.builds = [], 0
        with mock.patch.object(pages.os, "geteuid", return_value=1000), mock.patch.object(pages, "invoke", self.invoke):
            with mock.patch.object(pages, "sample", return_value={"guardrails": {"seo": False}}):
                with self.assertRaisesRegex(ValueError, "reference"):
                    pages.prepare("work/web", ["page.css"])
                self.assertFalse(manifest.exists())
                self.assertEqual(json.loads((self.lab / "reference.json").read_text()), self.reference)
            with mock.patch("builtins.print"):
                pages.prepare("work/web", ["page.css"])
            self.assertEqual(self.phases, ["search"] * 3 + ["holdout"] * 3)
            self.assertEqual(pages.registration()["token"], self.token)
            with self.assertRaisesRegex(ValueError, "Move the old"):
                pages.prepare("work/web", ["page.css"])
            self.assertEqual(self.builds, 2)

    def test_registered_check_rebuilds_without_writing_or_following_a_new_commit(self):
        self.pin()
        self.regression = False
        self.phases, self.builds = [], 0
        files = [self.lab / name for name in ("goal.json", "reference.json")]
        before = [(p.read_bytes(), p.stat().st_mtime_ns) for p in files]
        with mock.patch.object(pages.os, "geteuid", return_value=1000), \
                mock.patch.object(pages, "invoke", self.invoke), mock.patch("builtins.print"):
            pages.check_registered()
            self.assertEqual(self.phases, ["search"] * 3 + ["holdout"] * 3)
            self.assertEqual([(p.read_bytes(), p.stat().st_mtime_ns) for p in files], before)
            run_git(self.repo, "commit", "-qm", "next", "--allow-empty")
            with self.assertRaisesRegex(ValueError, "new commit"):
                pages.check_registered()
            self.assertEqual(self.builds, 1)
            files[1].unlink()
            with self.assertRaisesRegex(ValueError, "missing or changed"):
                pages.check_registered()
            self.assertFalse(files[1].exists())

    def test_probe_cannot_recreate_reference_if_it_disappears_during_build(self):
        self.pin()
        self.phases, self.builds = [], 0
        reference = self.lab / "reference.json"

        def interrupted(*args, **kwargs):
            result = self.invoke(*args, **kwargs)
            if self.builds:
                reference.unlink()
            return result

        with mock.patch.object(pages.os, "geteuid", return_value=1000), \
                mock.patch.object(pages, "invoke", interrupted):
            with self.assertRaisesRegex(ValueError, "reference is missing"):
                pages.check_registered()
        self.assertFalse(reference.exists())
        self.assertEqual(self.phases, [])

    def run_mobile(self, regression):
        self.pin()
        self.regression = regression
        self.phases, self.builds, self.evidence = [], 0, []
        self.stages = []
        with mock.patch.object(pages, "invoke", self.invoke):
            return goal.pursue(self.repo, "Measure load time", {"attempts": 1, "mobile": self.token},
                               time.monotonic() + 120, self.agent, lambda: None, lambda _: None,
                               evidence=self.evidence.append, stage=lambda phase, n, msg: self.stages.append(phase))

    def test_two_reused_builds_eighteen_samples_and_independent_review(self):
        report = self.run_mobile(False)
        self.assertIn("--- patch ---", report)
        self.assertIn("10.0%", report)
        self.assertEqual(self.builds, 2)
        self.assertEqual(self.phases, ["search"] * 12 + ["holdout"] * 6)
        self.assertEqual(self.stages, ["planning", "measuring", "editing", "comparing", "confirming", "review"])
        self.assertEqual(self.evidence[-1]["mobile_change"],
                         dict(before=[1000] * 3, after=[900] * 3, threshold=.05, pages=["/d", "/e", "/f"]))
        self.assertNotIn("size_change", self.evidence[-1])
        self.assertEqual(run_git(self.repo, "status", "--porcelain"), "")

    def test_indexing_regression_cannot_be_overruled_by_the_reviewer(self):
        report = self.run_mobile(True)
        self.assertNotIn("--- patch ---", report)
        self.assertIn("failed guardrails: seo", report)
        self.assertNotIn("mobile_change", self.evidence[-1])


if __name__ == "__main__":
    unittest.main()
