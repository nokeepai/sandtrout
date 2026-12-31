"""Hook signals: from files in the spool folder to what is known about an agent."""

import hashlib
import hmac
import json
import os
import re
from pathlib import Path

from . import agents, approvals, desk, facts, groups, messages, plan
from .brain import Brain, log, one_line
from .store import Record

BATCH = 200
# Every event about an agent carries it, so it is kept short; the terminal has all of it.
MOST_REPLY = 4000
# After this, an agent that waits for its own background command counts as finished.
LONGEST_WAIT = 1800.0
# They become arguments of the CLI when it is resumed, so nothing that could be read as a flag.
_ID = re.compile(r"[0-9A-Za-z][0-9A-Za-z_-]{0,99}")


def take_in(brain: Brain) -> int:
    """Stores waiting signals, oldest first, and only then deletes their files. A crash in between
    reads a file twice, and its id is known the second time."""
    names = sorted(e.name for e in os.scandir(brain.paths.spool) if e.name.endswith(".json"))[:BATCH]
    if not names:
        return 0
    files = [brain.paths.spool / name for name in names]
    try:
        with brain.store.change():
            refused = [file for file in files if not _store(brain, file)]
    except Exception:
        log.exception("a batch of signals failed; taking them one at a time")
        refused = [file for file in files if not _store_alone(brain, file)]
    for file in files:
        if file in refused:
            # Kept, not dropped: whatever is wrong with it can be looked at.
            os.replace(file, brain.paths.rejected / file.name)
        else:
            file.unlink(missing_ok=True)
    return len(files)


def _store_alone(brain: Brain, file: Path) -> bool:
    try:
        with brain.store.change():
            return _store(brain, file)
    except Exception:
        log.exception("signal %s can't be used", file.name)
        return False


def _store(brain: Brain, file: Path) -> bool:
    """False when the file isn't a signal from an agent of this brain."""
    try:
        mac, _, body = file.read_text(encoding="utf-8").partition("\n")
        signal = json.loads(body)
        agent = brain.store.get("agent", signal["agent"])
        at, event, signal_id = signal["at"] / 1e9, signal["event"], signal["id"]
    except (OSError, ValueError, KeyError, TypeError):
        return False
    if agent is None or not isinstance(event, dict):
        return False
    if not hmac.compare_digest(mac, hmac.new(brain.token(agent).encode(), body.encode(), hashlib.sha256).hexdigest()):
        return False
    if brain.store.first_sight(signal_id):
        with brain.store.folded():
            apply(brain, agent, event, at)
    return True


def _note_facts(brain: Brain, agent: Record, event: Record, at: float) -> Record:
    fields: Record = {}
    todos = facts.todos_after(agent.get("todos"), event)
    if todos != agent.get("todos"):
        fields["todos"] = todos
    if run := facts.test_run({**event, "program": agent["kind"]}, at):
        fields["tests"] = run
    return brain.store.update("agent", agent["id"], **fields) if fields else agent


def _status_line(brain: Brain, agent: Record, event: Record, at: float) -> None:
    """Only numbers. It says nothing about whether the agent works, so it isn't a sign of life either."""
    usage, known = facts.from_status_line(event, at), {**facts.NO_USAGE, **(agent.get("usage") or {})}
    model = event.get("model").get("id") if isinstance(event.get("model"), dict) else None
    fields: Record = {"model_now": model} if isinstance(model, str) and agents.NAME.fullmatch(model) and model != agent.get("model_now") else {}
    if {**usage, "at": None} != {**known, "at": None}:
        fields["usage"] = usage
    if fields and at >= (known["at"] or 0):
        brain.store.update("agent", agent["id"], **fields)


def apply(brain: Brain, agent: Record, event: Record, at: float) -> None:
    if event.get("hook_event_name") == "StatusLine":
        return _status_line(brain, agent, event, at)
    name, is_subagent = event.get("hook_event_name"), bool(event.get("agent_id"))
    # Hooks are separate processes and can overtake each other: an older one must not turn the state back.
    is_late = at < (agent["last_heard"] or 0)
    fields: Record = {"last_heard": max(at, agent["last_heard"] or 0)}
    if not is_subagent and _ID.fullmatch(str(event.get("session_id") or "")):
        if name in ("UserPromptSubmit", "Stop", "PostToolUse"):
            fields |= {"conversation": event["session_id"], "can_resume": True}
        elif not agent["can_resume"]:
            fields["conversation"] = event["session_id"]
    if agents.NAME.fullmatch(str(event.get("model") or "")) and not is_subagent:
        fields["model"] = agent["model"] or event["model"]
        if agent["kind"] != "claude":  # its status line tells more exactly
            fields["model_now"] = event["model"]
    agent = _note_facts(brain, brain.store.update("agent", agent["id"], **fields), event, at)
    if name == "UserPromptSubmit" and isinstance(event.get("prompt"), str):
        seen = messages.read_by(brain, agent, event["prompt"], at)
        if any(m["from_lead"] for m in seen):
            agent = brain.store.update("agent", agent["id"], owes_lead=True)
        if brain.config.organizer:
            plan.prompted(brain, agent, event["prompt"], seen)
            desk.prompted(brain, agent, seen)
    elif isinstance(event.get("last_prompt"), str) and not is_subagent:
        messages.read_midway(brain, agent, event["last_prompt"], at)
    if not agents.is_live(agent):
        return
    if name in ("Stop", "StopFailure", "Interrupt") and not is_subagent:
        _turn_ended(brain, agent, name, event, at, is_late)
    elif not is_late:
        _went_on(brain, agent, str(name), event, at, is_subagent)


def _went_on(brain: Brain, agent: Record, name: str, event: Record, at: float, is_subagent: bool) -> None:
    if name == "SessionStart":
        if agent["state"] == "starting":
            agents.set_state(brain, agent, "idle", "hook")
    elif name == "UserPromptSubmit":
        approvals.withdraw(brain, agent["id"], "the maker went on without it", before=at, permissions_only=True)
        # Words given in the middle of a turn belong to that turn.
        is_new = agent["state"] != "working" or bool(agent.get("waits_for"))
        # What it is doing goes on too, unless that was compacting: no hook tells of its end.
        # What it said of itself was about the turn before.
        began = {"turn_began_at": at, "activity": None, "status": None} if is_new else {"activity": None} if agent.get("compacting") else {}
        _working(brain, agent, last_error=None, waits_for=None, **began)
    elif name in ("PreToolUse", "PostToolUse", "PostToolUseFailure"):
        if name != "PreToolUse" and event.get("tool_use_id"):
            approvals.withdraw(brain, agent["id"], "answered in the maker's terminal", only=event["tool_use_id"])
        # A subagent left in the background says nothing about the turn of its parent.
        if is_subagent and agent["state"] == "idle":
            return
        doing = approvals.describe(str(event.get("tool_name") or "tool"), event.get("tool_input"))
        _working(brain, brain.store.get("agent", agent["id"]) or agent, activity=doing, **({} if is_subagent else {"waits_for": None}))
    elif name == "Notification" and event.get("notification_type") in ("permission_prompt", "agent_needs_input", "elicitation_dialog"):
        if not approvals.permissions(brain, agent["id"]):
            agents.set_state(brain, agent, "needs_you", "hook", reason=str(event.get("message") or "It waits for your answer")[:500])


def _working(brain: Brain, agent: Record, **fields: object) -> None:
    if approvals.permissions(brain, agent["id"]):
        brain.store.update("agent", agent["id"], **fields)  # another tool ran beside the one that waits
    else:
        agents.set_state(brain, agent, "working", "hook", **fields)


def _turn_ended(brain: Brain, agent: Record, name: str, event: Record, at: float, is_late: bool) -> None:
    """The words of a finished turn are kept even when they come late; the state only follows the newest."""
    approvals.withdraw(brain, agent["id"], "the turn ended", before=at, permissions_only=True)
    agent = brain.store.get("agent", agent["id"]) or agent
    reply = event.get("last_assistant_message")
    fields: Record = {"activity": None, "waits_for": None}
    reply = reply if isinstance(reply, str) and reply else None
    if reply:
        fields["last_reply"] = reply if len(reply) <= MOST_REPLY else reply[:MOST_REPLY] + "\n[cut]"
        fields["last_reply_at"] = at
    error = None
    if name == "StopFailure":
        error = fields["last_error"] = str(event.get("error_details") or event.get("error") or "the turn ended with an error")[:1000]
    if name == "Stop":
        reply = _with_result(brain, agent, reply)
    if error:
        fields["stop_kind"] = _stop_kind(str(event.get("error") or ""), error)
    running = _own_work(event) if name == "Stop" and not is_late and not agent.get("organizer") else {}
    if set(running) - set(agent.get("left_running", ())) and not _has_result(agent) and not plan.is_settled_by(brain, agent, reply):
        # Not finished: when its command ends, the program wakes for another turn by itself.
        what = list(running.values())
        agents.set_state(brain, agent, "working", "hook", **{**fields, "activity": f"waits for its own: {what[0]}", "waits_for": what, "waits_since": at,
                                                             "running": list(running)})
        return
    if is_late:
        agent = brain.store.update("agent", agent["id"], **fields)
    else:
        agent = agents.set_state(brain, agent, "failed" if error else "idle", "hook", **fields)
    _tell_of_end(brain, agent, name, reply, error, is_late, at)


def _stop_kind(code: str, text: str) -> str:
    """Claude names the kind; the others only write a sentence."""
    said = f"{code} {text}".lower()
    kinds = (("limit", ("rate_limit", "usage limit", "limit reached", "hit your limit", "quota", "resource_exhausted")),
             ("signed_out", ("authentication", "unauthorized", "please run /login", "not logged in", "sign in", "oauth token")),
             ("billing", ("billing", "credit balance")), ("overloaded", ("overloaded", "server_error", "api error: 5")))
    return next((kind for kind, words in kinds if any(w in said for w in words)), "other")


def _has_result(agent: Record) -> bool:
    """task_result was called in this turn."""
    return bool(agent.get("result")) and agent["result"]["at"] >= (agent.get("turn_began_at") or 0)


def _with_result(brain: Brain, agent: Record, reply: str | None) -> str | None:
    """What it said through task_result says how its task ended, whatever its closing words are."""
    if not _has_result(agent):
        return reply
    given = agent["result"]
    text = f"{given['status']}: {given['summary']}" + (f"\nTests: {given['tests']}" if given["tests"] else "")
    words = "done" if given["status"] == "done" else f"blocked: {one_line(given['summary'], 300)}"
    return "\n".join([text, *(f"TASK {t['id']}: {words}" for t in plan.running_on(brain, agent["id"])[:1])])


def _outcome(agent: Record, reply: str | None) -> tuple[str, str | None]:
    if not _has_result(agent):
        return "Finished", reply
    word = agent["result"]["status"]
    return {"done": "Finished", "blocked": "I'm blocked", "question": "I have a question"}[word], (reply or "").removeprefix(f"{word}: ")


def _tell_of_end(brain: Brain, agent: Record, name: str, reply: str | None, error: str | None, is_late: bool, at: float) -> None:
    if name == "Stop":
        groups.report(brain, agent, *_outcome(agent, reply))
    elif error:
        groups.report(brain, agent, "I stopped on an error", error)
    if brain.config.organizer:
        desk.turn_ended(brain, agent, reply, error, is_late, at)


def _own_work(event: Record) -> dict[str, str]:
    """What still runs in the background when a turn ends, by id: commands and helpers of the program's own."""
    tasks = event.get("background_tasks")
    return {str(t.get("id")): one_line(str(t.get("description") or t.get("command") or t.get("type") or "a command"), 100)
            for t in (tasks if isinstance(tasks, list) else []) if isinstance(t, dict) and t.get("status") == "running"}


def tick(brain: Brain, now: float) -> None:
    """Some background commands never end: a dev server, or one that watches files. Then the turn's end was the end."""
    for agent in brain.store.all("agent"):
        if not agent.get("waits_for") or not agents.is_live(agent):
            continue
        serves = {p["port"] for p in agent.get("ports", ())} - set(agent.get("ports_before", ()))
        if not serves and now - agent["waits_since"] < LONGEST_WAIT:
            continue
        with brain.store.change():
            still = ", ".join(agent["waits_for"])
            agent = agents.set_state(brain, agent, "idle", "hook", activity=None, waits_for=None, left_running=agent["running"],
                                     ports_before=[p["port"] for p in agent.get("ports", ())])
            _tell_of_end(brain, agent, "Stop", f"{agent['last_reply'] or ''}\n(Still running in its background: {still}. You won't be told when that ends.)", None, False, now)
