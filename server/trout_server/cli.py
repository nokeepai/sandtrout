"""trout-server: the service, and a small window on it for the terminal."""

import argparse
import json
import os
import shutil
import socket
import sqlite3
import sys
import time
import uuid
from collections.abc import Callable
from pathlib import Path
from typing import Any

from . import PROTOCOL, VERSION, legacy_names, names, setup, transfer
from .brain import age
from .paths import Paths, default_home

Record = dict[str, Any]


class Gone(SystemExit):
    """The brain can't be reached now. It may be restarting."""


class Window:
    """One connection to the brain, for one command at a time."""

    def __init__(self, paths: Paths, token: str | None = None) -> None:
        self._socket = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        try:
            self._socket.connect(str(paths.client_socket))
            token = token or paths.client_token.read_text().strip()
        except OSError:
            raise Gone(f"{names.spoken()}: the service isn't running. Start it with: systemctl --user start {names.PROGRAM}") from None
        self._reader = self._socket.makefile("r", encoding="utf-8")
        self.hello = self.ask("hello", protocol=PROTOCOL, token=token)

    def ask(self, method: str, **params: object) -> Record:
        try:
            self._socket.sendall(json.dumps({"id": 1, "method": method, "params": params}).encode() + b"\n")
            reply = self.next()
        except ConnectionError:
            reply = None
        if reply is None:
            raise Gone(f"{names.spoken()}: the brain went away")
        if "error" in reply:
            raise SystemExit(f"{names.spoken()}: {reply['error']['message']} ({reply['error']['code']})")
        return reply["result"]

    def do(self, method: str, **params: object) -> Record:
        return self.ask(method, request_id=str(uuid.uuid4()), **{k: v for k, v in params.items() if v is not None})

    def next(self) -> Record | None:
        line = self._reader.readline()
        return json.loads(line) if line else None


# Showing things

def _agent_line(agent: Record, groups: list[Record]) -> str:
    group = next((g for g in groups if agent["id"] in g["members"]), None)
    where = f"  #{group['name']}{' (lead)' if group['lead'] == agent['id'] else ''}" if group else ""
    why = agent["unknown_reason"] or agent["reason"] or agent["last_error"] or agent["activity"] or ""
    state = agent["state"] + (" quiet" if agent["quiet"] else "")
    return f"@{agent['label']:<18} {agent['kind']:<7} {state:<14} for {age(agent['state_since']):<4} heard {age(agent['last_heard']):<6}{where}  {why[:90]}"


def _approval_line(approval: Record) -> str:
    left = f", {max(0, int(approval['expires_at'] - time.time()))}s left" if approval["expires_at"] else ""
    return f"{approval['id']}  @{approval['agent_label']} asks: {approval['summary']}  ({age(approval['created_at'])} ago{left})"


def _message_line(message: Record) -> str:
    why = f" ({message['reason']})" if message["reason"] else ""
    return f"{message['id']}  {message['sender']['label']} → @{message['target_label']}  {message['state']}{why}  {message['text'][:70]!r}"


def show_status(window: Window, args: argparse.Namespace) -> None:
    state = window.ask("snapshot")
    if args.json:
        return print(json.dumps(state, indent=1, ensure_ascii=False))
    # One that never got going would otherwise be missing without a word.
    live = [a for a in state["agents"] if args.all or a["state"] != "exited" or a["last_error"] and not a["last_heard"]]
    print(f"brain {window.hello['server_version']}, event {state['seq']}")
    for agent in sorted(live, key=lambda a: a["created_at"]):
        print(_agent_line(agent, state["groups"]))
    for approval in state["approvals"]:
        if approval["state"] == "pending":
            print(_approval_line(approval))
    open_messages = [m for m in state["messages"] if m["state"] in ("queued", "sending", "uncertain") or args.all]
    for message in sorted(open_messages, key=lambda m: m["number"]):
        print(_message_line(message))


def _event_line(event: Record) -> str:
    kind, data = event["type"].split(".")[0], event["data"]
    lines: dict[str, Callable[[Record], str]] = {"message": _message_line, "agent": lambda a: _agent_line(a, [])}
    if event["type"].endswith(".removed") or event["type"] == "agent.keys":
        text = json.dumps(data, ensure_ascii=False)
    elif kind == "approval":
        by = f" by {data['answered_by']['label']}" if data["answered_by"] else ""
        text = f"{data['id']}  @{data['agent_label']}  {data['state']}{by}  {data['summary']}"
    elif kind == "group":
        text = f"#{data['name']}  {len(data['members'])} members, lead {'yes' if data['lead'] else 'none'}  {data.get('why') or ''}"
    else:
        text = lines[kind](data) if kind in lines else json.dumps(data, ensure_ascii=False)
    return f"{event['seq']:>6}  {event['type']:<17} {text}"


def watch(window: Window, args: argparse.Namespace) -> None:
    """Follows the log. With --state it goes on from where that file says it stopped."""
    saved = json.loads(args.state.read_text()) if args.state and args.state.exists() else None
    if saved is None:
        now = window.ask("snapshot")
        saved = {"epoch": now["epoch"], "seq": now["seq"] if args.since is None else args.since}
    window.ask("subscribe", epoch=saved["epoch"], after=saved["seq"])
    while (message := window.next()) is not None:
        event = message["event"]
        print(json.dumps(event, ensure_ascii=False) if args.json else _event_line(event), flush=True)
        saved["seq"] = event["seq"]
        if args.state:
            fresh = args.state.with_suffix(".new")
            fresh.write_text(json.dumps(saved))
            fresh.replace(args.state)
    raise SystemExit(f"{names.spoken()}: the brain went away")


def connect(paths: Paths) -> None:
    """Joins stdin and stdout to the brain: how a window reaches it over SSH. It adds no token; the window
    sends its own."""
    import threading
    link = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    try:
        link.connect(str(paths.client_socket))
    except OSError:
        raise SystemExit(f"{names.spoken()}: the service isn't running") from None

    def inwards() -> None:
        while data := os.read(0, 65_536):
            link.sendall(data)
        link.shutdown(socket.SHUT_WR)
    threading.Thread(target=inwards, daemon=True).start()
    while data := link.recv(65_536):
        view = memoryview(data)
        while view:
            view = view[os.write(1, view):]


def run_once(paths: Paths, args: argparse.Namespace) -> int:
    """One agent with one brief, to its end. The scheduler runs this. It goes on waiting while the brain restarts."""
    request, brief, until = str(uuid.uuid4()), sys.stdin.read(), time.monotonic() + 60
    while True:
        began = time.monotonic()
        try:
            outcome = Window(paths).ask("agent.run", request_id=request, kind=args.kind, label=args.label, cwd=os.getcwd(), task=brief)
            print(outcome["text"])
            return 0 if outcome["worked"] else 1
        except Gone:
            if time.monotonic() - began > 5:  # it was there until just now
                until = time.monotonic() + 60
            if time.monotonic() > until:
                raise
            time.sleep(1)


def _set_aside(paths: Paths) -> None:
    from .store import copy_database
    name = time.strftime("%Y%m%d-%H%M%S")
    try:
        copy_database(paths.database, paths.backups / f"{name}-replaced.db")
    except (ValueError, sqlite3.Error):
        # Damaged, which may be why a copy is being restored. Kept as it is, in case something can be saved.
        for extra in ("", "-wal"):
            if Path(str(paths.database) + extra).exists():
                shutil.copy2(str(paths.database) + extra, paths.backups / f"{name}-damaged.sqlite{extra}")


def restore(paths: Paths, copy: Path) -> None:
    """Puts a backup in place of the database, while the service is stopped."""
    from .service import _only_one
    from .store import copy_database, new_epoch
    _only_one(paths)
    # The present database stays in place until the new one is known to be good.
    ready = paths.home / "restoring.db"
    try:
        copy_database(copy, ready)
        new_epoch(ready)
        if paths.database.exists():
            _set_aside(paths)
    except (OSError, ValueError, sqlite3.Error) as error:
        ready.unlink(missing_ok=True)
        raise SystemExit(f"{names.spoken()}: nothing was changed: {error}") from None
    for extra in ("-wal", "-shm"):
        Path(str(paths.database) + extra).unlink(missing_ok=True)
    os.replace(ready, paths.database)
    print("Restored. Every window will take a new snapshot.")


# Commands

def _start(window: Window, args: argparse.Namespace) -> None:
    agent = window.do("agent.start", kind=args.kind, label=args.label, cwd=str(Path(args.cwd).resolve()), task=args.task, model=args.model,
                      effort=args.effort, mode=args.mode, args=args.arg, keep=args.keep or None, group=args.group,
                      organizer=args.organizer or None, worktree=args.worktree or None)["agent"]
    print(f"@{agent['label']} is starting ({agent['id']}). To watch it: tmux -L {legacy_names.TMUX_SOCKET} attach -t ={agent['tmux']}")


def _close(window: Window, args: argparse.Namespace) -> None:
    agent = window.ask("agent.read", agent=args.agent)["agent"]
    closed = window.do("agent.close", agent=agent["id"])
    kept = f" Its worktree stays in {agent['worktree']}: {closed['kept_because']}." if closed["kept_because"] else ""
    print(f"@{agent['label']} is closed.{kept}")


def _send(window: Window, args: argparse.Namespace) -> None:
    sent = window.do("message.send", to=args.to, text=args.text, when="now" if args.now else "idle")
    print(_message_line(sent["message"]) if "message" in sent else f"sent as {', '.join(sent['messages'])}")


def _read(window: Window, args: argparse.Namespace) -> None:
    seen = window.ask("agent.read", agent=args.agent, lines=args.lines)
    print(_agent_line(seen["agent"], []), "\n\nLast closing message:\n", seen["agent"]["last_reply"] or "(none)", "\n\nScreen:\n", seen["screen"], sep="")


def _answer(window: Window, args: argparse.Namespace) -> None:
    settled = window.do("approval.answer", approval=args.approval, decision=args.decision, reason=args.reason)["approval"]
    print(f"{settled['id']} is {settled['state']}")


def _group(window: Window, args: argparse.Namespace) -> None:
    fields = {"create": {"name": args.group, "members": args.agents, "lead": args.lead, "helpers_max": args.helpers},
              "lead": {"group": args.group, "lead": args.lead}, "delete": {"group": args.group},
              "pause": {"group": args.group}, "unpause": {"group": args.group}}
    if args.what in ("add", "remove"):
        for agent in args.agents:
            window.do(f"group.{args.what}", group=args.group, agent=agent)
        return
    before = window.ask("snapshot")["groups"] if args.what == "create" else []
    result = window.do("group.set_lead" if args.what == "lead" else f"group.{args.what}", **fields[args.what])
    print(f"#{result['group']['name']}" if "group" in result else "done")
    for group in before:
        if set(group["members"]) & set(result["group"]["members"]):
            command = f"{names.spoken()} group add"  # rebrand:keep: a command
            print(f"They left #{group['name']}{', which has no lead now' if group['lead'] in result['group']['members'] else ''}. To add to a ring that is there: {command}")


def _client(window: Window, args: argparse.Namespace) -> None:
    if args.what == "add":
        added = window.ask("client.add", name=args.name or "")
        print(f"Token for {added['name']}. It is shown once:\n{added['token']}")
    elif args.what == "remove":
        window.ask("client.remove", name=args.name or "")
    else:
        for client in window.ask("client.list")["clients"]:
            print(f"{client['name']:<20} last seen {age(client['last_seen'])} ago")


def _given(text: str) -> object:
    try:
        return json.loads(text)
    except ValueError as error:
        raise SystemExit(f"{names.spoken()}: that isn't JSON: {error}") from None


def _organizer(window: Window, args: argparse.Namespace) -> None:
    print(window.do("organizer.tool", name=args.tool, arguments=_given(args.arguments))["text"])


def _export(window: Window, args: argparse.Namespace) -> None:
    text = json.dumps(window.ask("organizer.export"), ensure_ascii=False, indent=1) + "\n"
    if args.file is None:
        print(text, end="")
        return
    try:
        with os.fdopen(os.open(args.file, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600), "w") as file:
            file.write(text)
    except FileExistsError:
        raise SystemExit(f"{names.spoken()}: {args.file} is there already; name another file") from None
    except OSError as error:
        raise SystemExit(f"{names.spoken()}: {args.file} can't be written: {error.strerror}") from None
    print(f"Written to {args.file}")


def _import(window: Window, args: argparse.Namespace) -> None:
    if any("=" not in pair for pair in args.map):
        raise SystemExit(f"{names.spoken()}: --map takes FOLDER_ON_THE_MAC=FOLDER_HERE")
    maps = {old: str(Path(new).expanduser().resolve()) for old, new in (pair.split("=", 1) for pair in args.map)}
    done = window.ask("organizer.import", data=transfer.read_files(args.file), maps=maps, check=args.check)
    print(f"{'Would take over' if args.check else 'Took over'} {done['facts']} facts and {done['tasks']} tasks.")
    for note in done["notes"]:
        print(f"- {note}")


def _action(window: Window, args: argparse.Namespace) -> None:
    print(window.do("action.run", action=args.action, fields=_given(args.fields))["text"])


def _simple(method: str, *names: str) -> Callable[[Window, argparse.Namespace], None]:
    def run(window: Window, args: argparse.Namespace) -> None:
        print(json.dumps(window.do(method, **{n: getattr(args, n) for n in names}), ensure_ascii=False)[:300])
    return run


def _parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(prog=names.spoken(), description="Sandtrout's server brain: makers, messages, rings and approvals on this server.")
    parser.add_argument("--home", type=Path, default=default_home(), help=argparse.SUPPRESS)
    commands = parser.add_subparsers(dest="command", required=True)

    def add(name: str, run: object, help_text: str, *arguments: tuple[str, dict[str, Any]]) -> None:
        command = commands.add_parser(name, help=help_text)
        command.set_defaults(run=run)
        for flag, options in arguments:
            command.add_argument(flag, **options)
    from .adapters import KINDS
    from .agents import MODES
    from .setup import SWITCHES
    agent = ("agent", {"help": "its @label"})
    add("serve", None, "run the service (systemd does this)")
    add("connect", None, "join stdin and stdout to the brain, for a window over SSH")
    json_flag = ("--json", {"action": "store_true"})
    add("doctor", None, "check this server's setup", json_flag)
    add("setup", None, "turn the service on for good, and say what is still missing", ("--git-name", {}), ("--git-email", {}),
        ("--on", {"action": "append", "default": [], "choices": SWITCHES}), ("--off", {"action": "append", "default": [], "choices": SWITCHES}), json_flag)
    add("run", None, "start a maker on the brief in stdin, wait for its turn's end, print its words", ("kind", {"choices": KINDS}), ("--label", {"required": True}))
    add("restore", None, "put a backup in place, with the service stopped", ("file", {"type": Path}))
    add("version", None, "print the version")
    add("status", show_status, "makers, open requests and messages", ("--json", {"action": "store_true"}), ("--all", {"action": "store_true"}))
    add("watch", watch, "follow every change", ("--json", {"action": "store_true"}), ("--since", {"type": int}),
        ("--state", {"type": Path, "help": "remember the position in this file and go on from it"}))
    add("start", _start, "start a maker", ("kind", {"choices": KINDS}), ("label", {}), ("--cwd", {"default": "."}), ("--task", {}), ("--model", {}),
        ("--effort", {}), ("--mode", {"choices": MODES}), ("--group", {}),
        ("--keep", {"action": "store_true", "help": "resume it by itself after the server restarts"}), ("--organizer", {"action": "store_true", "help": "it organizes the others (Naib)"}), ("--worktree", {"action": "store_true", "help": "give it a worktree and branch of its own"}),
        ("--arg", {"action": "append", "help": "one more argument for the CLI"}))
    add("stop", _simple("agent.stop", "agent"), "stop a maker", agent)
    add("resume", _simple("agent.resume", "agent"), "start an ended maker again on its conversation", agent)
    add("close", _close, "take an ended maker off the list; its worktree goes if all of it is pushed", agent)
    add("rename", _simple("agent.rename", "agent", "label"), "give a maker another label", agent, ("label", {}))
    add("read", _read, "a maker's last message and screen", agent, ("--lines", {"type": int, "default": 40}))
    add("keys", _simple("agent.keys", "agent", "keys"), "press keys in a maker's terminal, for its own dialogs", agent, ("keys", {"nargs": "+"}))
    add("send", _send, "message a maker (@label) or a ring (#name)", ("to", {}), ("text", {}), ("--now", {"action": "store_true", "help": "don't wait for the end of its turn"}))
    add("cancel", _simple("message.cancel", "message"), "take back a message that still waits", ("message", {}))
    add("answer", _answer, "answer a request", ("approval", {}), ("decision", {"choices": ("allow", "always", "deny")}), ("--reason", {}))
    add("group", _group, "make and change rings", ("what", {"choices": ("create", "add", "remove", "lead", "pause", "unpause", "delete")}), ("group", {}),
        ("agents", {"nargs": "*"}), ("--lead", {}), ("--helpers", {"type": int}))
    add("client", _client, "windows that may connect", ("what", {"choices": ("add", "list", "remove")}), ("name", {"nargs": "?"}))
    add("organizer", _organizer, "the organizer's plan and memory, as you", ("tool", {"choices": ("standup", "plan", "recall", "remember")}),
        ("arguments", {"nargs": "?", "default": "{}", "help": "JSON, as the tool takes it"}))
    add("export", _export, "the organizer's memory and plan as one readable file", ("file", {"nargs": "?", "type": Path}))
    add("import", _import, "take over an export, or the folder with the Mac app's own files", ("file", {"type": Path}),
        ("--map", {"action": "append", "default": [], "metavar": "MAC=HERE", "help": "a folder of the Mac and where it is here"}),
        ("--check", {"action": "store_true", "help": "only say what would happen"}))
    add("action", _action, "do one of the shared actions yourself, without a card", ("action", {}), ("fields", {"nargs": "?", "default": "{}", "help": "JSON"}))
    add("backup", lambda window, args: print(window.ask("backup")["file"]), "copy the database now")
    return parser


def main(arguments: list[str]) -> int:
    args = _parser().parse_args(arguments)
    paths = Paths(args.home)
    if args.command == "serve":
        from .service import serve
        serve(args.home)
    elif args.command == "version":
        print(VERSION)
    elif args.command == "restore":
        restore(paths, args.file)
    elif args.command == "connect":
        connect(paths)
    elif args.command == "doctor":
        setup.show(paths, args.json)
    elif args.command == "setup":
        setup.run(paths, args.git_name, args.git_email, args.on, args.off, args.json)
    elif args.command == "run":
        return run_once(paths, args)
    else:
        try:
            args.run(Window(paths, os.environ.get("TAKO_BRAIN_CLIENT_TOKEN")), args)
        except (KeyboardInterrupt, BrokenPipeError):
            return 130
    return 0
