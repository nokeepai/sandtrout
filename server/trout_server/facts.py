"""What an agent's program says about its work: its todo list, its last test run, and what it used.

None means that the program didn't say. Nothing here is estimated.
"""

import asyncio
import json
import os
import re
import shlex
import time
from collections.abc import Iterable
from datetime import datetime
from pathlib import Path

from . import agents
from .brain import Brain, age, one_line
from .errors import Refused
from .store import Record

MOST_TODOS = 50
TAIL = 262_144
# How often agy is asked about its limits: that starts a program.
AGY_PAUSE = 600.0
NO_USAGE: Record = {"cost_usd": None, "tokens": None, "context_percent": None, "context_window": None, "limits": None, "at": None}


# Todos

def todos_after(known: list[Record] | None, event: Record) -> list[Record] | None:
    """The list after this event, or `known` itself when it says nothing about it."""
    name, given = event.get("hook_event_name"), event.get("tool_input") if isinstance(event.get("tool_input"), dict) else {}
    if name == "TaskCreated" and event.get("task_id") is not None:
        task = {"id": str(event["task_id"])[:40], "text": one_line(str(event.get("task_subject") or "a task"), 200), "done": False}
        return [*(t for t in known or [] if t["id"] != task["id"]), task][-MOST_TODOS:]
    if name == "TaskCompleted" and known:
        return [{**t, "done": True} if t["id"] == str(event.get("task_id")) else t for t in known]
    if name != "PostToolUse" or not given:
        return known
    # Codex and older Claudes write the whole list each time.
    whole, words = {"update_plan": (given.get("plan"), "step"), "TodoWrite": (given.get("todos"), "content")}.get(str(event.get("tool_name")), (None, ""))
    if not isinstance(whole, list):
        return known
    return [{"id": str(i + 1), "text": one_line(str(t.get(words) or ""), 200), "done": t.get("status") == "completed"}
            for i, t in enumerate(whole[:MOST_TODOS]) if isinstance(t, dict)]


def todos_text(agent: Record) -> str | None:
    todos = agent.get("todos")
    if not todos:
        return None
    now = next((t["text"] for t in todos if not t["done"]), None)
    return f"todos {sum(t['done'] for t in todos)}/{len(todos)}" + (f": {one_line(now, 60)}" if now else "")


# Tests

_RUNNERS = {"pytest", "py.test", "jest", "vitest", "mocha", "phpunit", "rspec", "unittest", "ctest"}
_WITH_TEST = {"go", "cargo", "swift", "npm", "pnpm", "yarn", "bun", "make", "gradle", "gradlew", "mvn", "mvnw", "dotnet", "deno", "mix", "rails", "rake",
              "flutter", "dart", "bazel", "playwright", "manage.py"}
_LAUNCHERS = {"npx", "pnpx", "bunx", "npm", "pnpm", "yarn", "bun", "python", "python3", "bundle", "uv", "poetry"}
_BEFORE = {"sudo", "env", "time", "command", "timeout", "nice", "nohup"}
_WITH_VALUE = {"-c", "-f", "--filter", "--prefix", "--cwd", "--dir", "-w", "--workspace"}
_EXIT = re.compile(r"(?:exited with (?:code|status)|exit code:?|exit status:?) (-?\d+)", re.IGNORECASE)


def runs_tests(command: str) -> bool:
    """Whether a command in this shell line is a test program. The word alone isn't: `git commit -m "add tests"`."""
    lexer = shlex.shlex(command.lower().replace("\n", " ; "), posix=True, punctuation_chars=True)
    lexer.whitespace_split = True
    segments: list[list[str]] = [[]]
    try:
        for word in lexer:
            if set(word) <= set(";&|(){}"):
                segments.append([])
            else:
                segments[-1].append(word)
    except ValueError:  # an open quote
        return False
    return any(_is_test(words) for words in segments)


def _is_test(words: list[str]) -> bool:
    while words and ("=" in words[0] or words[0][0].isdigit() or words[0] in _BEFORE):
        words = words[1:]
    if not words:
        return False
    program, rest = words[0].rsplit("/", 1)[-1], words[1:]
    if program in ("bash", "sh", "zsh") and rest[:1] == ["-c"]:
        return len(rest) > 1 and runs_tests(rest[1])
    if program in _RUNNERS or program == "xcodebuild" and {"test", "test-without-building"} & set(rest):
        return True
    while rest and (rest[0].startswith("-") or program == "yarn" and rest[0] == "workspace"):
        rest = rest[2 if rest[0] in _WITH_VALUE or rest[0] == "workspace" else 1:]
    following = rest[0] if rest else ""
    if program in _WITH_TEST and (following == "test" or following.startswith("test:")) or (program, following) in (("npm", "t"), ("cargo", "nextest")):
        return True
    if program not in _LAUNCHERS:
        return False
    if following == "run" and program in ("npm", "pnpm", "yarn", "bun") and rest[1:] and rest[1].startswith("test"):
        return True
    return _is_test(rest[1:] if following in ("exec", "x", "dlx", "run") else rest)


def _texts(value: object) -> Iterable[str]:
    if isinstance(value, str):
        yield value
    elif isinstance(value, dict):
        for part in value.values():
            yield from _texts(part)
    elif isinstance(value, list):
        for part in value:
            yield from _texts(part)


def test_run(event: Record, at: float) -> Record | None:
    given = event.get("tool_input")
    command = given.get("command") if isinstance(given, dict) else None
    if isinstance(command, list):
        command = shlex.join(str(part) for part in command)
    if event.get("hook_event_name") not in ("PostToolUse", "PostToolUseFailure") or not isinstance(command, str) or not isinstance(given, dict):
        return None
    if given.get("run_in_background") or not runs_tests(command):
        return None  # one in the background has only begun
    output = "\n".join(_texts(event.get("tool_response"))) or str(event.get("error") or "")
    passed = _passed(event, output)
    words = ("passed", "failed", "failing", "passing", "tests", "error")
    line = next((s for raw in reversed(output.splitlines()) if (s := raw.strip()) and len(s) < 140 and any(w in s.lower() for w in words)), None)
    return {"passed": passed, "summary": line or {True: "tests passed", False: "tests failed", None: "ended, but it isn't known how"}[passed], "at": at}


def _passed(event: Record, output: str) -> bool | None:
    """Claude has an event of its own for a command that failed. The others only tell the exit code, if that."""
    if event["hook_event_name"] == "PostToolUseFailure":
        return False
    response = event.get("tool_response")
    metadata = response.get("metadata") if isinstance(response, dict) else None
    code = next((d["exit_code"] for d in (response, metadata) if isinstance(d, dict) and type(d.get("exit_code")) is int), None)
    if code is None and (said := _EXIT.search(output)):
        code = int(said[1])
    if code is not None:
        return code == 0
    return True if event.get("program") == "claude" else None


def tests_text(agent: Record) -> str | None:
    run = agent.get("tests")
    word = {True: "tests passed", False: "TESTS FAILED", None: "tests ran"}
    return f"{word[run['passed']]} {age(run['at'])} ago ({one_line(run['summary'], 80)})" if run else None


# Usage

def _number(value: object) -> float | None:
    return float(value) if isinstance(value, (int, float)) and not isinstance(value, bool) and 0 <= value < 1e15 else None


def _limit(window: str, percent: object, resets: object) -> Record | None:
    used = _number(percent)
    return {"window": window, "used_percent": round(used, 1), "resets_at": _number(resets)} if used is not None else None


def from_status_line(event: Record, at: float) -> Record:
    """Claude tells it all, several times a second."""
    cost, context, limits = (event.get(k) if isinstance(event.get(k), dict) else {} for k in ("cost", "context_window", "rate_limits"))
    percent, window = _number(context.get("used_percentage")), _number(context.get("context_window_size"))
    found = [_limit(name, w.get("used_percentage"), w.get("resets_at")) for key, name in (("five_hour", "5h"), ("seven_day", "week")) if isinstance(w := limits.get(key), dict)]
    return {"cost_usd": _number(cost.get("total_cost_usd")), "context_percent": percent, "context_window": window,
            "tokens": round(percent * window / 100) if percent is not None and window else None, "limits": [x for x in found if x] or None, "at": at}


def _tail(path: Path) -> list[str]:
    with open(path, "rb") as file:
        file.seek(max(0, path.stat().st_size - TAIL))
        return file.read().decode(errors="replace").split("\n")


def _last(lines: list[str], mark: str) -> Record | None:
    for line in reversed(lines):
        if f'"{mark}"' not in line:
            continue
        try:
            entry = json.loads(line)
        except ValueError:
            continue
        if isinstance(entry, dict) and isinstance(entry.get("payload"), dict) and mark in (entry.get("type"), entry["payload"].get("type")):
            return entry
    return None


def from_codex_log(lines: list[str]) -> tuple[Record | None, str | None]:
    """Its usage and the model of its newest turn. Codex tells no cost."""
    said, turn = _last(lines, "token_count"), _last(lines, "turn_context")
    model = turn["payload"].get("model") if turn else None
    model = model if isinstance(model, str) and agents.NAME.fullmatch(model) else None
    if said is None:
        return None, model
    info, limits = (said["payload"].get(k) if isinstance(said["payload"].get(k), dict) else {} for k in ("info", "rate_limits"))
    last = info.get("last_token_usage") if isinstance(info.get("last_token_usage"), dict) else {}
    tokens, window = _number(last.get("total_tokens")), _number(info.get("model_context_window"))
    found = [_limit("5h" if (_number(w.get("window_minutes")) or 0) <= 1440 else "week", w.get("used_percent"), w.get("resets_at"))
             for key in ("primary", "secondary") if isinstance(w := limits.get(key), dict)]
    return {**NO_USAGE, "tokens": tokens, "context_window": window, "context_percent": round(min(100, 100 * tokens / window), 1) if tokens is not None and window else None,
            "limits": [x for x in found if x] or None, "at": _moment(said.get("timestamp"))}, model


def codex_test(lines: list[str]) -> Record | None:
    """The last test run in its log, which has the exit code. Its hook doesn't."""
    for line in reversed(lines):
        if '"CommandExecution"' not in line:
            continue
        try:
            payload = json.loads(line)["payload"]
            item, at = payload["item"], payload["completed_at_ms"] / 1000
            command = item["command"][-1]
            said = {"hook_event_name": "PostToolUse", "program": "codex", "tool_input": {"command": command},
                    "tool_response": {"output": str(item.get("aggregated_output") or ""), "exit_code": item.get("exit_code")}}
        except (ValueError, KeyError, TypeError, IndexError):
            continue
        if run := test_run(said, at):
            return run
    return None


def newer_test(known: Record | None, run: Record | None) -> Record | None:
    # The hook of the same run comes a moment after the log's line.
    return run if run and (known is None or run["at"] > known["at"] - 2) else known


def _moment(value: object) -> float | None:
    try:
        return datetime.fromisoformat(str(value)).timestamp()
    except ValueError:
        return None


def from_agy(said: object) -> list[Record] | None:
    """`agy usage --json` knows only the account's limits: no context and no cost."""
    found = []
    try:
        groups = said["command"]["data"]["groups"]  # type: ignore[index]
        for group in groups:
            for bucket in group["buckets"]:
                left = _number(bucket.get("remaining_fraction"))
                name = " ".join(filter(None, (str(group.get("name") or group.get("display_name") or ""), str(bucket.get("window") or ""))))
                found.append(_limit(one_line(name, 60), None if left is None else 100 * (1 - min(1, left)), _moment(bucket.get("reset_time"))))
    except (KeyError, TypeError, AttributeError):
        return None
    return [x for x in found if x] or None


def usage_text(agent: Record) -> str | None:
    usage = {**NO_USAGE, **(agent.get("usage") or {})}
    parts = []
    if usage.get("context_percent") is not None:
        parts.append(f"context {usage['context_percent']:.0f}%")
    if usage.get("cost_usd"):
        parts.append(f"${usage['cost_usd']:.2f}")
    high = [w for w in usage.get("limits") or [] if w["used_percent"] >= 80 and (w["resets_at"] or 0) > time.time()]
    parts += [f"{w['window']} limit {w['used_percent']:.0f}% used" for w in high]
    return " · ".join(parts) or None


# Reading what a program doesn't push

def environment(brain: Brain, kind: str) -> dict[str, str]:
    given = {**brain.config.environment.get("all", {}), **brain.config.environment.get(kind, {})}
    return {**os.environ, **{k: os.path.expandvars(v) for k, v in given.items()}}


def codex_log(home: Path, thread: str) -> Path | None:
    found = sorted((home / "sessions").glob(f"[0-9]*/[0-9]*/[0-9]*/*{thread}*.jsonl"))
    return found[-1] if found else None


def _read_codex(home: Path, thread: str, seen: float) -> tuple[Record | None, str | None, Record | None, float] | None:
    log = codex_log(home, thread)
    if log is None or (changed := log.stat().st_mtime) == seen:
        return None
    lines = _tail(log)
    return *from_codex_log(lines), codex_test(lines), changed


async def _codex(brain: Brain, agent: Record) -> None:
    home = Path(environment(brain, "codex").get("CODEX_HOME") or "~/.codex").expanduser()
    read = await asyncio.to_thread(_read_codex, home, agent["conversation"], brain.usage_read.get(agent["id"], 0))
    now = brain.store.get("agent", agent["id"])
    if read is None or now is None:
        return
    usage, model, run, brain.usage_read[agent["id"]] = read
    tests = newer_test(now.get("tests"), run)
    brain.store.update("agent", agent["id"], **({"usage": usage} if usage else {}), **({"model_now": model} if model else {}),
                       **({"tests": tests} if tests != now.get("tests") else {}))


async def _agy(brain: Brain, running: list[Record]) -> None:
    command = [*brain.config.programs.get("agy", ["agy"]), "usage", "--json"]
    process = await asyncio.create_subprocess_exec(*command, stdin=asyncio.subprocess.DEVNULL, stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.DEVNULL,
                                                   env=environment(brain, "agy"))
    try:
        out, _ = await asyncio.wait_for(process.communicate(), 15)
        limits = from_agy(json.loads(out))
    except (TimeoutError, ValueError):
        limits = None
    finally:
        if process.returncode is None:
            process.kill()
            await process.wait()
    for agent in running:
        if limits and brain.store.get("agent", agent["id"]):
            brain.store.update("agent", agent["id"], usage={**NO_USAGE, "limits": limits, "at": time.time()})


async def tick(brain: Brain) -> None:
    now, live = time.time(), [a for a in brain.store.all("agent") if agents.is_live(a) and a["can_resume"]]
    for agent in live:
        if agent["kind"] == "codex" and re.fullmatch(r"[0-9A-Za-z-]+", agent["conversation"] or ""):
            await _codex(brain, agent)
    # Only while one of them is used: an idle agent's limits don't change.
    busy = [a for a in live if a["kind"] == "agy" and now - (a["last_heard"] or 0) < AGY_PAUSE]
    if busy and now - brain.usage_read.get("agy", brain.started_at - AGY_PAUSE + 60) >= AGY_PAUSE:
        brain.usage_read["agy"] = now
        try:
            await _agy(brain, busy)
        except (OSError, Refused):
            pass  # it isn't installed, or an agent went meanwhile: then nothing is known
