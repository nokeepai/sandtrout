"""The change of name on a server, in a home, a systemd and a tmux of its own: nothing here can reach the real ones.

The version before is the real one, taken from git and installed by its own installer. A stand-in agent
that it started runs through everything. Run with SANDTROUT_TEST_SWITCH=1 and SANDTROUT_TEST_SWITCH_BEFORE=COMMIT,
in a repository that has such a commit; it takes some minutes.
"""

import json
import os
import shutil
import signal
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path
from unittest import mock

from harness import SERVER, clean_env

import switch

# rebrand:keep-start: this is about the names before
# A commit from before the change of name, with server/ and scripts/dedicated/ in it. A public checkout has none.
BEFORE = os.environ.get("SANDTROUT_TEST_SWITCH_BEFORE", "")
OLD, OLD_SCHEDULER, NEW, NEW_SCHEDULER = "tako-brain", "tako-schedule", "trout-server", "trout-schedule"
OLD_PACKAGE = "tako_brain"
VARIABLES = "TAKO_BRAIN_"

SEED = f"""
import asyncio, json, sys
from pathlib import Path
sys.path.insert(0, sys.argv[1])
from {OLD_PACKAGE} import agents, service
from {OLD_PACKAGE}.paths import usual_home
brain = service.open_brain(usual_home())
work = Path(sys.argv[2])
project, branch = asyncio.run(agents.project_of(work))
for label in ("one", "two"):
    brain.store.put("agent", agents.new_record(brain, {{"kind": "claude", "label": label}}, work, project, branch, None))
brain.store.close()
"""
# rebrand:keep-end

DRIVER = """
import os, signal, sys
from pathlib import Path
sys.path.insert(0, sys.argv[1])
import switch
how, where = sys.argv[3], int(sys.argv[4])
count = 0
def after(step):
    global count
    count += 1
    print("step", step, flush=True)
    if count == where:
        if how == "kill": os.kill(os.getpid(), signal.SIGKILL)
        raise switch.Trouble("made to fail after: " + step)
try:
    switch.cross(switch.here(), Path(sys.argv[2]), after)
except switch.Trouble as trouble:
    print("TROUBLE", trouble)
"""


class DamagedNotesTests(unittest.TestCase):
    """With a stand-in for systemctl that only writes down what it is asked."""
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        home = Path(folder.name)
        self.place = switch.Place(home, home / "units", home / "state")
        self.place.notes.parent.mkdir(parents=True)
        self.place.units.mkdir()
        for name in switch.ALL:
            self.place.unit(name).write_text("[Service]\n")
        self.asked = []
        stand_in = mock.patch.object(switch, "_systemctl", lambda *words: (self.asked.append(words), (True, ""))[1])
        stand_in.start()
        self.addCleanup(stand_in.stop)

    def whole(self):
        return {"files": {str(path): switch._read(path) for path in switch._watched(self.place)}, "running": [switch.names.PROGRAM]}

    def test_nothing_is_stopped_for_notes_that_are_not_whole(self):
        whole, unit = self.whole(), str(self.place.unit(switch.names.PROGRAM))
        stranger = self.place.home / "stranger"
        stranger.write_text("mine")
        files = whole["files"]
        texts = ["", json.dumps(whole)[:200], "{}", "[]", "null", json.dumps({"files": files}), json.dumps({"running": []}), json.dumps({**whole, "running": "all"}),
                 json.dumps({**whole, "running": ["sshd"]}), json.dumps({**whole, "files": {**files, str(stranger): None}}),
                 json.dumps({**whole, "files": {k: v for k, v in files.items() if k != unit}}), json.dumps({**whole, "files": {**files, unit: {"text": "x"}}}),
                 json.dumps({**whole, "files": {**files, unit: "x"}}), json.dumps({**whole, "files": [1]})]
        for text in texts:
            with self.subTest(text=text[:60]):
                self.place.notes.write_text(text)
                self.asked.clear()
                with self.assertRaises(switch.Trouble) as caught:
                    switch.cross(self.place, self.place.home / "version")
                self.assertIn(str(self.place.notes), str(caught.exception))
                self.assertEqual(self.asked, [("show-environment",)])
                self.assertEqual((self.place.notes.read_text(), stranger.read_text(), self.whole()["files"]), (text, "mine", files))

    def test_whole_notes_are_taken_and_only_known_paths_are_written(self):
        whole = self.whole()
        self.place.notes.write_text(json.dumps(whole))
        self.assertEqual(switch._earlier_notes(self.place), whole)
        stranger = self.place.home / "stranger"
        stranger.write_text("mine")
        switch._undo(self.place, {"files": {**whole["files"], str(stranger): None}, "running": []})
        self.assertEqual(stranger.read_text(), "mine")


@unittest.skipUnless(os.environ.get("SANDTROUT_TEST_SWITCH") == "1" and BEFORE,
                     "set SANDTROUT_TEST_SWITCH=1 and SANDTROUT_TEST_SWITCH_BEFORE; it starts a systemd of its own")
class SwitchTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.root = Path(tempfile.mkdtemp(prefix="sw-"))
        cls.addClassCleanup(cls.clean)
        cls.home, cls.runtime, cls.work, cls.before = (cls.root / n for n in ("h", "run", "work", "before"))
        for folder in (cls.home, cls.runtime, cls.work, cls.before, cls.root / "tmux"):
            folder.mkdir(mode=0o700)
        cls.socket = f"swtest-{os.getpid()}"
        cls.env = {k: v for k, v in clean_env().items() if not k.startswith(("XDG_", "DBUS_", "SANDTROUT_")) and k not in ("NOTIFY_SOCKET", "MANAGERPID", "INVOCATION_ID")}
        cls.env |= {"HOME": str(cls.home), "XDG_RUNTIME_DIR": str(cls.runtime), "TMUX_TMPDIR": str(cls.root / "tmux")}
        cls.start_systemd()
        cls.units, cls.state = cls.home / ".config/systemd/user", cls.home / ".local/state" / OLD
        archive = subprocess.run(["git", "-C", str(SERVER.parent), "archive", BEFORE, "server", "scripts/dedicated"], capture_output=True, check=True).stdout
        subprocess.run(["tar", "-x", "-C", str(cls.before)], input=archive, check=True)
        cls.install(cls.before / "server/install.sh")
        cls.old_version = (cls.home / ".local/share" / OLD / "current").resolve()
        cls.seed()
        cls.systemctl("enable", "--now", OLD, OLD_SCHEDULER)
        cls.until(lambda: [a["state"] for a in cls.agents()] == ["idle", "idle"])
        cls.pid = cls.pane()

    @classmethod
    def start_systemd(cls):
        inner = ["env", "-i", *(f"{k}={v}" for k, v in cls.env.items()), "/usr/lib/systemd/systemd", "--user"]
        log = open(cls.root / "systemd.log", "w")
        cls.systemd = subprocess.Popen(["systemd-run", "--user", "--scope", "--quiet", "--collect", "-p", "Delegate=yes", *inner], stdout=log, stderr=log)
        cls.until(lambda: (cls.runtime / "systemd/private").exists())

    @classmethod
    def seed(cls):
        """An agent put in the database, as a window would have done: no window opens from here."""
        cls.state.mkdir(mode=0o700, parents=True)
        (cls.root / "logs").mkdir()
        fake = [sys.executable, str(cls.before / "server/tests/fake_cli.py")]
        (cls.state / "config.json").write_text(json.dumps({"tmux_socket": cls.socket, "programs": {"claude": fake}, "environment": {"all": {"FAKE_LOG": str(cls.root / "logs")}}}))
        cls.call([sys.executable, "-c", SEED, str(cls.old_version), str(cls.work)])

    @classmethod
    def clean(cls):
        if hasattr(cls, "units"):
            cls.call(["systemctl", "--user", "stop", OLD, NEW, OLD_SCHEDULER, NEW_SCHEDULER], check=False)
            cls.call(["tmux", "-L", cls.socket, "kill-server"], check=False)
        if hasattr(cls, "systemd"):
            cls.systemd.send_signal(signal.SIGTERM)
            try:
                cls.systemd.wait(20)
            except subprocess.TimeoutExpired:
                cls.systemd.kill()
        shutil.rmtree(cls.root, ignore_errors=True)

    # Small tools

    @classmethod
    def call(cls, command, check=True, **more):
        done = subprocess.run(command, env=cls.env, capture_output=True, text=True, timeout=180, **more)
        if check and done.returncode:
            raise AssertionError(f"{command[:4]} gave {done.returncode}\n{done.stdout}\n{done.stderr}")
        return done

    @classmethod
    def systemctl(cls, *words, check=True):
        return cls.call(["systemctl", "--user", *words], check=check).stdout.strip()

    @classmethod
    def install(cls, script, *words, check=True):
        return cls.call([str(script), *words], check=check)

    @classmethod
    def until(cls, check, seconds=40):
        end = time.time() + seconds
        while time.time() < end:
            if found := check():
                return found
            time.sleep(0.1)
        log = (cls.root / "systemd.log").read_text()[-3000:]
        raise AssertionError(f"it never happened\n{log}")

    @classmethod
    def agents(cls):
        import sqlite3
        with sqlite3.connect(f"file:{cls.state / 'brain.db'}?mode=ro", uri=True) as database:
            return [json.loads(row[0]) for row in database.execute("SELECT data FROM records WHERE kind='agent'")]

    @classmethod
    def pane(cls):
        """The process and whether it ended, of each agent."""
        found = dict(line.split(" ", 1) for line in cls.call(["tmux", "-L", cls.socket, "list-panes", "-a", "-F", "#{session_name} #{pane_pid} #{pane_dead}"]).stdout.splitlines())
        return {a["label"]: found.get(a["tmux"]) for a in cls.agents()}

    def drive(self, version, how="fail", where=0):
        done = self.call([sys.executable, "-I", "-B", "-c", DRIVER, str(SERVER), str(version), how, str(where)], check=False)
        return done.stdout + done.stderr, done.stdout.count("step ")

    def files(self):
        roots = (self.units, self.home / ".local/bin", *(self.home / ".local/share" / n / "current" for n in (OLD, NEW)))
        found = {}
        for root in roots:
            for path in [root] if root.is_symlink() or not root.is_dir() else sorted(root.rglob("*")):
                if path.is_symlink():
                    found[str(path)] = os.readlink(path)
                elif path.is_file():
                    found[str(path)] = path.read_text()
        return found

    def check(self, is_new):
        """One service runs, under the right name, starts with the server, and has not lost its agent."""
        running, other = (NEW, OLD) if is_new else (OLD, NEW)
        self.until(lambda: self.systemctl("is-active", running, check=False) == "active")
        main = self.systemctl("show", "-P", "MainPID", running)
        command = Path(f"/proc/{main}/cmdline").read_bytes().decode().replace("\0", " ")
        self.assertIn(f"{self.home}/.local/share/{running}/", command)
        if is_new:
            self.assertEqual(self.systemctl("show", "-P", "MainPID", other), main)  # its other name
        else:
            self.assertNotEqual(self.systemctl("is-active", other, check=False), "active")
        self.assertEqual({p.name for p in (self.units / "default.target.wants").iterdir()},
                         {f"{running}.service", f"{NEW_SCHEDULER if is_new else OLD_SCHEDULER}.service"})
        self.assertEqual(self.systemctl("is-active", NEW_SCHEDULER if is_new else OLD_SCHEDULER, check=False), "active")
        self.assertEqual(self.pane(), self.pid)
        self.assertNotIn("exited", [a["state"] for a in self.agents()])
        self.assertFalse((self.home / f".local/share/{NEW}-switch.json").exists())
        # The new commands come with the first switch and then stay, also after going back.
        known = [n for n in (OLD, NEW, OLD_SCHEDULER, NEW_SCHEDULER) if is_new or n in (OLD, OLD_SCHEDULER) or (self.home / ".local/bin" / n).is_symlink()]
        for name in (n for n in known if n in (OLD, NEW)):
            self.assertRegex(self.call([str(self.home / ".local/bin" / name), "version"]).stdout, r"^\d")
        for name in (n for n in known if n in (OLD_SCHEDULER, NEW_SCHEDULER)):
            self.assertTrue(json.loads(self.call([str(self.home / ".local/bin" / name), "list"]).stdout)["worker_online"], name)
        self.assertIn("@two", self.as_the_agent("list_agents"))

    def as_the_agent(self, tool, **arguments):
        """One tool call with the variables and the program that the running agent has had since its start."""
        pid = self.pid["one"].split()[0]
        entries = Path(f"/proc/{pid}/environ").read_bytes().split(b"\0")
        env = dict(e.decode().split("=", 1) for e in entries if b"=" in e)
        self.assertIn(VARIABLES + "TOKEN", env)
        side = self.old_version / OLD_PACKAGE / "agentside.py"
        return subprocess.run([sys.executable, "-I", "-S", str(side), "tool", tool, json.dumps(arguments)], env=env, capture_output=True, text=True, timeout=60).stdout

    def new_version(self):
        said = self.install(SERVER / "install.sh").stdout
        return said, next(iter(sorted((self.home / ".local/share" / NEW / "versions").iterdir(), key=lambda p: p.stat().st_mtime, reverse=True)))

    # The tests, in the order of their names: each begins and ends with the version before

    def test_1_installing_alone_changes_nothing(self):
        before = self.files()
        said, _ = self.new_version()
        self.assertIn("--switch", said)
        self.assertEqual(self.files(), before)
        self.check(is_new=False)

    def test_2_there_and_back_twice(self):
        _, version = self.new_version()
        for _ in range(2):
            said = self.install(SERVER / "install.sh", "--switch").stdout
            self.check(is_new=True)
            name = said.split("Current version: ")[1].split()[0]
            self.assertIn(f"current: {name}", self.install(SERVER / "install.sh", "--list").stdout)
            self.assertIn("alias", self.systemctl("is-enabled", OLD, check=False))
            self.systemctl("restart", OLD)  # what older texts tell people to do
            self.check(is_new=True)
            self.install(version / "install.sh", "--use", self.old_version.name)
            self.check(is_new=False)

    def test_3_a_failure_or_a_kill_after_each_step(self):
        _, version = self.new_version()
        for target, start_is_new in ((version, False), (self.old_version, True)):
            if start_is_new:  # the same version as below, also where the checkout has changes and each install gets a name of its own
                self.drive(version)
            before, where = self.files(), 1
            while True:
                said, reached = self.drive(target, "fail", where)
                if reached < where:  # it went through: there are no more steps
                    self.assertNotIn("TROUBLE", said)
                    break
                with self.subTest(target=target.name, failed=said.splitlines()[-1]):
                    self.assertIn("Everything is as it was before", said)
                    self.assertEqual(self.files(), before)
                    self.check(is_new=start_is_new)
                where += 1
            self.check(is_new=not start_is_new)
            back = self.old_version if not start_is_new else version
            self.drive(back)
            self.check(is_new=start_is_new)
            before = self.files()  # the new folder may point to another version now than before the first trip
            for step in range(1, where):
                with self.subTest(target=target.name, killed=step):
                    said, reached = self.drive(target, "kill", step)
                    self.assertEqual(reached, step)
                    self.boot_would_start_one()
                    said, _ = self.drive(target, "fail", 1)  # the next run first puts back, and then fails itself
                    self.assertIn("cut short", said)
                    self.assertEqual(self.files(), before)
                    self.check(is_new=start_is_new)
            self.drive(self.old_version)
            self.check(is_new=False)

    def boot_would_start_one(self):
        """What default.target would start now, each unit counted once however many names it has."""
        wanted = {(self.units / p.name).resolve() for p in (self.units / "default.target.wants").iterdir() if p.name.startswith((OLD, NEW))}
        self.assertEqual(len(wanted), 1, wanted)
        text = next(iter(wanted)).read_text()
        program = next(line for line in text.splitlines() if line.startswith("ExecStart=")).split("=", 1)[1].split()[0].replace("%h", str(self.home))
        self.assertTrue(os.access(program, os.X_OK), program)
        # And really: everything off, the files read anew, and what is enabled started.
        self.systemctl("stop", OLD, NEW, OLD_SCHEDULER, NEW_SCHEDULER, check=False)
        self.systemctl("daemon-reload")
        self.systemctl("start", "default.target")
        def running():
            mains = {self.systemctl("show", "-P", "MainPID", name, check=False) for name in (OLD, NEW) if self.systemctl("is-active", name, check=False) == "active"}
            return len(mains) == 1
        self.until(running)
        time.sleep(0.5)
        self.assertTrue(running())
        self.assertEqual(self.pane(), self.pid)

    def test_8_a_working_agent_and_a_waiting_message(self):
        """Forward, back with the older version's own installer, and forward again."""
        self.new_version()
        self.as_the_agent("send_message", to="@two", text="work 12")
        self.until(lambda: next(a["state"] for a in self.agents() if a["label"] == "two") == "working")
        self.as_the_agent("send_message", to="@two", text="say only-once")
        self.install(SERVER / "install.sh", "--switch")
        self.install(self.before / "server/install.sh", "--use", self.old_version.name)
        self.systemctl("restart", OLD)
        self.install(SERVER / "install.sh", "--switch")
        self.assertEqual(next(a["state"] for a in self.agents() if a["label"] == "two"), "working")
        logs = lambda: "".join(f.read_text() for f in (self.root / "logs").iterdir() if f.is_file())  # noqa: E731
        self.until(lambda: "say only-once" in logs())
        time.sleep(3)
        prompts = [line for line in logs().splitlines() if '"prompt"' in line and "say only-once" in line]
        self.assertEqual(len(prompts), 1, prompts)
        self.check(is_new=True)
        self.install(SERVER / "install.sh", "--use", self.old_version.name)
        self.check(is_new=False)

    def test_4_the_old_installer_after_the_switch(self):
        self.new_version()
        self.install(SERVER / "install.sh", "--switch")
        self.install(self.before / "server/install.sh", "--use", self.old_version.name)
        self.systemctl("restart", OLD)
        self.until(lambda: self.systemctl("is-active", NEW, check=False) != "active")
        self.assertEqual(self.systemctl("is-active", OLD), "active")
        self.assertEqual(self.pane(), self.pid)
        # And forward again from that mixture, then properly back.
        self.install(SERVER / "install.sh", "--switch")
        self.check(is_new=True)
        self.install(SERVER / "install.sh", "--use", self.old_version.name)
        self.check(is_new=False)

    def test_5_a_second_one_on_the_same_home_stops_for_good(self):
        done = self.call([str(SERVER / "bin" / NEW), "serve"], check=False)
        self.assertEqual(done.returncode, 75)
        self.assertRegex(done.stderr, "already running for .*, so this second one stops")
        self.check(is_new=False)

    def test_6_the_old_command_speaks_as_before(self):
        self.new_version()
        self.install(SERVER / "install.sh", "--switch")
        self.systemctl("stop", NEW)
        for name in (OLD, NEW):
            said = self.call([str(self.home / ".local/bin" / name), "connect"], check=False, stdin=subprocess.DEVNULL).stderr
            self.assertIn(f"{name}: the service isn't running", said)
        self.systemctl("start", NEW)
        self.install(SERVER / "install.sh", "--use", self.old_version.name)
        self.check(is_new=False)

    def test_7_a_running_task_is_not_cut_off(self):
        import sqlite3
        _, version = self.new_version()
        with sqlite3.connect(self.home / ".tako-schedule/queue.db") as database:  # rebrand:keep: its folder stays
            database.execute("INSERT INTO runs (name, started_at, state) VALUES ('nightly', 1, 'running')")
        try:
            said, reached = self.drive(version)
            self.assertIn("nightly runs now", said)
            self.assertEqual(reached, 0)
        finally:
            with sqlite3.connect(self.home / ".tako-schedule/queue.db") as database:  # rebrand:keep: as above
                database.execute("DELETE FROM runs WHERE name='nightly'")
        self.check(is_new=False)


if __name__ == "__main__":
    unittest.main()
