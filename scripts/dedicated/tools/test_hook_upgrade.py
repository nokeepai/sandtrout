"""Agents go on while Tako replaces the server's `ht` under them. What 0.2.0's `ht` still held for the
Mac must arrive once and in order. fixtures/ht-0.2.0.sh is what 0.2.0 wrote."""
import http.server
import json
from pathlib import Path
import re
import socket
import subprocess
import tempfile
import threading
import time
import unittest

HERE = Path(__file__).parent
SOURCE = HERE.parents[2] / "Sources/Sandtrout/IPC/RemoteAgentConfig.swift"


def this_ht():
    """The text in Swift's `htShim()`, with its values as in the fixture."""
    text = SOURCE.read_text()
    text = text[text.index("func htShim()"):]
    text = text[text.index('#"""\n') + 5:]
    end = re.search(r'\n( *)"""#', text)
    lines = [line.removeprefix(end[1]) for line in text[:end.start()].split("\n")]
    text = "\n".join(lines).replace("\\#(port)", "@PORT@").replace("\\#(home)", "@HOME@")
    text = text.replace("\\#(OutsideNames.mcpServerOnBox)", "tako")
    return text.replace("\\#(shellQuote(offlinePath))", "'@HOME@/.tako/mcp-offline.json'") + "\n"


class Mac:
    """Where Tako listens. Down until `up`."""
    def __init__(self):
        heard = self.heard = []

        class Hook(http.server.BaseHTTPRequestHandler):
            def do_POST(self):
                heard.append(json.loads(self.rfile.read(int(self.headers["Content-Length"])))["n"])
                self.send_response(200)
                self.end_headers()

            def log_message(self, *_):
                pass
        self.hook = Hook
        free = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Hook)
        self.port = free.server_address[1]
        free.server_close()

    def up(self, case):
        server = http.server.ThreadingHTTPServer(("127.0.0.1", self.port), self.hook)
        threading.Thread(target=server.serve_forever, daemon=True).start()
        case.addCleanup(server.server_close)
        case.addCleanup(server.shutdown)


class HookUpgrade(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.root = Path(folder.name)
        self.ht = self.root / "home/.tako/bin/ht"
        self.ht.parent.mkdir(parents=True)
        (self.root / "shm").mkdir()
        self.mac, self.sent = Mac(), 0
        self.env = {"HOME": str(self.root / "home"), "PATH": "/usr/bin:/bin", "TAKO_SHM_DIR": str(self.root / "shm"),
                    "TAKO_BRIDGE_PORT": str(self.mac.port), "HT_SESSION_ID": "MADE-UP-1", "HT_HOOK_TOKEN": "made.up"}

    def install(self, text):
        fresh = self.ht.with_suffix(".new")
        fresh.write_text(text.replace("@HOME@", str(self.root / "home")).replace("@PORT@", str(self.mac.port)))
        fresh.chmod(0o755)
        fresh.rename(self.ht)

    def events(self, count):
        for _ in range(count):
            self.sent += 1
            subprocess.run([self.ht, "hook", "claude"], env=self.env, input=json.dumps({"hook_event_name": "Stop", "n": self.sent}), text=True, check=True)
            time.sleep(0.05)

    def all_arrive_once_in_order(self):
        subprocess.run([self.ht, "flush"], env=self.env)
        until = time.monotonic() + 15
        while len(self.mac.heard) < self.sent and time.monotonic() < until:
            time.sleep(0.1)
        time.sleep(0.5)  # a second copy would come now
        self.assertEqual(self.mac.heard, list(range(1, self.sent + 1)))

    def test_events_that_waited_for_the_mac_during_the_upgrade(self):
        self.install((HERE / "fixtures/ht-0.2.0.sh").read_text())
        self.events(5)
        self.install(this_ht())
        self.events(2)
        self.mac.up(self)
        self.all_arrive_once_in_order()

    def test_events_during_the_upgrade_with_the_mac_there(self):
        self.mac.up(self)
        self.install((HERE / "fixtures/ht-0.2.0.sh").read_text())
        self.events(3)
        self.install(this_ht())
        self.events(3)
        self.all_arrive_once_in_order()

    def test_many_at_once_all_wait_for_the_mac(self):
        """Parallel tools and helpers: no older Tako was there, so nothing is overtaken."""
        self.install(this_ht())
        for _ in range(20):
            running = []
            for _ in range(3):
                self.sent += 1
                hook = subprocess.Popen([self.ht, "hook", "claude"], env=self.env, stdin=subprocess.PIPE, text=True)
                hook.stdin.write(json.dumps({"hook_event_name": "Stop", "n": self.sent}))
                hook.stdin.close()
                running.append(hook)
            for hook in running:
                hook.wait()
        time.sleep(3)  # their flushes
        waiting = self.root / "home/.tako/hooks/MADE-UP-1"
        self.assertEqual(len([f for f in waiting.iterdir() if f.name[0].isdigit()]), self.sent)
        self.assertFalse((waiting / "dropped").exists())

    def test_a_dead_tunnel_that_holds_the_port_never_holds_an_agent_up(self):
        """It takes the connection and says nothing. The CLI reads the hook's output to its end."""
        held = socket.create_server(("127.0.0.1", 0), backlog=20)
        self.addCleanup(held.close)
        self.install(this_ht())
        env = {**self.env, "TAKO_BRIDGE_PORT": str(held.getsockname()[1])}
        for args, most in [(["hook", "codex"], 2), (["hook", "claude"], 2), (["statusline"], 4), (["permission", "claude"], 8)]:
            began = time.monotonic()
            said = subprocess.run([self.ht, *args], env=env, input='{"hook_event_name": "PreToolUse"}', text=True, capture_output=True, timeout=30)
            self.assertLess(time.monotonic() - began, most, args)
            self.assertEqual((said.returncode, said.stdout), (0, ""), "nothing said: the CLI asks in its own window")

    def test_back_to_0_2_0_and_forward_again(self):
        old = (HERE / "fixtures/ht-0.2.0.sh").read_text()
        self.install(old)
        self.events(1)
        self.install(this_ht())
        self.events(3)  # wait on the disk, where 0.2.0 doesn't look
        time.sleep(0.5)
        self.install(old)
        self.mac.up(self)
        self.events(2)
        time.sleep(1)
        before = list(self.mac.heard)
        self.assertEqual(before[-2:], [5, 6])
        self.install(this_ht())
        self.events(1)
        subprocess.run([self.ht, "flush"], env=self.env)
        time.sleep(1)
        self.assertEqual(self.mac.heard, before + [7], "what is long over must not come after newer news")


if __name__ == "__main__":
    unittest.main()
