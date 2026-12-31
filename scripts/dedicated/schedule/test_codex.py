"""Offline tests against a scripted app-server. No Codex install, sign-in or model calls."""

import json
import os
from pathlib import Path
import sys
import tempfile
import time
import unittest
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent))
import tako_codex  # noqa: E402

SECRET = "sk-should-never-be-logged"

# Runs as `codex app-server --stdio`. It records what it receives, then follows one scenario.
FAKE = r'''
import json, os, subprocess, sys, time
from pathlib import Path
here = Path(__file__).resolve().parent
scenario = (here / "scenario").read_text()
SECRET = "sk-should-never-be-logged"
home = Path(os.environ["CODEX_HOME"])
(here / "launch").write_text(json.dumps({
    "argv": sys.argv[1:], "env": dict(os.environ), "cwd": os.getcwd(),
    "auth": os.path.realpath(home / "auth.json"), "config": (home / "config.toml").read_text()}))
print(SECRET, file=sys.stderr, flush=True)

def read():
    line = sys.stdin.readline()
    if not line:
        sys.exit(0)
    with (here / "received").open("a") as log:
        log.write(line)
    return json.loads(line)

def expect(method):
    message = read()
    assert message.get("method") == method, message
    return message

def send(**message):
    print(json.dumps(message), flush=True)

def note(method, **params):
    send(method=method, params=dict({"threadId": "T", "turnId": "U"}, **params))

def say(text, phase="final_answer", **extra):
    note("item/completed", item=dict(type="agentMessage", id="m", text=text, phase=phase), **extra)

def complete(status="completed", error=None):
    send(method="turn/completed", params={"threadId": "T", "turn": {
        "id": "U", "items": [], "status": status, "error": error}})

send(id=expect("initialize")["id"], result={})
expect("initialized")
start = expect("thread/start")
writable = start["params"]["sandbox"] == "workspace-write"
policy = ({"type": "workspaceWrite", "writableRoots": [], "networkAccess": scenario == "loose",
           "excludeSlashTmp": True, "excludeTmpdirEnvVar": True} if writable
          else {"type": "readOnly", "networkAccess": scenario == "loose"})
send(id=start["id"], result={"thread": {"id": "T"}, "cwd": start["params"]["cwd"],
                             "approvalPolicy": "never", "sandbox": policy})
turn = expect("turn/start")
if scenario == "refused":
    send(id=turn["id"], error={"code": -32600, "message": SECRET})
    read()
if scenario == "early":
    time.sleep(0.6)
send(id=turn["id"], result={"turn": {"id": "U", "items": [], "status": "inProgress"}})
send(method="turn/started", params={"threadId": "T", "turn": {
    "id": "U", "items": [], "status": "inProgress"}})

if scenario in ("steer", "early"):
    for _ in range(2):
        steer = expect("turn/steer")
        text = steer["params"]["input"][0]["text"]
        if text == "refuse me":
            send(id=steer["id"], error={"code": -32600, "message": SECRET})
        else:
            send(id=steer["id"], result={"turnId": "U"})
    say("steered")
    complete()
elif scenario == "late-reply":
    steer = expect("turn/steer")
    say("done")
    complete()
    send(id=steer["id"], result={"turnId": "U"})
elif scenario == "no-reply":
    expect("turn/steer")
    say("done")
    complete()
elif scenario == "approval":
    for number, method in enumerate(("item/commandExecution/requestApproval",
                                     "item/fileChange/requestApproval",
                                     "item/permissions/requestApproval", "future/request")):
        send(id=f"ask-{number}", method=method, params={"threadId": "T", "command": SECRET})
        read()
    say("done")
    complete()
elif scenario == "noise":
    note("item/started", item={"type": "commandExecution", "id": "c", "command": SECRET})
    note("item/started", item={"type": "commandExecution", "id": "d", "command": SECRET})
    say("thinking " + SECRET, phase="commentary")
    say("the answer")
    say("from a subagent", threadId="OTHER")
    say("afterthought", phase=None)
    complete()
elif scenario == "unlabelled":
    say("first", phase=None)
    say("last", phase=None)
    complete()
elif scenario == "empty":
    say("only narration", phase="commentary")
    complete()
elif scenario == "failed":
    complete("failed", {"message": SECRET, "codexErrorInfo": {
        "httpConnectionFailed": {"httpStatusCode": 503}}})
elif scenario == "rerouted":
    note("model/rerouted", fromModel="a", toModel="b", reason="other")
elif scenario == "garbage":
    print(SECRET, flush=True)
elif scenario == "exit":
    sys.exit(3)
elif scenario == "hang":
    child = subprocess.Popen([sys.executable, "-c", "import time; time.sleep(60)"])
    (here / "child.tmp").write_text(str(child.pid))
    (here / "child.tmp").rename(here / "child")
    expect("turn/steer")
    expect("turn/interrupt")
    time.sleep(60)
while True:
    read()
'''


def alive(pid):
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    return True


class CodexTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.home = Path(temporary.name).resolve()
        self.bin = self.home / "bin"
        self.work = self.home / "work"
        for folder in (self.bin, self.work, self.home / ".codex"):
            folder.mkdir()
        (self.home / ".codex/auth.json").write_text("{}")
        (self.home / ".codex/config.toml").write_text('[mcp_servers.personal]\ncommand = "x"\n')
        codex = self.bin / "codex"
        codex.write_text(f"#!{sys.executable}\n{FAKE}")
        codex.chmod(0o700)
        environment = mock.patch.dict(os.environ, {
            "HOME": str(self.home), "PATH": f"{self.bin}:/usr/bin:/bin",
            "OPENAI_API_KEY": SECRET, "HTTPS_PROXY": SECRET}, clear=True)
        environment.start()
        self.addCleanup(environment.stop)
        self.receipts, self.progress = [], []

    def run_agent(self, scenario, messages=(), writable=False, seconds=15, poll=None, cwd=None):
        (self.bin / "scenario").write_text(scenario)
        return tako_codex.run_agent(
            cwd or self.work, "do the work", writable, time.monotonic() + seconds,
            poll or (lambda: list(messages)),
            lambda *receipt: self.receipts.append(receipt), self.progress.append)

    def fails(self, scenario, expected, **options):
        with self.assertRaisesRegex(RuntimeError, expected) as caught:
            self.run_agent(scenario, **options)
        self.assertNotIn(SECRET, str(caught.exception))
        self.assertNotIn(SECRET, repr((self.receipts, self.progress)))
        self.assertEqual(list((self.home / ".tako-schedule").glob("codex-*")), [])

    def received(self, method=None):
        lines = (self.bin / "received").read_text().splitlines()
        messages = [json.loads(line) for line in lines]
        return [m for m in messages if method is None or m.get("method") == method]

    def states(self):
        return [receipt[:2] for receipt in self.receipts]

    def test_steers_the_active_turn_and_reports_each_message_once(self):
        # poll() keeps returning both rows, as a table of unreceipted messages would.
        answer = self.run_agent("steer", [(7, "look at tests"), (8, "refuse me")])
        self.assertEqual(answer, "steered")
        self.assertEqual(self.states(), [(7, "submitted"), (8, "rejected")])
        self.assertNotIn(SECRET, repr(self.receipts))
        steers = [message["params"] for message in self.received("turn/steer")]
        self.assertEqual([s["expectedTurnId"] for s in steers], ["U", "U"])
        self.assertEqual(steers[0]["input"], [{"type": "text", "text": "look at tests"}])

    def test_messages_sent_before_the_turn_starts_wait_for_it(self):
        self.assertEqual(self.run_agent("early", [(1, "a"), (2, "b")]), "steered")
        self.assertEqual(self.states(), [(1, "submitted"), (2, "submitted")])

    def test_steer_reply_after_the_turn_ends_still_counts(self):
        self.assertEqual(self.run_agent("late-reply", [(1, "a")]), "done")
        self.assertEqual(self.states(), [(1, "submitted")])

    def test_unconfirmed_steer_is_never_reported_as_submitted(self):
        self.assertEqual(self.run_agent("no-reply", [(1, "a")]), "done")
        self.assertEqual(self.states(), [(1, "rejected")])

    def test_launch_is_isolated_and_drops_secrets(self):
        self.run_agent("unlabelled")
        launch = json.loads((self.bin / "launch").read_text())
        self.assertEqual(launch["argv"], ["app-server", "--stdio"])
        self.assertEqual(launch["cwd"], str(self.work))
        self.assertNotIn(SECRET, json.dumps(launch["env"]))
        self.assertEqual(launch["auth"], str(self.home / ".codex/auth.json"))
        self.assertNotIn("mcp_servers", launch["config"])
        self.assertIn(f'[projects."{self.work}"]\ntrust_level = "untrusted"', launch["config"])
        self.assertEqual(list((self.home / ".tako-schedule").glob("codex-*")), [])
        self.assertTrue((self.home / ".codex/auth.json").is_file())

    def test_sandbox_matches_the_writable_flag(self):
        for writable in (False, True):
            self.run_agent("unlabelled", writable=writable)
        read_only, workspace = [m["params"] for m in self.received("turn/start")]
        self.assertEqual(read_only["sandboxPolicy"], {"type": "readOnly", "networkAccess": False})
        self.assertEqual(workspace["sandboxPolicy"]["writableRoots"], [str(self.work)])
        self.assertIs(workspace["sandboxPolicy"]["networkAccess"], False)
        self.assertEqual({read_only["approvalPolicy"], workspace["approvalPolicy"]}, {"never"})
        self.assertTrue(all(m["params"]["ephemeral"] for m in self.received("thread/start")))

    def test_looser_sandbox_than_requested_never_starts_a_turn(self):
        for writable in (False, True):
            self.fails("loose", "did not apply the requested sandbox", writable=writable)
        self.assertEqual(self.received("turn/start"), [])

    def test_approval_requests_are_declined_and_the_run_continues(self):
        self.assertEqual(self.run_agent("approval"), "done")
        replies = {m["id"]: m for m in self.received() if str(m.get("id")).startswith("ask-")}
        self.assertEqual(replies["ask-0"]["result"], {"decision": "decline"})
        self.assertEqual(replies["ask-1"]["result"], {"decision": "decline"})
        self.assertEqual(replies["ask-2"]["result"], {"permissions": {}})
        self.assertIn("error", replies["ask-3"])
        self.assertNotIn(SECRET, repr(self.progress))

    def test_progress_is_generic_and_the_labelled_answer_wins(self):
        self.assertEqual(self.run_agent("noise"), "the answer")
        self.assertEqual(self.progress, ["Codex started", "Running a command"])

    def test_last_message_is_the_answer_when_phases_are_missing(self):
        self.assertEqual(self.run_agent("unlabelled"), "last")

    def test_failures_are_reported_without_server_text(self):
        for scenario, expected in (
                ("refused", "refused turn/start"),
                ("failed", r"httpConnectionFailed, HTTP 503"),
                ("empty", "without an answer"),
                ("rerouted", "switched to another model"),
                ("garbage", "unreadable message"),
                ("exit", "stopped before finishing")):
            with self.subTest(scenario):
                self.fails(scenario, expected)

    def hang(self, expected, **options):
        self.fails("hang", expected, **options)
        self.assertEqual(self.received("turn/interrupt")[0]["params"],
                         {"threadId": "T", "turnId": "U"})
        self.assertEqual(self.states(), [(1, "rejected")])
        child = int((self.bin / "child").read_text())
        gone_by = time.monotonic() + 5
        while alive(child) and time.monotonic() < gone_by:
            time.sleep(0.02)
        self.assertFalse(alive(child), "a command outlived the run")

    def test_cancel_interrupts_then_kills_the_whole_group(self):
        def poll():
            if self.received_steer():
                raise RuntimeError("Cancelled by owner")
            return [(1, "a")]
        self.hang("Cancelled by owner", poll=poll)

    def received_steer(self):
        return (self.bin / "received").exists() and bool(self.received("turn/steer"))

    def test_timeout_interrupts_then_kills_the_whole_group(self):
        self.hang("ran out of time", messages=[(1, "a")], seconds=2)

    def test_setup_problems_start_nothing(self):
        self.fails("steer", "project directory", writable=True, cwd=self.home)
        self.fails("steer", "project directory", writable=True, cwd=self.home / ".codex")
        self.fails("steer", "does not exist", cwd=self.home / "missing")
        (self.home / ".codex/auth.json").unlink()
        self.fails("steer", "not signed in")
        self.assertFalse((self.bin / "launch").exists())


if __name__ == "__main__":
    unittest.main()
