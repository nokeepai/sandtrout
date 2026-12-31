"""End-to-end, offline tests in throwaway homes. No account or systemd changes."""

from datetime import datetime
import importlib.util
from importlib.machinery import SourceFileLoader
import json
import os
from pathlib import Path
import sqlite3
import subprocess
import sys
import tempfile
import time
import unittest
from zoneinfo import ZoneInfo

TOOL = [sys.executable, "-IB", str(Path(__file__).with_name("tako-schedule"))]


class ScheduleTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.home = Path(temporary.name).resolve() / "worker-a"
        self.other = self.home.parent / "worker-b"
        for home in (self.home, self.other):
            home.mkdir(mode=0o700)
            (home / "work").mkdir()
        self.definition = {
            "name": "seo",
            "every_minutes": 60,
            "cwd": "work",
            "argv": [sys.executable, "-c", "import sys;print(sys.stdin.read())"],
            "stdin": "hello world",
        }

    def db(self):
        db = sqlite3.connect(self.home / ".tako-schedule" / "queue.db", isolation_level=None)
        self.addCleanup(db.close)
        return db

    def cmd(self, *args, data=None, bad=False, home=None):
        result = subprocess.run(TOOL + list(args), input=json.dumps(data),
                                env={"HOME": str(home or self.home), "PATH": "/usr/bin:/bin"},
                                capture_output=True, text=True, timeout=12)
        if bad:
            self.assertNotEqual(result.returncode, 0, result.stdout)
            return json.loads(result.stderr)["error"]
        self.assertEqual(result.returncode, 0, result.stderr)
        return json.loads(result.stdout)

    def test_projects_lists_only_this_users_direct_visible_git_roots(self):
        work = self.home / "work"
        (work / "site" / ".git").mkdir(parents=True)
        (work / "release build").mkdir()
        (work / "release build" / ".git").write_text("not read")
        (work / "empty").mkdir()
        (work / ".hidden" / ".git").mkdir(parents=True)
        (work / "with\nline" / ".git").mkdir(parents=True)
        (work / "empty" / "nested" / ".git").mkdir(parents=True)
        (work / "linked").symlink_to(work / "site")
        (work / "empty" / ".git").symlink_to(work / "site" / ".git")
        self.assertEqual(self.cmd("projects"), {"folders": ["work/release build", "work/site"], "truncated": False})
        self.assertEqual(self.cmd("projects", home=self.other)["folders"], [])
        (self.other / "work").rmdir()
        self.assertEqual(self.cmd("projects", home=self.other)["folders"], [])
        (self.other / "work").symlink_to(work)
        self.assertIn("link", self.cmd("projects", home=self.other, bad=True))

    # A stand-in for GitHub: the real Git, with the one address answered from this disk.
    GIT = """#!/bin/sh
echo "$*" >> "$HOME/git-log"
case " $* " in *" clone "*) ;; *) exec /usr/bin/git "$@" ;; esac
[ ! -f "$HOME/refuse" ] || { cat "$HOME/refuse" >&2; exit 128; }
[ ! -f "$HOME/race" ] || mkdir "$HOME/work/site"
export GIT_ALLOW_PROTOCOL=file GIT_CONFIG_COUNT=1
export GIT_CONFIG_KEY_0="url.file://$HOME/origin.insteadOf" GIT_CONFIG_VALUE_0=https://github.com/acme/site.git
exec /usr/bin/git "$@"
"""
    SITE = {"url": "https://github.com/acme/site.git", "name": "site"}

    def program(self, name, text):
        path = self.home / ".local/bin" / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text)
        path.chmod(0o700)

    def git(self, folder, *args):
        subprocess.run(["/usr/bin/git", "-c", "user.name=t", "-c", "user.email=t@localhost", "-C", str(folder), *args],
                       check=True, capture_output=True, env={"HOME": str(self.home), "PATH": "/usr/bin:/bin"})

    def repository(self, folder, commit=True):
        folder.mkdir(parents=True)
        self.git(folder, "init", "-q")
        if commit:
            (folder / "page.txt").write_text("hello")
            self.git(folder, "add", ".")
            self.git(folder, "commit", "-qm", "base")

    def test_setup_names_github_projects_without_their_tokens(self):
        for name, url in (("site", "https://me:s3cret@github.com/acme/Site.git"), ("api", "git@github.com:acme/api"),
                          ("other", "https://example.org/acme/other.git"), ("local", None)):
            self.repository(self.home / "work" / name, commit=False)
            if url:
                self.git(self.home / "work" / name, "remote", "add", "origin", url)
        hidden = self.home / "work/linked"
        (hidden / ".git").mkdir(parents=True)
        (hidden / ".git/config").symlink_to(self.home / "work/site/.git/config")
        reply = self.cmd("setup", data={})
        self.assertEqual({f["path"]: f["github"] for f in reply["folders"]},
                         {"work/site": "acme/Site", "work/api": "acme/api", "work/other": None,
                          "work/local": None, "work/linked": None})
        self.assertNotIn("s3cret", json.dumps(reply))
        self.assertIsNone(reply["folder_state"])

    def test_setup_says_what_a_folder_is(self):
        self.repository(self.home / "work/site")
        self.repository(self.home / "work/new", commit=False)
        (self.home / "work/site/docs").mkdir()
        for cwd, state in (("work/site", "git"), ("work/new", "empty"), ("work", "plain"),
                           ("work/site/docs", "plain"), ("work/gone", "missing")):
            self.assertEqual(self.cmd("setup", data={"cwd": cwd})["folder_state"], state, cwd)
        for cwd in ("../worker-b", "/etc", "", 3):
            self.cmd("setup", data={"cwd": cwd}, bad=True)
        self.cmd("setup", data={"path": "work"}, bad=True)

    def test_setup_reports_sign_ins_and_never_prints_them(self):
        self.program("codex", "#!/bin/sh\nexit 1\n")
        reply = self.cmd("setup", data={})
        self.assertEqual(reply["codex"], "signed_out")
        self.assertIn(reply["github"], ("signed_out", "not_installed"))
        (self.home / ".codex").mkdir()
        (self.home / ".codex/auth.json").write_text("{}")
        self.program("gh", "#!/bin/sh\nexit 1\n")
        reply = self.cmd("setup", data={})
        self.assertEqual((reply["codex"], reply["github"]), ("ready", "signed_out"))
        self.program("gh", "#!/bin/sh\nprintf 'username=me\\npassword=s3cret\\n'\n")
        reply = self.cmd("setup", data={})
        self.assertEqual(reply["github"], "ready")
        self.assertNotIn("s3cret", json.dumps(reply))

    def test_copy_makes_one_new_project_and_never_touches_an_existing_folder(self):
        self.repository(self.home / "origin")
        self.program("git", self.GIT)
        self.assertEqual(self.cmd("copy", data=self.SITE), {"path": "work/site"})
        site = self.home / "work/site"
        self.assertEqual((site / "page.txt").read_text(), "hello")
        self.assertEqual(self.cmd("setup", data={"cwd": "work/site"})["folder_state"], "git")
        self.assertEqual(self.cmd("setup", data={})["folders"], [{"path": "work/site", "github": "acme/site"}])
        (site / "page.txt").write_text("mine")
        self.assertIn("already a folder", self.cmd("copy", data=self.SITE, bad=True))
        self.assertEqual((site / "page.txt").read_text(), "mine")
        (self.home / "work/dangling").symlink_to(self.home / "nowhere")
        self.assertIn("already a folder", self.cmd("copy", data=dict(self.SITE, name="dangling"), bad=True))
        self.assertEqual([p.name for p in (self.home / "work").glob(".tako-copy-*")], [])

    def test_copy_leaves_a_folder_made_meanwhile(self):
        self.repository(self.home / "origin")
        self.program("git", self.GIT)
        (self.home / "race").touch()
        self.assertIn("already a folder", self.cmd("copy", data=self.SITE, bad=True))
        self.assertEqual(sorted(p.name for p in (self.home / "work").iterdir()), ["site"])
        self.assertEqual(list((self.home / "work/site").iterdir()), [])

    def test_copy_refuses_other_addresses_and_unsafe_names(self):
        self.program("git", self.GIT)
        for url in ("http://github.com/acme/site", "https://me:s3cret@github.com/acme/site", "git@github.com:acme/site.git",
                    "https://github.com.example.org/acme/site", "https://github.com/acme/site/../../x", "file:///etc",
                    "https://github.com/acme/..", "https://github.com/acme/site\n", "https://github.com/-u/site",
                    "https://github.com/acme/site?x=1", "--upload-pack=id", None):
            error = self.cmd("copy", data=dict(self.SITE, url=url), bad=True)
            self.assertNotIn("s3cret", error)
        for name in ("..", ".", ".git", "a/b", "../x", "-x", "a b", "$(id)", "a\n", "", "x" * 101, None):
            self.cmd("copy", data=dict(self.SITE, name=name), bad=True)
        self.cmd("copy", data=dict(self.SITE, cwd="work"), bad=True)
        self.assertFalse((self.home / "git-log").exists())
        self.assertEqual(list((self.home / "work").iterdir()), [])
        (self.other / "work").rmdir()
        (self.other / "work").symlink_to(self.home / "work")
        self.assertIn("link", self.cmd("copy", data=self.SITE, home=self.other, bad=True))

    def test_a_failed_copy_explains_itself_without_gits_own_words(self):
        self.program("git", self.GIT)
        for said, expected in (("fatal: could not read Username for 'https://s3cret@github.com'", "signed in"),
                               ("fatal: Could not resolve host: github.com", "reach GitHub"),
                               ("error: No space left on device s3cret", "disk is full"), ("fatal: s3cret", "Nothing was kept")):
            (self.home / "refuse").write_text(said)
            error = self.cmd("copy", data=self.SITE, bad=True)
            self.assertIn(expected, error)
            self.assertNotIn("s3cret", error)
        self.assertEqual(list((self.home / "work").iterdir()), [])

    def test_a_goal_needs_a_git_project_with_a_commit(self):
        self.repository(self.home / "work/new", commit=False)
        self.repository(self.home / "work/site")
        goal = {"name": "faster", "every_minutes": 60, "cwd": "work", "argv": [],
                "automation": {"brief": "Shrink it", "goal": {"attempts": 1}}}
        self.assertIn("isn't one", self.cmd("create", data=goal, bad=True))
        self.assertIn("one commit", self.cmd("create", data=dict(goal, cwd="work/new"), bad=True))
        self.assertEqual(self.cmd("list")["jobs"], [])
        self.assertEqual(self.cmd("create", data=dict(goal, cwd="work/site"))["mode"], "goal")

    def test_create_never_overwrites_an_existing_job(self):
        self.cmd("create", data=self.definition)
        self.assertIn("already exists", self.cmd("create", data=dict(self.definition, enabled=True), bad=True))
        self.assertFalse(self.cmd("status", "seo")["job"]["enabled"])

    def tick(self):
        return self.cmd("serve", "--once")["ran"]

    def test_manual_argv_stdin_cwd_history_and_exit_code(self):
        command = [sys.executable, "-c",
                   "import os,sys;print(os.getcwd(),sys.argv[1],sys.stdin.read());sys.exit(27)",
                   "$(touch should-not-exist)"]
        job = self.cmd("put", data=dict(self.definition, argv=command))
        self.assertFalse(job["enabled"])
        self.assertIsNone(job["next_at"])
        self.assertNotIn("argv", job)
        self.assertNotIn("stdin", job)
        self.assertFalse(self.tick())
        self.assertTrue(self.cmd("run", "seo")["queued"])
        self.assertTrue(self.tick())
        status = self.cmd("status", "seo")
        self.assertEqual(status["history"][0], status["job"]["last_run"])
        self.assertEqual(status["history"][0]["exit_code"], 27)
        self.assertEqual(status["history"][0]["state"], "failed")
        logs = self.cmd("logs", "seo")
        self.assertEqual(logs["log"], f"{self.home}/work $(touch should-not-exist) hello world\n")
        self.assertFalse((self.home / "work" / "should-not-exist").exists())

    def test_users_have_independent_jobs_and_logs(self):
        self.cmd("put", data=self.definition)
        self.assertEqual(self.cmd("list", home=self.other)["jobs"], [])
        self.cmd("put", data=dict(self.definition, stdin="separate"), home=self.other)
        self.cmd("run", "seo", home=self.other)
        self.assertFalse(self.tick())
        self.cmd("serve", "--once", home=self.other)
        self.assertEqual(self.cmd("logs", "seo", home=self.other)["log"], "separate\n")
        self.assertIsNone(self.cmd("logs", "seo")["run"])
        for home in [self.home, self.other]:
            self.assertEqual((home / ".tako-schedule").stat().st_mode & 0o777, 0o700)
            self.assertEqual((home / ".tako-schedule/queue.db").stat().st_mode & 0o077, 0)

    def test_recurrence_catches_up_once_and_keeps_cadence(self):
        job = self.cmd("put", data=dict(self.definition, enabled=True))
        self.assertGreater(job["next_at"], int(time.time()) + 3550)
        self.assertFalse(self.tick())
        missed = int(time.time()) - 7230
        self.db().execute("UPDATE jobs SET next_at=?", (missed,))
        self.assertTrue(self.tick())
        self.assertFalse(self.tick())
        latest = self.cmd("status", "seo")
        self.assertEqual(latest["job"]["next_at"], missed + 10800)
        self.assertEqual(len(latest["history"]), 1)
        self.assertEqual(latest["history"][0]["state"], "succeeded")

    MORNING = {"at": "09:00", "days": ["mon", "tue", "wed", "thu", "fri", "sat", "sun"], "zone": "Europe/Berlin"}

    def tool(self):
        """The scheduler's own functions, with its queue in this home and a clock the test moves."""
        loader = SourceFileLoader("tako_schedule_under_test", TOOL[-1])
        module = importlib.util.module_from_spec(importlib.util.spec_from_loader(loader.name, loader))
        path = list(sys.path)
        self.addCleanup(sys.path.__setitem__, slice(None), path)
        loader.exec_module(module)
        module.HOME, module.DATA = self.home, self.home / ".tako-schedule"
        db = module.database()
        self.addCleanup(db.close)
        return module, db

    def run_at(self, tool, db, now, state="succeeded"):
        run_id, job, _ = tool.claim(db, now)
        tool.finish(db, run_id, job["name"], now + 5, state, 0 if state == "succeeded" else 1, "said")
        return tool.summary(db, tool.lookup(db, job["name"]))

    def local(self, moment, zone="Europe/Berlin"):
        return datetime.fromtimestamp(moment, ZoneInfo(zone)).strftime("%m-%d %H:%M")

    def test_nine_stays_nine_over_both_clock_changes(self):
        tool, db = self.tool()
        for zone, first, hours in (("Europe/Berlin", datetime(2027, 3, 26, 12), 23), ("Europe/Berlin", datetime(2027, 10, 29, 12), 25),
                                   ("America/New_York", datetime(2027, 3, 12, 20), 23), ("Australia/Sydney", datetime(2027, 4, 2, 5), 25)):
            now = int(first.replace(tzinfo=ZoneInfo(zone)).timestamp())
            job = tool.put(db, {**self.definition, "timeout_seconds": 900, "enabled": True, "every_minutes": 1440,
                                "when": {**self.MORNING, "zone": zone}}, now)
            times = [job["next_at"]]
            for _ in range(4):
                times.append(self.run_at(tool, db, times[-1])["next_at"])
            self.assertEqual({self.local(t, zone)[-5:] for t in times}, {"09:00"}, zone)
            apart = {(b - a) // 3600 for a, b in zip(times, times[1:])}
            self.assertEqual(apart, {24, hours}, zone)

    def test_a_skipped_time_runs_after_the_gap_and_a_doubled_one_once(self):
        tool, db = self.tool()
        for start, at, wanted in ((datetime(2027, 3, 27, 12), "02:30", ["03-28 03:00", "03-29 02:30"]),
                                  (datetime(2027, 10, 30, 12), "02:30", ["10-31 02:30", "11-01 02:30"])):
            now = int(start.replace(tzinfo=ZoneInfo("Europe/Berlin")).timestamp())
            job = {"every_minutes": 1440, "when": {**self.MORNING, "at": at}}
            first = tool.following(job, now)
            self.assertEqual([self.local(first), self.local(tool.following(job, first))], wanted)
        # Midnight itself can be skipped.
        cairo = {"every_minutes": 1440, "when": {**self.MORNING, "at": "00:00", "zone": "Africa/Cairo"}}
        before = int(datetime(2024, 4, 25, 12, tzinfo=ZoneInfo("Africa/Cairo")).timestamp())
        self.assertEqual(self.local(tool.following(cairo, before), "Africa/Cairo"), "04-26 01:00")

    def test_a_time_of_day_runs_on_its_days_and_once_after_a_break(self):
        tool, db = self.tool()
        friday = int(datetime(2027, 1, 8, 9, 30, tzinfo=ZoneInfo("Europe/Berlin")).timestamp())
        weekdays = {**self.MORNING, "days": ["mon", "fri"]}
        job = tool.put(db, {**self.definition, "timeout_seconds": 900, "enabled": True, "every_minutes": 1440, "when": weekdays}, friday)
        self.assertEqual(self.local(job["next_at"]), "01-11 09:00")
        late = self.run_at(tool, db, job["next_at"] + 9 * 86400)
        self.assertEqual(self.local(late["next_at"]), "01-22 09:00")
        self.assertIsNone(tool.claim(db, late["next_at"] - 1))

    def test_the_time_of_day_is_checked_shown_and_edited(self):
        plain = {key: value for key, value in self.definition.items() if key != "every_minutes"}
        for wrong in ({"at": "9:00"}, {"at": "24:00"}, {"days": []}, {"days": ["mon", "mon"]}, {"days": ["monday"]}, {"days": [[]]}, {"days": "mon"},
                      {"zone": "Mars/Base"}, {"zone": "../../etc/passwd"}, {"zone": ""}, {"zone": None}, {"extra": 1}):
            self.cmd("create", data={**plain, "when": {**self.MORNING, **wrong}}, bad=True)
        self.cmd("create", data={**self.definition, "when": self.MORNING}, bad=True)
        self.cmd("create", data=plain, bad=True)
        made = self.cmd("create", data={**plain, "when": {**self.MORNING, "days": ["fri", "mon"]}, "enabled": True})
        self.assertEqual((made["when"]["days"], made["every_minutes"]), (["mon", "fri"], 1440))
        self.assertEqual(self.local(made["next_at"])[-5:], "09:00")

        def edit(bad=False, **fields):
            now = self.cmd("status", "seo")["job"]
            return self.cmd("manage", "seo", data={"action": "schedule", "control_id": now["control_id"], "timeout_seconds": 60, **fields}, bad=bad)
        # What a client sends that sees only a daily task.
        self.assertIn("Update Tako", edit(every_minutes=1440, bad=True))
        self.assertEqual(edit(when=made["when"])["next_at"], made["next_at"])
        self.assertEqual(self.local(edit(when={**self.MORNING, "at": "17:45"})["next_at"])[-5:], "17:45")
        edit(when=self.MORNING, every_minutes=60, bad=True)
        edit(when={}, every_minutes=60, bad=True)
        back = edit(when=None, every_minutes=60)
        self.assertEqual((back["when"], back["every_minutes"]), (None, 60))
        self.assertLess(back["next_at"], time.time() + 3601)

    def test_the_third_failure_in_a_row_pauses_and_says_so(self):
        tool, db = self.tool()
        now = int(time.time())
        job = tool.put(db, {**self.definition, "timeout_seconds": 900, "enabled": True}, now)
        # A success starts the count again; one that the owner stopped doesn't count.
        for state in ("failed", "timed_out", "succeeded", "failed", "interrupted", "failed"):
            job = self.run_at(tool, db, job["next_at"], state)
            self.assertTrue(job["enabled"], state)
        self.assertEqual(job["failures"], 2)
        job = self.run_at(tool, db, job["next_at"], "failed")
        self.assertEqual((job["enabled"], job["failures"], job["paused_by_failures"]), (False, 3, True))
        self.assertIn("said\nPaused after 3 failures in a row", self.cmd("logs", "seo")["log"])
        self.assertFalse(self.tick())
        for enable in (("enable", "seo"), ("manage", "seo")):
            job = self.cmd(*enable, data={"action": "enable", "control_id": self.cmd("status", "seo")["job"]["control_id"]})
            self.assertEqual((job["enabled"], job["failures"], job["paused_by_failures"]), (True, 0, False))
            for _ in range(3):
                job = self.run_at(tool, db, job["next_at"], "failed")
            self.assertFalse(job["enabled"])

    def test_an_edit_clears_that_failures_paused_it(self):
        tool, db = self.tool()
        job = tool.put(db, {**self.definition, "timeout_seconds": 900, "enabled": True}, int(time.time()))
        for _ in range(3):
            job = self.run_at(tool, db, job["next_at"], "failed")
        self.assertTrue(job["paused_by_failures"])
        job = self.cmd("manage", "seo", data={"action": "schedule", "control_id": job["control_id"], "every_minutes": 30, "timeout_seconds": 60})
        self.assertEqual((job["enabled"], job["failures"], job["paused_by_failures"]), (False, 0, False))

    def test_what_the_old_scheduler_changed_in_between_counts(self):
        tool, db = self.tool()
        now = int(time.time())
        job = tool.put(db, {**self.definition, "timeout_seconds": 900, "enabled": True, "every_minutes": 1440, "when": self.MORNING}, now)
        for _ in range(3):
            job = self.run_at(tool, db, job["next_at"], "failed")
        # As 0.2.0 does both: it knows neither field and leaves them.
        config = json.loads(db.execute("SELECT config FROM jobs").fetchone()[0])
        db.execute("UPDATE jobs SET config=?, next_at=?", (json.dumps({**config, "every_minutes": 120}), now + 60))
        job = tool.summary(db, tool.lookup(db, "seo"))
        self.assertEqual((job["when"], job["every_minutes"], job["enabled"], job["failures"], job["paused_by_failures"]), (None, 120, True, 0, False))
        after = self.run_at(tool, db, now + 60, "failed")
        self.assertEqual((after["enabled"], after["failures"], after["next_at"]), (True, 1, now + 60 + 7200))

    def test_a_task_from_before_still_runs(self):
        self.cmd("put", data={**self.definition, "enabled": True})
        old = {"name": "seo", "cwd": "work", "argv": self.definition["argv"], "stdin": "as ever", "every_minutes": 60, "timeout_seconds": 900}
        self.db().execute("UPDATE jobs SET config=?, next_at=?", (json.dumps(old), int(time.time()) - 5))
        self.assertTrue(self.tick())
        after = self.cmd("status", "seo")["job"]
        self.assertEqual((after["last_run"]["state"], after["when"], after["failures"], after["enabled"]), ("succeeded", None, 0, True))
        self.assertIn("as ever", self.cmd("logs", "seo")["log"])

    def test_a_time_zone_that_is_gone_pauses_the_task_and_not_the_worker(self):
        plain = {key: value for key, value in self.definition.items() if key != "every_minutes"}
        self.cmd("create", data={**plain, "when": self.MORNING, "enabled": True})
        config = json.loads(self.db().execute("SELECT config FROM jobs").fetchone()[0])
        config["when"]["zone"] = "Europe/Gone"
        self.db().execute("UPDATE jobs SET config=?, next_at=?", (json.dumps(config), int(time.time()) - 5))
        self.assertTrue(self.tick())
        self.assertFalse(self.cmd("status", "seo")["job"]["enabled"])
        self.assertIn("Unknown time zone Europe/Gone", self.cmd("logs", "seo")["log"])

    def test_queue_and_controls(self):
        self.assertFalse(self.cmd("list")["worker_online"])
        self.cmd("put", data=self.definition)
        self.assertTrue(self.cmd("enable", "seo")["enabled"])
        self.cmd("remove", "seo", bad=True)
        self.cmd("run", "seo")
        self.cmd("run", "seo", bad=True)
        self.cmd("put", data=self.definition, bad=True)
        self.assertFalse(self.cmd("disable", "seo")["queued"])
        self.assertFalse(self.tick())
        self.assertEqual(self.cmd("remove", "seo"), {"removed": "seo"})
        self.cmd("status", "seo", bad=True)

    def test_edited_timing_and_manual_queue_are_independent(self):
        before = self.cmd("put", data=self.definition)

        def manage(job, action, bad=False, **kw):
            data = dict(action=action, control_id=job["control_id"], **kw)
            return self.cmd("manage", "seo", data=data, bad=bad)

        timing = dict(every_minutes=1440, timeout_seconds=1200)
        revised = manage(before, "schedule", **timing)
        self.assertFalse(revised["enabled"])
        self.assertEqual(revised["timeout_seconds"], 1200)
        manage(before, "run", bad=True)
        enabled = manage(revised, "enable")
        self.assertGreater(enabled["next_at"], int(time.time()) + 86000)
        same = manage(enabled, "schedule", every_minutes=1440, timeout_seconds=600)
        self.assertEqual(same["next_at"], enabled["next_at"])
        changed = manage(same, "schedule", every_minutes=30, timeout_seconds=600)
        self.assertLess(changed["next_at"], int(time.time()) + 1810)
        queued = manage(changed, "run")
        manage(queued, "schedule", bad=True, **timing)
        paused = manage(queued, "disable")
        self.assertTrue(paused["queued"])
        manage(queued, "cancel", bad=True)
        self.assertFalse(manage(paused, "cancel")["queued"])
        self.assertFalse(self.tick())

    def test_marking_one_result_seen_never_hides_the_next_or_changes_the_timer(self):
        before = self.cmd("put", data=dict(self.definition, enabled=True, argv=["/bin/false"]))

        def mark(job, action="seen", bad=False):
            return self.cmd("manage", "seo", data=dict(action=action, control_id=job["control_id"]), bad=bad)

        mark(before, bad=True)
        self.cmd("run", "seo")
        self.assertTrue(self.tick())
        first = self.cmd("status", "seo")["job"]
        self.assertEqual(first["last_run"]["state"], "failed")
        self.assertFalse(first["seen"])
        seen = mark(first)
        mark(first, bad=True)
        self.assertTrue(self.cmd("list")["jobs"][0]["seen"])
        self.assertEqual((first["last_run"], first["next_at"]), (seen["last_run"], seen["next_at"]))
        self.assertFalse(seen["queued"])
        unmarked = mark(seen, "unseen")
        self.assertFalse(unmarked["seen"])
        seen = mark(unmarked)
        self.cmd("run", "seo")
        self.assertTrue(self.tick())
        second = self.cmd("status", "seo")
        mark(seen, "unseen", bad=True)
        self.assertFalse(second["job"]["seen"])
        self.assertEqual(len(second["history"]), 2)
        self.assertNotEqual(first["last_run"]["id"], second["job"]["last_run"]["id"])

    def test_settings_cannot_replace_a_command_or_run_a_replacement_task(self):
        initial = self.cmd("put", data=self.definition)
        for extra in [dict(argv=["true"]), dict(attempts=1), dict(every_minutes=True),
                      dict(timeout_seconds=0), dict(every_minutes=525601), dict(enabled=True)]:
            data = dict(action="schedule", control_id=initial["control_id"], every_minutes=10, timeout_seconds=900)
            self.cmd("manage", "seo", data={**data, **extra}, bad=True)
        self.cmd("put", data=self.definition)
        self.cmd("manage", "seo", data=dict(action="run", control_id=initial["control_id"]), bad=True)
        self.assertFalse(self.tick())

    def test_worker_restart_marks_interruption_and_does_not_repeat(self):
        self.cmd("put", data=dict(self.definition, enabled=True))
        db = self.db()
        db.execute("UPDATE jobs SET next_at=1")
        db.execute("INSERT INTO runs(name,started_at,state) VALUES('seo',1,'running')")
        self.assertFalse(self.tick())
        row = self.cmd("status", "seo")["job"]
        self.assertGreater(row["next_at"], time.time())
        self.assertEqual(row["last_run"]["state"], "interrupted")

    def test_running_task_excludes_second_worker(self):
        # A gate keeps the first job running while the other CLIs start, even under
        # emulation. Testing lock contention must not race the separate timeout test.
        gate = self.home / "work" / "release"
        command = [sys.executable, "-c",
                   "from pathlib import Path\nimport time\nwhile not Path('release').exists(): time.sleep(.02)"]
        self.cmd("put", data=dict(self.definition, timeout_seconds=60, argv=command))
        self.cmd("run", "seo")
        with subprocess.Popen(TOOL + ["serve", "--once"], env={"HOME": str(self.home)},
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE) as worker:
            try:
                db = self.db()
                deadline = time.monotonic() + 12
                while time.monotonic() < deadline:
                    if db.execute("SELECT state FROM runs").fetchone() == ("running",):
                        break
                    time.sleep(0.02)
                else:
                    self.fail("The first worker did not start")
                self.assertTrue(self.cmd("list")["worker_online"])
                self.assertIn("already running", self.cmd("serve", "--once", bad=True))
                self.assertIn("already queued", self.cmd("run", "seo", bad=True))
            finally:
                gate.touch()
                worker.communicate(timeout=12)
            self.assertEqual(worker.returncode, 0)
        self.assertEqual(self.cmd("logs", "seo")["run"]["state"], "succeeded")

    def running(self, argv, **kw):
        """A worker that has started this command, and waits for it."""
        self.cmd("put", data=dict(self.definition, argv=argv, **kw))
        self.cmd("run", "seo")
        worker = subprocess.Popen(TOOL + ["serve", "--once"], env={"HOME": str(self.home)},
                                  stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        self.addCleanup(worker.communicate)
        self.addCleanup(worker.kill)
        self.until(lambda: list((self.home / ".tako-schedule").glob("run-*.log")), "The command's output isn't kept")
        return worker

    def until(self, ready, problem):
        deadline = time.monotonic() + 12
        while not ready():
            self.assertLess(time.monotonic(), deadline, problem)
            time.sleep(0.02)

    CHATTY = [sys.executable, "-c", "import time\nwhile True: print('tick',flush=True);time.sleep(.2)"]

    def test_owner_can_stop_a_running_command(self):
        self.assertIn("No job", self.cmd("stop", "seo", bad=True))
        worker = self.running(self.CHATTY)
        job = self.cmd("list")["jobs"][0]
        self.cmd("manage", "seo", data=dict(action="stop", control_id=job["control_id"]))
        worker.wait(timeout=12)
        latest = self.cmd("logs", "seo")
        self.assertEqual(latest["run"]["state"], "interrupted")
        self.assertIn("tick\n", latest["log"])
        self.assertTrue(latest["log"].endswith("Stopped by owner."))
        self.assertIn("isn't running", self.cmd("stop", "seo", bad=True))
        self.assertEqual(list((self.home / ".tako-schedule").glob("run-*")), [])
        self.cmd("put", data=self.definition)
        self.cmd("run", "seo")
        self.assertTrue(self.tick())
        self.assertEqual(self.cmd("logs", "seo")["run"]["state"], "succeeded")

    def test_a_killed_worker_leaves_the_output_and_no_private_folders(self):
        worker = self.running([sys.executable, "-c", "import time;print('sent the mail',flush=True);time.sleep(20)"])
        worker.kill()
        worker.wait()
        data = self.home / ".tako-schedule"
        (data / "codex-abandoned").mkdir()
        (data / "codex-abandoned/auth.json").symlink_to(self.home / "work")
        self.assertFalse(self.tick())
        latest = self.cmd("logs", "seo")
        self.assertEqual(latest["run"]["state"], "interrupted")
        self.assertIn("Check the previous command's effects", latest["log"])
        self.assertIn("sent the mail", latest["log"])
        self.assertEqual(sorted(p.name for p in data.iterdir()), ["queue.db", "worker.lock"])
        self.assertTrue((self.home / "work").is_dir())

    def test_a_result_waits_until_it_can_be_saved(self):
        worker = self.running([sys.executable, "-c", "import time\nprint('done',flush=True)\ntime.sleep(2)"])
        db = self.db()
        # A full disk refuses the write with the same error class as a lock held past the 5 s limit.
        db.execute("BEGIN IMMEDIATE")
        time.sleep(8)
        self.assertIsNone(worker.poll())
        db.execute("ROLLBACK")
        worker.wait(timeout=12)
        latest = self.cmd("logs", "seo")
        self.assertEqual(latest["run"]["state"], "succeeded")
        self.assertIn("done\n", latest["log"])
        self.assertIn("saved late", latest["log"])

    def test_running_task_times_out_its_group(self):
        command = [sys.executable, "-c", "import time;print('started',flush=True);time.sleep(40)"]
        self.cmd("put", data=dict(self.definition, timeout_seconds=2, argv=command))
        self.cmd("run", "seo")
        self.assertTrue(self.tick())
        latest = self.cmd("logs", "seo")
        self.assertEqual(latest["run"]["state"], "timed_out")
        self.assertEqual(latest["log"], "started\n")

    @unittest.skipUnless(sys.platform.startswith("linux"), "Linux subreaper")
    def test_detached_child_cannot_overlap_the_next_run(self):
        for wait, state in [(0, "succeeded"), (30, "timed_out")]:
            command = f"""
import subprocess, sys, time
child = subprocess.Popen([sys.executable, '-c', 'import time; time.sleep(30)'], start_new_session=True)
print(child.pid, flush=True)
time.sleep({wait})
"""
            self.cmd("put", data=dict(self.definition, timeout_seconds=2, argv=[sys.executable, "-c", command]))
            self.cmd("run", "seo")
            self.cmd("serve", "--once")
            latest = self.cmd("logs", "seo")
            self.assertEqual(latest["run"]["state"], state)
            self.assertFalse(Path(f"/proc/{int(latest['log'])}").exists())

    def test_output_and_history_are_bounded(self):
        cmd = [sys.executable, "-c", "print('x'*2000000+'end')"]
        self.cmd("put", data=dict(self.definition, argv=cmd))
        db = self.db()
        db.executemany("INSERT INTO runs(name,started_at,state) VALUES('seo',?,'failed')",
                       [(i,) for i in range(20)])
        self.cmd("run", "seo")
        self.assertTrue(self.tick())
        self.assertEqual(db.execute("SELECT COUNT(*) FROM runs").fetchone()[0], 20)
        latest = self.cmd("logs", "seo")
        self.assertTrue(latest["log"].endswith("end\n"))
        self.assertEqual(len(latest["log"]), 65536)

    def test_bad_definition_and_unsafe_workdir(self):
        (self.home / "link").symlink_to(self.other)
        for bad in [dict(name="../bad"), dict(every_minutes=0), dict(timeout_seconds=True),
                    dict(enabled=1), dict(cwd="link"), dict(argv="sh -c test"),
                    dict(argv=[]), dict(env={"PATH": "./"}), dict(cwd="/tmp")]:
            with self.subTest(bad=bad):
                self.cmd("put", data={**self.definition, **bad}, bad=True)
        self.cmd("put", data=self.definition)
        (self.home / "work").rmdir()
        (self.home / "work").symlink_to(self.other)
        self.cmd("run", "seo")
        self.assertTrue(self.tick())
        self.assertEqual(self.cmd("status", "seo")["job"]["last_run"]["state"], "failed")

    def test_private_data_dir_required(self):
        (self.home / ".tako-schedule").symlink_to(self.other)
        self.assertIn("private directory", self.cmd("list", bad=True))
        self.assertFalse((self.other / "queue.db").exists())


if __name__ == "__main__":
    unittest.main(verbosity=2)
