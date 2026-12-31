"""Offline tests of the climb with a scripted agent and evaluator in throwaway repos."""

import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time
import unittest
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent))
import tako_climb  # noqa: E402

# Scores the number in src/size.txt. Other files let a test ask for a special case.
EVALUATOR = """#!{python} -I
import json, os, subprocess, sys, time
from pathlib import Path
phase, log = sys.argv[1], Path({log!r})
size = float(Path("src/size.txt").read_text())
notes = Path("src/notes.txt").read_text().strip()
with log.open("a") as out:
    out.write(json.dumps([phase, os.environ["TAKO_CLIMB_PAIR"], size, sorted(os.environ),
                          sorted(p.name for p in Path(".").iterdir())]) + "\\n")
Path("leftover").write_text("build output")
if notes == "crash":
    sys.exit("could not build")
if notes == "slow":
    child = subprocess.Popen([sys.executable, "-c", "import time; time.sleep(60)"])
    Path({log!r} + ".pid").write_text(str(child.pid))
    time.sleep(60)
if notes == "garbage":
    print("not json")
    sys.exit()
if notes == "search only" and phase == "holdout":
    size = 100
if {noisy!r}:
    size += 30 * (len(log.read_text().splitlines()) % 2)
print(json.dumps({{"score": size, "guardrails": {{"content": notes != "lost content"}}}}))
"""


def run_git(cwd, *args):
    env = {"PATH": os.environ["PATH"], "GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1"}
    command = ["git", "-c", "user.name=t", "-c", "user.email=t@localhost", *args]
    return subprocess.run(command, cwd=cwd, env=env, check=True, capture_output=True, text=True).stdout


def alive(pid):
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    if not Path("/proc/self/stat").exists():
        return True  # macOS
    try:  # Containers may leave a killed orphan as a zombie. It can also be reaped right here.
        return Path(f"/proc/{pid}/stat").read_text().rsplit(")", 1)[1].split()[0] != "Z"
    except (FileNotFoundError, ProcessLookupError):
        return False


class ClimbTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name).resolve()
        self.repo = self.root / "my repo"
        (self.repo / "src").mkdir(parents=True)
        (self.repo / "src/size.txt").write_text("100\n")
        (self.repo / "src/notes.txt").write_text("fine\n")
        (self.repo / "secret.txt").write_text("keep\n")
        run_git(self.repo, "init", "-q")
        self.commit()
        self.log = self.root / "log"
        self.evaluator = self.root / "evaluator"
        self.write_evaluator()
        self.config = {"evaluator": str(self.evaluator), "attempts": 3, "min_gain": 0.05,
                       "direction": "lower", "paths": ["src"]}
        self.prompts = []
        self.emitted = []

    def commit(self):
        run_git(self.repo, "add", "-A")
        run_git(self.repo, "commit", "-q", "-m", "base")
        self.base = run_git(self.repo, "rev-parse", "HEAD").strip()

    def write_evaluator(self, noisy=False):
        self.evaluator.write_text(EVALUATOR.format(python=sys.executable, log=str(self.log), noisy=noisy))
        self.evaluator.chmod(0o700)

    def runs(self):
        return [tako_climb.json.loads(line) for line in self.log.read_text().splitlines()]

    def climb(self, *edits, seconds=90, check=lambda: None, **config):
        """Each edit is one attempt: a dict of files to write, or a function of the folder."""
        steps = iter(edits)

        def agent(directory, prompt):
            self.prompts.append(prompt)
            edit = next(steps)
            if callable(edit):
                edit(directory)
            else:
                for name, text in edit.items():
                    (directory / name).write_text(text)
            return "did a thing"

        return tako_climb.climb(self.repo, "Make it smaller", {**self.config, **config},
                                time.monotonic() + seconds, agent, check, self.emitted.append)

    def assert_original_untouched(self):
        self.assertEqual(run_git(self.repo, "rev-parse", "HEAD").strip(), self.base)
        self.assertEqual(run_git(self.repo, "status", "--porcelain"), "")
        self.assertEqual((self.repo / "src/size.txt").read_text(), "100\n")

    def test_config_shape_is_exact(self):
        tako_climb.validate(self.config)
        bad = [{"extra": 1}, {"evaluator": "relative"}, {"evaluator": "/a/../b"}, {"attempts": 0},
               {"attempts": True}, {"attempts": 11}, {"min_gain": 0}, {"min_gain": 1},
               {"min_gain": float("nan")}, {"min_gain": "0.1"}, {"direction": "down"}, {"paths": []},
               {"paths": "src"}, {"paths": ["src", "src"]}]
        bad += [{"paths": [path]} for path in ("/etc", "../x", "src/../x", ".", "", "src/", ".git/config",
                                                "src/.gitattributes", "a\\b", "a\nb")]
        for change in bad:
            with self.subTest(change=change), self.assertRaises(ValueError):
                tako_climb.validate({**self.config, **change})
        with self.assertRaises(ValueError):
            tako_climb.validate({"attempts": 3})

    def test_gains_stack_and_the_patch_applies_to_the_base(self):
        report = self.climb({"src/size.txt": "80\n"}, {"src/size.txt": "95\n"},
                            {"src/size.txt": "60\n", "src/new.txt": "added\n"})
        self.assertIn("Result: improved", report)
        self.assertIn(f"Base: {self.base}", report)
        self.assertIn("100 -> 60", report)
        self.assertIn("Attempt 2 rejected", report)
        self.assertIn("Attempt 2 rejected", self.prompts[2])
        self.assert_original_untouched()
        patch = self.root / "change.patch"
        patch.write_text(report.split("--- patch ---\n", 1)[1])
        run_git(self.repo, "apply", str(patch))
        self.assertEqual((self.repo / "src/size.txt").read_text(), "60\n")
        self.assertEqual((self.repo / "src/new.txt").read_text(), "added\n")

    def test_evaluator_gets_fresh_folders_paired_order_and_a_scrubbed_env(self):
        with mock.patch.dict(os.environ, {"SECRET_TOKEN": "x"}):
            self.climb({"src/size.txt": "50\n"}, attempts=1)
        runs = self.runs()
        self.assertEqual(len(runs), 18)
        self.assertEqual([(run[1], run[2]) for run in runs[6:12]],
                         [("0", 100), ("0", 50), ("1", 50), ("1", 100), ("2", 100), ("2", 50)])
        self.assertEqual([run[0] for run in runs], ["search"] * 12 + ["holdout"] * 6)
        for run in runs:
            self.assertNotIn("SECRET_TOKEN", run[3])
            self.assertEqual(run[4], ["secret.txt", "src"])

    def test_higher_direction(self):
        self.assertIn("Result: improved", self.climb({"src/size.txt": "120\n"}, attempts=1, direction="higher"))

    def test_plateau_stops_early(self):
        report = self.climb({}, {"src/size.txt": "99\n"}, attempts=10)
        self.assertIn("Result: no improvement", report)
        self.assertIn("plateau", report)
        self.assertIn("made no change", report)
        self.assertNotIn("--- patch ---", report)
        self.assertEqual(len(self.prompts), 2)

    def test_noise_raises_the_bar(self):
        self.write_evaluator(noisy=True)
        report = self.climb({"src/size.txt": "95\n"}, attempts=1)
        self.assertIn("Result: no improvement", report)
        self.assertNotIn("Needed gain: 5.0%", report)

    def test_held_out_check_blocks_an_overfit_change(self):
        report = self.climb({"src/size.txt": "50\n", "src/notes.txt": "search only\n"}, attempts=1)
        self.assertIn("Attempt 1 accepted", report)
        self.assertIn("did not hold up", report)
        self.assertNotIn("--- patch ---", report)

    def test_bad_candidates_are_rejected(self):
        cases = {
            "forbidden path": {"secret.txt": "changed\n", "src/size.txt": "1\n"},
            "failed guardrails: content": {"src/size.txt": "1\n", "src/notes.txt": "lost content\n"},
            "could not build": {"src/notes.txt": "crash\n"},
            "one JSON object": {"src/notes.txt": "garbage\n"},
            "over 48 KiB": {"src/size.txt": "1\n", "src/big.txt": "line\n" * 12000},
            "a link": lambda folder: (folder / "src/link").symlink_to("/etc/hosts"),
            "forbidden path: 'secret.txt'": lambda folder: (folder / "secret.txt").rename(folder / "src/moved"),
            "forbidden path: 'src/.gitignore'": {"src/.gitignore": "# hello\n"},
        }
        for reason, edit in cases.items():
            with self.subTest(reason=reason):
                report = self.climb(edit, attempts=1)
                self.assertIn(reason, report)
                self.assertNotIn("--- patch ---", report)
        self.assert_original_untouched()

    def test_agent_cannot_hide_changes_with_its_own_git_folder(self):
        def edit(folder):
            (folder / "secret.txt").write_text("changed\n")
            run_git(folder, "update-index", "--assume-unchanged", "secret.txt")
            (folder / ".git/info").mkdir(exist_ok=True)
            (folder / ".git/info/exclude").write_text("*\n")
        self.assertIn("forbidden path: 'secret.txt'", self.climb(edit, attempts=1))

    def test_refuses_an_unclean_or_unsuitable_start(self):
        with self.assertRaisesRegex(RuntimeError, "top of the git repo"):
            tako_climb.climb(self.repo / "src", "", self.config, time.monotonic() + 30, None,
                             lambda: None, self.emitted.append)
        with self.assertRaisesRegex(RuntimeError, "not a file or folder"):
            self.climb(paths=["missing"])
        (self.repo / "untracked").write_text("x")
        with self.assertRaisesRegex(RuntimeError, "uncommitted"):
            self.climb()
        (self.repo / "untracked").unlink()
        (self.repo / "secret.txt").write_text("hidden edit\n")
        run_git(self.repo, "update-index", "--assume-unchanged", "secret.txt")
        with self.assertRaisesRegex(RuntimeError, "hides changes"):
            self.climb()

    def test_refuses_an_untrusted_evaluator(self):
        inside = self.repo / "src/evaluator"
        inside.write_text("#!/bin/sh\n")
        inside.chmod(0o755)
        self.commit()
        with self.assertRaisesRegex(RuntimeError, "outside the repo"):
            self.climb(evaluator=str(inside))
        (self.root / "link").symlink_to(inside)
        with self.assertRaisesRegex(RuntimeError, "outside the repo"):
            self.climb(evaluator=str(self.root / "link"))
        self.evaluator.chmod(0o722)
        with self.assertRaisesRegex(RuntimeError, "writable by other users"):
            self.climb()
        self.evaluator.chmod(0o600)
        with self.assertRaisesRegex(RuntimeError, "executable"):
            self.climb()

    def test_aborts_when_the_agent_touches_the_evaluator_or_the_original(self):
        def touch_evaluator(folder):
            (folder / "src/size.txt").write_text("1\n")
            with self.evaluator.open("a") as out:
                out.write("# edited\n")
        with self.assertRaisesRegex(RuntimeError, "evaluator changed"):
            self.climb(touch_evaluator)
        self.write_evaluator()
        with self.assertRaisesRegex(RuntimeError, "uncommitted"):
            self.climb(lambda folder: (self.repo / "secret.txt").write_text("oops\n"))

    def test_a_broken_base_aborts(self):
        for notes, message in [("lost content", "fails guardrails"), ("crash", "could not build")]:
            with self.subTest(notes=notes):
                (self.repo / "src/notes.txt").write_text(notes)
                self.commit()
                with self.assertRaisesRegex(RuntimeError, message):
                    self.climb()
        self.assertEqual(self.prompts, [])

    def test_cancel_and_deadline_stop_a_running_evaluator_and_its_children(self):
        (self.repo / "src/notes.txt").write_text("slow")
        self.commit()
        pid_file = Path(str(self.log) + ".pid")

        def cancel():
            if pid_file.exists() and pid_file.read_text():
                raise RuntimeError("cancelled by the owner")

        for message, options in [("cancelled by the owner", {"check": cancel}), ("ran out of time", {"seconds": 4})]:
            with self.subTest(message=message):
                pid_file.unlink(missing_ok=True)
                started = time.monotonic()
                with self.assertRaisesRegex(RuntimeError, message):
                    self.climb(**options)
                self.assertLess(time.monotonic() - started, 20)
                child = int(pid_file.read_text())
                for _ in range(50):
                    if not alive(child):
                        break
                    time.sleep(0.1)
                self.assertFalse(alive(child))

    def test_a_hung_candidate_is_rejected(self):
        with mock.patch.object(tako_climb, "EVALUATOR_SECONDS", 5):
            self.assertIn("evaluator took over", self.climb({"src/notes.txt": "slow"}, attempts=1))

    def test_evaluator_output_is_strict(self):
        good = tako_climb.parse_result(b'{"score": null, "guardrails": {"builds": false}}')
        self.assertIsNone(good["score"])
        for raw in [b"", b"[]", b'{"score": 1}', b'{"score": 1, "guardrails": {}}',
                    b'{"score": NaN, "guardrails": {"a": true}}', b'{"score": 1e999, "guardrails": {"a": true}}',
                    b'{"score": -1, "guardrails": {"a": true}}', b'{"score": true, "guardrails": {"a": true}}',
                    b'{"score": null, "guardrails": {"a": true}}', b'{"score": 1, "guardrails": {"a": 1}}',
                    b'{"score": 1, "score": 2, "guardrails": {"a": true}}',
                    b'{"score": 1, "guardrails": {"a": true}} trailing', b"\xff"]:
            with self.subTest(raw=raw), self.assertRaises(tako_climb.EvaluatorFailed):
                tako_climb.parse_result(raw)


if __name__ == "__main__":
    unittest.main()
