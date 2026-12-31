"""Runs the real service in a throwaway folder with its own tmux server, and talks to it as a window would."""

import json
import os
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import time
import unittest
import uuid
from pathlib import Path

SERVER = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(SERVER))

COMMAND = str(SERVER / "bin/trout-server")


TMUX_FOLDER = {}


def clean_env(**more):
    """Without the variables of an agent that may be running the tests."""
    env = {k: v for k, v in os.environ.items() if not k.startswith(("HT_", "TAKO", "SANDTROUT", "CLAUDE", "TMUX"))}  # rebrand:keep: both, as whoever runs the tests may be an agent
    return {**env, **TMUX_FOLDER, **more}


class Window:
    def __init__(self, home, token, hello=True):
        self.socket = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.socket.settimeout(20)
        self.reader, self.events, self.number = None, [], 0
        try:
            self.socket.connect(str(home / "client.sock"))
            self.reader = self.socket.makefile("r", encoding="utf-8")
            if hello:
                self.hello = self.ask("hello", protocol=1, token=token)["result"]
        except (OSError, KeyError):
            self.close()
            raise

    def send(self, method, **params):
        self.number += 1
        self.socket.sendall(json.dumps({"id": self.number, "method": method, "params": params}).encode() + b"\n")
        return self.number

    def ask(self, method, **params):
        number = self.send(method, **params)
        while True:
            message = self.next()
            if message is None:
                raise ConnectionError("closed")
            if "event" not in message and message["id"] in (number, None):
                return message

    def do(self, method, **params):
        params.setdefault("request_id", str(uuid.uuid4()))
        reply = self.ask(method, **params)
        if "error" in reply:
            raise AssertionError(reply["error"])
        return reply["result"]

    def next(self):
        line = self.reader.readline()
        if not line:
            return None
        message = json.loads(line)
        if "event" in message:
            self.events.append(message["event"])
        return message

    def drain(self, until):
        """Reads events up to number `until`."""
        while not self.events or self.events[-1]["seq"] < until:
            if self.next() is None:
                raise ConnectionError("closed")
        return self.events

    def close(self):
        if self.reader:
            self.reader.close()
        self.socket.close()


class BrainCase(unittest.TestCase):
    def setUp(self):
        self.root = Path(tempfile.mkdtemp(prefix="tb-"))
        self.home, self.logs, self.work = self.root / "h", self.root / "logs", self.root / "work"
        for folder in (self.home, self.logs, self.work):
            folder.mkdir()
        self.tmux_socket = f"tbtest-{os.getpid()}-{self.root.name[3:]}"
        TMUX_FOLDER["TMUX_TMPDIR"] = str(self.root)  # its sockets go with everything else
        self.configure()
        self.windows, self.service = [], None
        self.addCleanup(self.clean)
        self.start_service()

    def configure(self):
        fake = [sys.executable, str(SERVER / "tests/fake_cli.py")]
        (self.home / "config.json").write_text(json.dumps({"tmux_socket": self.tmux_socket, "programs": {"claude": fake},
                                                           "environment": {"all": {"FAKE_LOG": str(self.logs)}}, "accept_app_agents": True}))

    def clean(self):
        for window in self.windows:
            window.close()
        self.stop_service()
        self.tmux("kill-server")
        shutil.rmtree(self.root, ignore_errors=True)

    def start_service(self):
        self.log = open(self.root / "service.log", "a")
        self.service = subprocess.Popen([COMMAND, "--home", str(self.home), "serve"], env=clean_env(), stdout=self.log, stderr=self.log)
        self.until(self.answers, "the service didn't start")

    def answers(self):
        try:
            self.window().close()
            return True
        except (OSError, FileNotFoundError):
            return False

    def stop_service(self, how=signal.SIGTERM):
        if self.service and self.service.poll() is None:
            self.service.send_signal(how)
            self.service.wait(15)
        if self.service:
            self.log.close()

    def service_log(self):
        return (self.root / "service.log").read_text()

    def token(self):
        return (self.home / "cli-token").read_text()

    def window(self, token=None):
        window = Window(self.home, token or self.token())
        self.windows.append(window)
        return window

    def until(self, check, why="it never happened", seconds=20):
        deadline = time.time() + seconds
        while time.time() < deadline:
            result = check()
            if result:
                return result
            time.sleep(0.05)
        self.fail(f"{why}\n--- service log\n{self.service_log()[-3000:]}")

    # Shorthands

    def record(self, window, kind, record_id):
        return next((r for r in window.ask("snapshot")["result"][kind + "s"] if r["id"] == record_id), None)

    def start(self, window, label, **more):
        agent = window.do("agent.start", kind="claude", label=label, cwd=str(self.work), **more)["agent"]
        return self.wait_state(window, agent["id"], "idle") if not more.get("task") else agent

    def wait_state(self, window, agent_id, *states):
        def check():
            agent = self.record(window, "agent", agent_id)
            return agent if agent["state"] in states else None
        return self.until(check, f"the maker never became {states}")

    def wait_message(self, window, message_id, *states):
        def check():
            message = self.record(window, "message", message_id)
            return message if message["state"] in states else None
        return self.until(check, f"{message_id} never became {states}")

    def wait_approval(self, window, *states, number=0):
        def check():
            found = [a for a in window.ask("snapshot")["result"]["approvals"] if a["state"] in states]
            return found[number] if len(found) > number else None
        return self.until(check, f"no request became {states}")

    def facts(self, label):
        path = self.logs / f"{label}.jsonl"
        return [json.loads(line) for line in path.read_text().splitlines()] if path.exists() else []

    def prompts(self, label):
        return [f["prompt"] for f in self.facts(label) if "prompt" in f]

    def tmux(self, *args):
        return subprocess.run(["tmux", "-u", "-L", self.tmux_socket, *args], capture_output=True, text=True, env=clean_env()).stdout
