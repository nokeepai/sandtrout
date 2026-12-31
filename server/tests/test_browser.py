"""The agents' browser, with a stand-in for the bridge on the owner's Mac."""

import gzip
import http.server
import json
import subprocess
import sys
import threading
import time
import unittest

from harness import SERVER, BrainCase, clean_env

SECRET = "tok-VERY-SECRET-1"
TOOLS = [{"name": "click", "description": "Click", "inputSchema": {"type": "object"}}, {"name": "take_snapshot", "description": "Look", "inputSchema": {"type": "object"}}]


class Bridge:
    """What the Mac answers. `behave` is told how often it was asked and says what to do."""

    def __init__(self, behave=lambda count: "answer"):
        self.asked, bridge = [], self

        class Handler(http.server.BaseHTTPRequestHandler):
            def do_POST(self):
                body = self.rfile.read(int(self.headers["Content-Length"]))
                bridge.asked.append((self.path, self.headers["X-HT-Session"], self.headers["Authorization"], json.loads(body)))
                how = behave(len(bridge.asked))
                if how == "break":
                    self.connection.close()
                    return
                if how == "hang":
                    time.sleep(20)
                    return
                if isinstance(how, int):
                    self.send_response(how)
                    self.send_header("Content-Length", "0")
                    self.end_headers()
                    return
                said = {"jsonrpc": "2.0", "id": bridge.asked[-1][3]["id"], "result": {"content": [{"type": "text", "text": "clicked " + "x" * 5000}]}}
                small = gzip.compress(json.dumps(said).encode())
                self.send_response(200)
                self.send_header("Content-Encoding", "gzip")
                self.send_header("Content-Length", str(len(small)))
                self.end_headers()
                self.wfile.write(small)

            def log_message(self, *_):
                pass
        self.server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.server.daemon_threads = True
        self.port = self.server.server_address[1]
        threading.Thread(target=self.server.serve_forever, daemon=True).start()

    def close(self):
        self.server.shutdown()
        self.server.server_close()


class Side:
    """The program as an agent's CLI starts it."""

    def __init__(self, case, agent):
        env = {**clean_env(), "TAKO_BRAIN_HOME": str(case.home), "TAKO_BRAIN_AGENT": agent["id"], "TAKO_BRAIN_TOKEN": case.agent_token(agent["id"]),
               "http_proxy": "http://127.0.0.1:9", "HTTP_PROXY": "http://127.0.0.1:9"}
        self.program = subprocess.Popen([sys.executable, "-I", "-S", str(SERVER / "trout_server/browserside.py")], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True, env=env)
        case.addCleanup(self.program.communicate)
        self.number = 0

    def send(self, method, **params):
        self.number += 1
        self.write({"id": self.number, "method": method, "params": params})
        return self.number

    def write(self, message):
        self.program.stdin.write(json.dumps({"jsonrpc": "2.0", **message}) + "\n")
        self.program.stdin.flush()

    def read(self):
        return json.loads(self.program.stdout.readline())

    def ask(self, method, **params):
        self.send(method, **params)
        return self.read()["result"]

    def click(self):
        result = self.ask("tools/call", name="click", arguments={"uid": "1"})
        return result["content"][0]["text"], result.get("isError", False)


class BrowserTests(BrainCase):
    def setUp(self):
        super().setUp()
        self.main = self.window()
        self.agent = self.start(self.main, "api")

    def agent_token(self, agent_id):
        import hashlib
        import hmac
        generation = self.record(self.main, "agent", agent_id)["generation"]
        return hmac.new((self.home / "secret").read_bytes(), f"agent:{agent_id}:{generation}".encode(), hashlib.sha256).hexdigest()

    def bridge(self, *args):
        bridge = Bridge(*args)
        self.addCleanup(bridge.close)
        return bridge

    def offer(self, tunnel, window=None, agent=None, token=SECRET, **more):
        return (window or self.main).ask("browser.offer", **{"state": "on", "port": tunnel, "agents": [{"agent": agent or self.agent["id"], "session": "UUID-1", "token": token}],
                                                             "tools": TOOLS, "read_only": ["take_snapshot"], "instructions": "Use it.", **more})

    def test_a_call_goes_to_the_mac_and_its_answer_comes_back(self):
        bridge = self.bridge()
        self.assertEqual(self.offer(bridge.port)["result"], {"agents": 1})
        text, is_error = Side(self, self.agent).click()
        self.assertTrue(text.startswith("clicked xxx") and not is_error)
        path, session, token, message = bridge.asked[0]
        self.assertEqual((path, session, token, message["params"]["name"]), ("/browser", "UUID-1", f"Bearer {SECRET}", "click"))

    def test_without_the_mac_the_tools_stay_and_a_call_says_why(self):
        self.offer(self.bridge().port)
        side = Side(self, self.agent)
        self.main.close()
        self.assertEqual(side.ask("initialize", protocolVersion="2025-06-18")["instructions"], "Use it.")
        self.assertEqual([t["name"] for t in side.ask("tools/list")["tools"]], ["click", "take_snapshot"])
        started = time.monotonic()
        text, is_error = side.click()
        self.assertTrue(is_error and "isn't connected there now" in text, text)
        self.assertLess(time.monotonic() - started, 3)

    def test_an_offer_goes_with_its_window_and_an_older_ones_counts_again(self):
        first, second = self.bridge(), self.bridge()
        other = self.window()
        self.offer(first.port)
        self.offer(second.port, other)
        side = Side(self, self.agent)
        side.click()
        self.assertEqual((len(first.asked), len(second.asked)), (0, 1))
        # Off in one window doesn't take away what another gives.
        self.assertEqual(self.main.ask("browser.offer", state="off")["result"], {"agents": 0})
        side.click()
        self.assertEqual(len(second.asked), 2)
        other.close()
        self.until(lambda: "switched" in side.click()[0])
        self.offer(first.port)
        side.click()
        self.assertEqual(len(first.asked), 1)

    def test_a_new_offer_does_not_move_an_agent_to_another_mac(self):
        # Every window offers again when any agent starts, in no fixed order.
        older, newer = self.bridge(), self.bridge()
        other = self.window()
        self.offer(newer.port, other)
        self.offer(older.port)
        side = Side(self, self.agent)
        side.click()
        self.offer(newer.port, other)
        self.offer(older.port)
        side.click()
        self.assertEqual((len(older.asked), len(newer.asked)), (0, 2))

    def test_a_new_agent_waits_a_moment_for_its_pass(self):
        bridge = self.bridge()
        self.offer(bridge.port, agent="someone-else")
        side = Side(self, self.agent)
        side.send("tools/call", name="click", arguments={})
        time.sleep(1)
        self.offer(bridge.port)
        self.assertNotIn("isError", side.read()["result"])

    def test_a_refused_pass_is_asked_for_once_more(self):
        bridge = self.bridge(lambda count: 401 if count == 1 else "answer")
        self.offer(bridge.port)
        self.assertFalse(Side(self, self.agent).click()[1])
        self.assertEqual(len(bridge.asked), 2)
        always = self.bridge(lambda count: 403)
        self.offer(always.port)
        self.assertIn("can't be reached there now", Side(self, self.agent).click()[0])
        self.assertEqual(len(always.asked), 2)
        closed = Bridge()
        closed.close()
        self.offer(closed.port)
        self.assertIn("can't be reached there now", Side(self, self.agent).click()[0])

    def test_what_may_have_happened_is_never_sent_again(self):
        bridge = self.bridge(lambda count: "break")
        self.offer(bridge.port)
        text, is_error = Side(self, self.agent).click()
        self.assertTrue(is_error and "may or may not have happened" in text, text)
        time.sleep(1)
        self.assertEqual(len(bridge.asked), 1)
        broken = self.bridge(lambda count: 500)
        self.offer(broken.port)
        text = Side(self, self.agent).click()[0]
        self.assertTrue("error (500)" in text and "may or may not have happened" in text, text)
        self.assertEqual(len(broken.asked), 1)

    def test_a_call_that_was_given_up_ends_and_others_go_on(self):
        bridge = self.bridge(lambda count: "hang" if count == 1 else "answer")
        self.offer(bridge.port)
        side = Side(self, self.agent)
        number = side.send("tools/call", name="click", arguments={})
        self.until(lambda: bridge.asked)
        self.assertFalse(side.click()[1])
        side.write({"method": "notifications/cancelled", "params": {"requestId": number}})
        self.assertEqual(side.read()["id"], number)

    def test_the_switch_on_the_mac_and_a_dead_service_have_their_own_words(self):
        self.offer(self.bridge(lambda count: 404).port)
        side = Side(self, self.agent)
        self.assertIn("switched the makers' browser off", side.click()[0])
        self.stop_service()
        self.assertIn("server brain can't be reached", side.click()[0])

    def test_an_agent_hears_of_new_tools(self):
        side = Side(self, self.agent)
        self.assertEqual(side.ask("tools/list")["tools"], [])
        side.write({"method": "notifications/initialized"})
        self.offer(self.bridge().port)
        self.assertEqual(side.read()["method"], "notifications/tools/list_changed")
        self.assertEqual(len(side.ask("tools/list")["tools"]), 2)

    def test_the_pass_is_in_no_file_event_or_log(self):
        self.offer(self.bridge().port)
        Side(self, self.agent).click()
        self.assertNotIn(SECRET, json.dumps(self.main.ask("snapshot")))
        self.assertIn("error", self.offer(1, token="line\nbreak " + SECRET))
        self.stop_service()
        for file in self.root.rglob("*"):
            if file.is_file():
                self.assertNotIn(SECRET.encode(), file.read_bytes(), file)

    def test_a_bad_offer_is_refused_and_the_good_one_stays(self):
        bridge = self.bridge()
        self.offer(bridge.port)
        for bad in ({"port": 0}, {"port": True}, {"agents": "all"}, {"agents": [{"agent": "x"}]}, {"tools": [{"name": "a b"}]}, {"read_only": ["x;y"]}, {"state": "maybe"}):
            self.assertEqual(self.offer(bridge.port, **bad)["error"]["code"], "bad_request", bad)
        self.assertFalse(Side(self, self.agent).click()[1])
        half = self.main.send("browser.offer", state="off", tools=[{"name": "click", "description": "\ud800"}])
        self.assertIn("result", next(m for m in iter(self.main.next, None) if m.get("id") == half))

    def test_all_three_programs_get_it_and_only_looking_needs_no_yes(self):
        from trout_server import adapters
        base = {"id": "i", "label": "x", "cwd": "/w", "conversation": "c", "can_resume": False, "model": None, "effort": None, "mode": None, "args": []}
        folder = self.root / "made"
        folder.mkdir()
        lines = {kind: " ".join(adapters.command_line({**base, "kind": kind}, folder, {}, False, ["take_snapshot"])) for kind in adapters.KINDS}
        claude = json.loads((folder / "claude-settings.json").read_text())["permissions"]["allow"]
        self.assertTrue("mcp__browser__take_snapshot" in claude and "mcp__browser__click" not in claude)
        self.assertIn("browserside.py", (folder / "claude-mcp.json").read_text())
        self.assertIn('mcp_servers.browser.tools.take_snapshot.approval_mode="approve"', lines["codex"])
        self.assertIn("mcp(tako-brain_browser/take_snapshot)", lines["agy"])  # rebrand:keep: its name stays
        self.assertFalse(any("click" in line for line in lines.values()))


if __name__ == "__main__":
    unittest.main()
