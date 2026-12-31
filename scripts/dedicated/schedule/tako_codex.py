"""Run one unattended Codex turn over `codex app-server` stdio. Python standard library only.

Written against the codex-cli 0.180.0 schema (`codex app-server generate-json-schema`).
Server text, commands and paths never reach callbacks or errors, because callers log them.
"""

import contextlib
import json
import os
from pathlib import Path
import re
import selectors
import shutil
import signal
import subprocess
import tempfile
import time

POLL_SECONDS = 0.25
GRACE_SECONDS = 2
MAX_LINE_BYTES = 32 * 1024 * 1024
# API keys and proxy URLs can carry secrets. Codex signs in from auth.json instead.
KEEP_ENV = ("HOME", "PATH", "USER", "LOGNAME", "SHELL", "LANG", "LC_ALL", "LC_CTYPE",
            "SSL_CERT_FILE", "SSL_CERT_DIR")
ACTIVITY = {
    "commandExecution": "Running a command",
    "fileChange": "Editing files",
    "mcpToolCall": "Using a tool",
    "dynamicToolCall": "Using a tool",
    "contextCompaction": "Compacting context",
}
DECLINE = {
    "item/commandExecution/requestApproval": {"decision": "decline"},
    "item/fileChange/requestApproval": {"decision": "decline"},
    "item/permissions/requestApproval": {"permissions": {}},
    "item/tool/requestUserInput": {"answers": {}},
    "mcpServer/elicitation/request": {"action": "decline"},
    "applyPatchApproval": {"decision": "abort"},
    "execCommandApproval": {"decision": "abort"},
}
CONFIG = """\
web_search = "disabled"
cli_auth_credentials_store = "file"
notify = []

[agents]
enabled = false

[shell_environment_policy]
inherit = "core"

[sandbox_workspace_write]
network_access = false
exclude_slash_tmp = true
exclude_tmpdir_env_var = true
writable_roots = []

[features]
apps = false
browser_use = false
browser_use_external = false
computer_use = false
hooks = false
image_generation = false
memories = false
plugins = false
"""


def _sandbox(cwd, writable):
    if not writable:
        return {"type": "readOnly", "networkAccess": False}
    return {"type": "workspaceWrite", "writableRoots": [str(cwd)], "networkAccess": False,
            "excludeSlashTmp": True, "excludeTmpdirEnvVar": True}


def _confined(result, cwd, writable):
    """Whether Codex applied our limits. Managed host config can override a request."""
    policy = result.get("sandbox") or {}
    if (result.get("approvalPolicy") != "never" or result.get("cwd") != str(cwd)
            or policy.get("networkAccess", False) is not False):
        return False
    if policy.get("type") == "readOnly":
        return not writable
    return (writable and policy.get("type") == "workspaceWrite"
            and set(policy.get("writableRoots") or []) <= {str(cwd)}
            and policy.get("excludeSlashTmp") is True
            and policy.get("excludeTmpdirEnvVar") is True)


def _check_cwd(cwd, writable, home, codex_home, state):
    if not cwd.is_dir():
        raise RuntimeError("The Codex working directory does not exist")
    if not writable:
        return
    exposes = any(path.is_relative_to(cwd) for path in (home, codex_home, state))
    if exposes or cwd.is_relative_to(codex_home) or cwd.is_relative_to(state):
        raise RuntimeError("Writable Codex runs need a project directory, not your home "
                           "or its settings")


@contextlib.contextmanager
def _private_home(cwd, writable, record_only=False):
    """A throwaway CODEX_HOME, so personal MCP servers, hooks and exec rules cannot run.

    Those run outside the sandbox. Only the sign-in is shared, by link, so that Codex's
    token refresh updates the real file instead of invalidating it.
    """
    home = Path.home().resolve()
    codex_home = Path(os.environ.get("CODEX_HOME") or home / ".codex").resolve()
    state = home / ".tako-schedule"
    _check_cwd(cwd, writable, home, codex_home, state)
    auth = codex_home / "auth.json"
    if not auth.is_file():
        raise RuntimeError("Codex is not signed in on this account. Run `codex login` first.")
    # Codex declines to install its sandbox helpers when CODEX_HOME is under /tmp.
    state.mkdir(mode=0o700, exist_ok=True)
    private = Path(tempfile.mkdtemp(prefix="codex-", dir=state))
    try:
        (private / "auth.json").symlink_to(auth.resolve())
        # An explicit entry also stops Codex from trusting the project's own .codex config.
        untrusted = "".join(
            f'\n[projects.{json.dumps(str(path), ensure_ascii=False)}]\n'
            'trust_level = "untrusted"\n' for path in (cwd, *cwd.parents))
        limits = ("\nshell_tool = false\nunified_exec = false\nshell_snapshot = false\n"
                  "view_image = false\ngoals = false\n") if record_only else ""
        (private / "config.toml").write_text(CONFIG + limits + untrusted, encoding="utf-8")
        yield private
    finally:
        shutil.rmtree(private, ignore_errors=True)


class _Server:
    """Newline-delimited JSON over non-blocking pipes, in a process group we own."""

    def __init__(self, cwd, codex_home):
        env = {key: os.environ[key] for key in KEEP_ENV if key in os.environ}
        env["CODEX_HOME"] = str(codex_home)
        executable = shutil.which("codex", path=env.get("PATH"))
        if not executable:
            raise RuntimeError("Codex is not installed on this account")
        try:
            self.process = subprocess.Popen(
                [executable, "app-server", "--stdio"], cwd=cwd, env=env, bufsize=0,
                stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                start_new_session=True)
        except OSError:
            raise RuntimeError("Codex could not be started") from None
        self.closed = False
        self.last_id = 0
        self.outgoing = bytearray()
        self.incoming = bytearray()
        for pipe in (self.process.stdin, self.process.stdout):
            os.set_blocking(pipe.fileno(), False)

    def send(self, message):
        self.outgoing += json.dumps(message).encode() + b"\n"

    def request(self, method, params):
        self.last_id += 1
        self.send({"id": self.last_id, "method": method, "params": params})
        return self.last_id

    def _write(self):
        try:
            del self.outgoing[:os.write(self.process.stdin.fileno(), self.outgoing[:65536])]
        except BlockingIOError:
            pass
        except BrokenPipeError:
            self.outgoing.clear()
            self.closed = True

    def _read(self):
        try:
            data = os.read(self.process.stdout.fileno(), 65536)
        except BlockingIOError:
            return []
        if not data:
            self.closed = True
            return []
        self.incoming += data
        if b"\n" not in data:
            if len(self.incoming) > MAX_LINE_BYTES:
                raise RuntimeError("Codex sent an oversized message")
            return []
        *lines, rest = self.incoming.split(b"\n")
        self.incoming = bytearray(rest)
        try:
            messages = [json.loads(line) for line in lines if line.strip()]
        except ValueError:
            raise RuntimeError("Codex sent an unreadable message") from None
        if any(not isinstance(message, dict) for message in messages):
            raise RuntimeError("Codex sent an unreadable message")
        return messages

    def exchange(self, timeout):
        """Send what is queued and return the messages that arrived within the timeout."""
        with selectors.DefaultSelector() as selector:
            selector.register(self.process.stdout, selectors.EVENT_READ)
            if self.outgoing:
                selector.register(self.process.stdin, selectors.EVENT_WRITE)
            ready = {key.fileobj for key, _ in selector.select(max(0, timeout))}
        if self.process.stdin in ready:
            self._write()
        return self._read() if self.process.stdout in ready else []

    def _drain(self, until):
        give_up = time.monotonic() + GRACE_SECONDS
        with contextlib.suppress(RuntimeError):
            while not self.closed and time.monotonic() < give_up:
                if any(until(message) for message in self.exchange(0.05)):
                    return

    def stop(self, interrupt=None):
        """Let Codex stop its own commands first, then kill whatever is left of the group."""
        try:
            if interrupt and not self.closed:
                self.request("turn/interrupt", interrupt)
                self._drain(lambda message: message.get("method") == "turn/completed")
            self.process.stdin.close()
            self.outgoing.clear()
            self._drain(lambda message: False)
        finally:
            # The leader is still unreaped here, so its group ID cannot have been reused.
            # macOS reports EPERM when only that zombie remains.
            with contextlib.suppress(ProcessLookupError, PermissionError):
                os.killpg(self.process.pid, signal.SIGKILL)
            self.process.wait()
            self.process.stdout.close()


def _failure(error):
    """Only Codex's error category. Its message can quote keys, URLs or prompts."""
    info = (error or {}).get("codexErrorInfo")
    status = None
    if isinstance(info, dict) and info:
        info, detail = next(iter(info.items()))
        status = detail.get("httpStatusCode") if isinstance(detail, dict) else None
    if not isinstance(info, str) or not re.fullmatch(r"[A-Za-z]{1,40}", info):
        info = "no category given"
    return f"{info}, HTTP {status}" if type(status) is int else info


class _Run:
    def __init__(self, server, cwd, prompt, writable, receipt, emit, record_only=False):
        self.server, self.cwd, self.prompt, self.writable = server, cwd, prompt, writable
        self.record_only = record_only
        self.receipt, self.emit = receipt, emit
        self.thread = self.turn = None
        self.active = self.done = False
        self.answer = self.final_answer = None
        self.last_progress = None
        self.seen = set()
        self.queued = []       # (message ID, text) waiting for the turn to accept input
        self.unconfirmed = {}  # request ID -> message ID
        self.calls = {}        # request ID -> handler for its result

    def call(self, method, params, handler):
        self.calls[self.server.request(method, params)] = (method, handler)

    def start(self):
        self.call("initialize", {"clientInfo": {"name": "tako_schedule", "title": "Tako",
                                                "version": "1"}}, self.initialized)

    def initialized(self, _):
        self.server.send({"method": "initialized"})
        self.call("thread/start", {
            "cwd": str(self.cwd), "ephemeral": True, "approvalPolicy": "never",
            "approvalsReviewer": "user",
            "sandbox": "workspace-write" if self.writable else "read-only",
        }, self.thread_started)

    def thread_started(self, result):
        if not _confined(result, self.cwd, self.writable):
            raise RuntimeError("Codex did not apply the requested sandbox, so nothing was run")
        self.thread = result["thread"]["id"]
        self.call("turn/start", {
            "threadId": self.thread, "input": [{"type": "text", "text": self.prompt}],
            "cwd": str(self.cwd), "approvalPolicy": "never", "approvalsReviewer": "user",
            "sandboxPolicy": _sandbox(self.cwd, self.writable),
        }, self.turn_accepted)

    def turn_accepted(self, result):
        self.turn = self.turn or result["turn"]["id"]

    def progress(self, text):
        if text != self.last_progress:
            self.last_progress = text
            self.emit(text)

    def accept(self, messages):
        for message_id, text in messages:
            if message_id not in self.seen:
                self.seen.add(message_id)
                self.queued.append((message_id, text))

    def steer(self):
        while self.active and self.queued:
            message_id, text = self.queued.pop(0)
            request = self.server.request("turn/steer", {
                "threadId": self.thread, "expectedTurnId": self.turn,
                "clientUserMessageId": f"tako-{message_id}",
                "input": [{"type": "text", "text": text}],
            })
            self.unconfirmed[request] = message_id

    def handle(self, message):
        if "method" in message:
            if "id" in message:
                self.refuse(message)
            else:
                self.notified(message["method"], message.get("params") or {})
        elif message.get("id") in self.unconfirmed:
            message_id = self.unconfirmed.pop(message["id"])
            if (message.get("result") or {}).get("turnId") == self.turn:
                self.receipt(message_id, "submitted", "Codex accepted this for the current turn")
            else:
                self.receipt(message_id, "rejected", "Codex did not accept this message")
        elif message.get("id") in self.calls:
            method, handler = self.calls.pop(message["id"])
            if "result" not in message:
                raise RuntimeError(f"Codex refused {method}")
            handler(message["result"])

    def refuse(self, message):
        reply = {"id": message["id"]}
        if message["method"] in DECLINE:
            reply["result"] = DECLINE[message["method"]]
        else:
            reply["error"] = {"code": -32601, "message": "Not available in unattended runs"}
        self.server.send(reply)
        self.progress("Declined a request that needs a person")

    def notified(self, method, params):
        # Other threads can share this connection. Only ours counts.
        if self.thread is None or params.get("threadId") != self.thread:
            return
        turn = params.get("turn") or {}
        if method == "turn/started" and self.turn in (None, turn.get("id")):
            self.turn, self.active = turn["id"], True
            self.progress("Codex started")
            return
        if self.turn is None or params.get("turnId", turn.get("id")) != self.turn:
            return
        item = params.get("item") or {}
        if (self.record_only and method in ("item/started", "item/completed")
                and item.get("type") in ("commandExecution", "fileChange", "mcpToolCall", "dynamicToolCall",
                                         "webSearch", "imageView", "imageGeneration", "collabAgentToolCall")):
            raise RuntimeError("The discussion attempted to use a tool")
        if method == "item/started" and item.get("type") in ACTIVITY:
            self.progress(ACTIVITY[item["type"]])
        elif method == "item/completed" and item.get("type") == "agentMessage":
            self.answered(item)
        elif method == "error" and params.get("willRetry"):
            self.progress("Codex is retrying its connection")
        elif method == "model/rerouted":
            raise RuntimeError("Codex switched to another model, so the run was stopped")
        elif method == "turn/completed":
            self.completed(turn)

    def answered(self, item):
        # Providers may omit the phase, so unlabelled text is the second choice.
        if item.get("phase") == "final_answer":
            self.final_answer = item["text"]
        elif item.get("phase") is None:
            self.answer = item["text"]

    def completed(self, turn):
        self.active, self.done = False, True
        if turn.get("status") == "failed":
            raise RuntimeError(f"Codex could not finish ({_failure(turn.get('error'))})")
        if turn.get("status") != "completed":
            raise RuntimeError("Codex was interrupted before finishing")

    def close(self):
        """Every message we took gets exactly one receipt, however the run ended."""
        waiting = [message_id for message_id, _ in self.queued]
        unknown = list(self.unconfirmed.values())
        self.queued, self.unconfirmed = [], {}
        for message_id in waiting:
            self.receipt(message_id, "rejected", "The run ended before this could be sent")
        for message_id in unknown:
            self.receipt(message_id, "rejected", "The run ended before Codex confirmed this")


def _drive(run, deadline, poll):
    run.start()
    next_poll = 0
    settle_by = None
    while True:
        now = time.monotonic()
        if now >= deadline:
            raise RuntimeError("Codex ran out of time")
        if run.done:
            # An accepted steer's reply can trail the end of the turn.
            settle_by = settle_by or now + 1
            if not run.unconfirmed or now >= settle_by:
                break
        elif now >= next_poll:
            run.accept(poll())
            next_poll = time.monotonic() + POLL_SECONDS
        run.steer()
        try:
            for message in run.server.exchange(min(0.1, deadline - now)):
                run.handle(message)
        except (KeyError, TypeError, AttributeError) as error:
            raise RuntimeError("Codex sent a message this version does not understand") from error
        if run.server.closed:
            if run.done:
                break
            raise RuntimeError("Codex stopped before finishing")
    answer = run.answer if run.final_answer is None else run.final_answer
    if not answer or not answer.strip():
        raise RuntimeError("Codex finished without an answer")
    return answer


def run_agent(cwd, prompt, writable, deadline, poll, receipt, emit, *, record_only=False):
    """Run one new Codex thread and return its final answer, or raise RuntimeError.

    deadline is an absolute time.monotonic() value. poll() returns new (message ID, text)
    pairs and raises RuntimeError to cancel. receipt(message ID, state, detail) reports
    'submitted' or 'rejected' once per message. emit(text) gets short activity lines.
    """
    cwd = Path(cwd).resolve()
    if record_only and writable:
        raise ValueError("Run discussions are read-only")
    with _private_home(cwd, writable, record_only) as codex_home:
        server = _Server(cwd, codex_home)
        run = _Run(server, cwd, prompt, writable, receipt, emit, record_only)
        try:
            return _drive(run, deadline, poll)
        finally:
            try:
                server.stop({"threadId": run.thread, "turnId": run.turn}
                            if run.turn and not run.done else None)
            finally:
                run.close()
