"""The unit under a real user systemd: restarting it must leave agents alone. Uses a unit of its own name,
kept in the runtime folder. Run with TAKO_TEST_SYSTEMD=1."""

import json
import os
import subprocess
import tempfile
import time
import unittest
from pathlib import Path

from harness import SERVER, BrainCase


def systemctl(*args):
    return subprocess.run(["systemctl", "--user", *args], capture_output=True, text=True).stdout.strip()


def alone(unit):
    """Without the line that stops the unit with the old name: here that is the user's real service."""
    kept = [line for line in unit.splitlines(keepends=True) if not line.startswith("Conflicts=")]
    assert len(kept) == len(unit.splitlines()) - 1
    return "".join(kept)


@unittest.skipUnless(os.environ.get("TAKO_TEST_SYSTEMD") == "1", "set TAKO_TEST_SYSTEMD=1 to use this user's systemd")
class SystemdTests(BrainCase):
    def start_service(self):
        self.unit = f"trout-server-test-{os.getpid()}.service"
        self.file = Path(os.environ["XDG_RUNTIME_DIR"]) / "systemd/user" / self.unit
        self.file.parent.mkdir(parents=True, exist_ok=True)
        text = (SERVER / "systemd/trout-server.service").read_text()
        real = "%h/.local/share/trout-server/current/bin/trout-server serve"
        self.assertIn(real, text)
        self.file.write_text(alone(text).replace(real, f"{SERVER}/bin/trout-server --home {self.home} serve\nEnvironment=TMUX_TMPDIR={self.root}"))
        systemctl("daemon-reload")
        systemctl("start", self.unit)
        self.assertEqual(systemctl("is-active", self.unit), "active")

    def stop_service(self, how=None):
        systemctl("stop", self.unit)
        self.file.unlink(missing_ok=True)
        systemctl("daemon-reload")

    def service_log(self):
        return subprocess.run(["journalctl", "--user", "-u", self.unit, "-n", "30"], capture_output=True, text=True).stdout

    def pid(self, agent):
        return self.tmux("display-message", "-p", "-t", f"={agent['tmux']}:", "#{pane_pid}").strip()

    def test_restart_and_kill_leave_agents_running_and_memory_kills_spare_them(self):
        window = self.window()
        agent = self.start(window, "one")
        pid = self.pid(agent)
        cgroup = Path(f"/proc/{pid}/cgroup").read_text().strip()
        self.assertNotIn(self.unit, cgroup)
        scope = cgroup.rsplit("/", 1)[1]
        self.assertEqual(systemctl("show", scope, "-p", "OOMPolicy", "--value"), "continue")
        window.do("message.send", to="@one", text="work 4")
        self.wait_state(window, agent["id"], "working")
        for step in (("restart", self.unit), ("kill", "-s", "KILL", "--kill-whom=main", self.unit)):
            before = systemctl("show", self.unit, "-p", "MainPID", "--value")
            systemctl(*step)
            self.until(lambda: systemctl("show", self.unit, "-p", "MainPID", "--value") not in ("0", before) and self.answers())
            self.assertEqual(self.pid(agent), pid)
        done = self.wait_state(self.window(), agent["id"], "idle")
        self.assertEqual(done["last_reply"], "done with work 4")
        self.assertEqual(self.prompts("one"), ["work 4"])


@unittest.skipUnless(os.environ.get("TAKO_TEST_SYSTEMD") == "1", "set TAKO_TEST_SYSTEMD=1 to use this user's systemd")
class SchedulerUnitTests(unittest.TestCase):
    """The scheduler's unit under a name of its own, with a home of its own."""
    def test_it_runs_a_task_and_comes_back_after_a_kill(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        tool, text = SERVER.parent / "scripts/dedicated/schedule/tako-schedule", (SERVER / "systemd/trout-schedule.service").read_text()  # rebrand:keep: its name stays
        unit = f"trout-schedule-test-{os.getpid()}.service"
        file = Path(os.environ["XDG_RUNTIME_DIR"]) / "systemd/user" / unit
        file.parent.mkdir(parents=True, exist_ok=True)
        installed = "%h/.local/share/trout-server/current/schedule/tako-schedule"  # rebrand:keep: its name stays
        self.assertEqual(text.count(installed), 2)
        file.write_text(alone(text).replace(installed, str(tool)).replace("RestartSec=5", f"RestartSec=1\nEnvironment=HOME={folder.name}"))
        self.addCleanup(systemctl, "daemon-reload")
        self.addCleanup(file.unlink)
        self.addCleanup(systemctl, "stop", unit)

        def call(*words, given=None):
            done = subprocess.run([str(tool), *words], input=json.dumps(given), env={"HOME": folder.name, "PATH": "/usr/bin:/bin"}, capture_output=True, text=True)
            self.assertEqual(done.returncode, 0, done.stderr)
            return json.loads(done.stdout)

        def until(done):
            for _ in range(150):
                if done():
                    return
                time.sleep(0.1)
            self.fail("it never happened")
        call("create", given={"name": "who", "cwd": ".", "every_minutes": 60, "argv": ["/usr/bin/id", "-un"]})
        systemctl("daemon-reload")
        systemctl("start", unit)
        until(lambda: call("list")["worker_online"])
        systemctl("kill", "-s", "KILL", unit)
        until(lambda: not call("list")["worker_online"])
        until(lambda: call("list")["worker_online"])
        call("run", "who")
        until(lambda: (call("logs", "who")["run"] or {}).get("state") == "succeeded")


if __name__ == "__main__":
    unittest.main()
