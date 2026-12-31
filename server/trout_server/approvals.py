"""Requests that wait for a person: an agent's tool call, or an agent asking for a group.

The first answer is stored and wins. The hook that asked may be on another connection by then, or
not there for a moment because the brain restarted; it finds the stored answer when it asks again.
"""

import asyncio
import time

from . import agents, groups, messages, screen
from .brain import Brain, one_line
from .errors import Refused
from .store import Record

LONGEST = 540
# How long a hook may be gone before its question counts as settled elsewhere.
GRACE = 15.0


def describe(tool: str, tool_input: object) -> str:
    given = tool_input if isinstance(tool_input, dict) else {}
    for key in ("command", "file_path", "path", "url", "pattern", "query", "plan", "description"):
        if isinstance(given.get(key), str) and given[key]:
            return one_line(f"{tool}: {given[key]}", 300)
    return tool


def new_record(brain: Brain, agent: Record, kind: str, request_id: str, tool: str, detail: Record, can_always: bool, seconds: float | None) -> Record:
    now = time.time()
    approval = {"id": f"a{brain.store.next_number('approvals')}", "kind": kind, "agent": agent["id"], "agent_label": agent["label"],
                "request_id": request_id, "tool": tool, "summary": describe(tool, detail), "detail": detail, "can_always": can_always, "lasting": False,
                "state": "pending", "reason": None, "answered_by": None, "answered_at": None, "tool_use_id": None,
                "is_cut": False, "lasting_rule": None,
                "created_at": now, "expires_at": now + seconds if seconds else None}
    return brain.store.put("approval", approval)


def pending(brain: Brain, agent_id: str | None = None) -> list[Record]:
    return [a for a in brain.store.all("approval") if a["state"] == "pending" and agent_id in (None, a["agent"])]


def permissions(brain: Brain, agent_id: str) -> list[Record]:
    return [a for a in pending(brain, agent_id) if a["kind"] == "permission"]


def ask(brain: Brain, agent: Record, params: Record) -> Record:
    """The request a permission hook makes, or the one it made before under the same id."""
    request_id = params.get("request_id")
    if not isinstance(request_id, str) or not request_id:
        raise Refused("bad_request", "request_id is missing")
    for approval in brain.store.all("approval"):
        if approval["request_id"] == request_id and approval["agent"] == agent["id"]:
            return approval
    tool, detail = str(params.get("tool") or "tool")[:200], params.get("input") if isinstance(params.get("input"), dict) else {}
    seconds = min(LONGEST, max(5, float(params.get("seconds") or LONGEST)))
    with brain.store.change():
        approval = new_record(brain, agent, "permission", request_id, tool, detail, agent["kind"] == "claude" and bool(params.get("suggestions")), seconds)
        approval = brain.store.update("approval", approval["id"], is_cut=params.get("is_cut") is True,
                                      tool_use_id=str(params["tool_use_id"]) if params.get("tool_use_id") else None,
                                      lasting_rule=params.get("suggestions") if approval["can_always"] else None)
        # Without its old state, so that the source is written even if the screen saw the question first.
        agents.set_state(brain, {**agent, "state": None}, "needs_you", "approval", reason=approval["summary"])
    return approval


def by_key(brain: Brain, agent_id: str) -> Record | None:
    return next((a for a in permissions(brain, agent_id) if a.get("keys")), None)


def ask_by_key(brain: Brain, agent: Record, question: screen.Question) -> None:
    """agy has no hook for its questions. The brain reads them from its screen, and a key answers."""
    with brain.store.change():
        approval = new_record(brain, agent, "permission", f"screen-{brain.store.next_number('questions')}", "agy", {"command": question.text}, False, None)
        approval = brain.store.update("approval", approval["id"], is_cut=question.is_cut, keys={"allow": question.allow, "deny": question.deny})
        agents.set_state(brain, {**agent, "state": None}, "needs_you", "approval", reason=approval["summary"])


async def _asks_still(brain: Brain, approval: Record) -> bool:
    agent = brain.store.get("agent", approval["agent"])
    if not agents.is_live(agent) or await brain.tmux.is_scrolled(agent["tmux"]):
        return False
    shown = await brain.tmux.capture(agent["tmux"])
    asked = screen.question(shown)
    # With a prompt on the screen the question is only old text, and the key would be typed.
    return asked is not None and screen.read(shown, agent["kind"]).dialog and asked.text == approval["detail"]["command"]


async def check_still_asked(brain: Brain, approval: Record) -> None:
    if approval["state"] == "pending" and approval.get("keys") and not await _asks_still(brain, approval):
        raise Refused("too_late", "that question can't be seen in its terminal now; look there, or try again in a moment")


async def press_answer(brain: Brain, approval: Record) -> None:
    agent_id = approval["agent"]
    brain.pressing.add(agent_id)
    try:
        if await _asks_still(brain, approval):
            agent = brain.store.get("agent", agent_id) or {}
            await brain.tmux.keys(agent["tmux"], approval["keys"]["allow" if approval["state"] == "allowed" else "deny"])
            await asyncio.sleep(1.5)  # until its screen has moved on
    finally:
        brain.pressing.discard(agent_id)


async def wait(brain: Brain, approval: Record) -> Record:
    """Holds until the request is settled. Returns what the hook should do."""
    if approval["state"] == "pending":
        future: asyncio.Future[Record] = asyncio.get_running_loop().create_future()
        waiters = brain.waiting.setdefault(approval["id"], set())
        waiters.add(future)
        try:
            approval = await future
        finally:
            waiters.discard(future)
            brain.last_waited[approval["id"]] = time.time()
            if not waiters:
                brain.waiting.pop(approval["id"], None)
    decisions = {"allowed": "always" if approval["lasting"] else "allow", "denied": "deny"}
    return {"decision": decisions.get(approval["state"], "none"), "reason": approval["reason"]}


def settle(brain: Brain, approval: Record, state: str, reason: str | None = None, by: Record | None = None,
            lasting: bool = False, terms: Record | None = None) -> Record:
    # With the terms in the same write: a window acts on the first event that says "allowed".
    settled = brain.store.update("approval", approval["id"], **(terms or {}), state=state, lasting=lasting, reason=reason, answered_by=by, answered_at=time.time())
    agent = brain.store.get("agent", approval["agent"])
    left = permissions(brain, approval["agent"])
    if agent and agent["state"] == "needs_you" and agent["state_source"] == "approval":
        if left:
            brain.store.update("agent", agent["id"], reason=left[0]["summary"])
        elif state == "expired":
            agents.set_state(brain, {**agent, "state": None}, "needs_you", "hook", reason=approval["summary"])
        elif approval["kind"] == "permission":
            agents.set_state(brain, agent, "working", "approval")
    # Only once it is on disk may the agent act on it.
    asyncio.get_running_loop().call_soon(_release, brain, approval["id"])
    return settled


def _release(brain: Brain, approval_id: str) -> None:
    approval = brain.store.get("approval", approval_id)
    if approval is None or approval["state"] == "pending":
        return
    for future in list(brain.waiting.get(approval_id, ())):
        if not future.done():
            future.set_result(approval)


def check_open(approval: Record) -> None:
    if approval["state"] != "pending":
        by = approval["answered_by"]
        raise Refused("already_answered", f"{approval['id']} is already {approval['state']}" + (f" (by {by['label']})" if by else ""), approval=approval)


def answer(brain: Brain, client: Record, approval: Record, decision: object, reason: str | None) -> Record:
    states = {"allow": "allowed", "always": "allowed", "deny": "denied"}
    if decision not in states:
        raise Refused("bad_request", "decision must be allow, always or deny")
    check_open(approval)
    if decision == "always" and not approval["can_always"]:
        raise Refused("unavailable", "this request offers no lasting rule; allow it once or deny it")
    if decision != "deny" and approval["is_cut"]:
        raise Refused("too_long_to_show", "this request is too long to show in full, so it can be allowed only in the maker's own terminal")
    with brain.store.change():
        settled = settle(brain, approval, states[str(decision)], reason, client, decision == "always")
        if approval["kind"] == "group":
            _answer_group(brain, settled)
    return settled


def withdraw(brain: Brain, agent_id: str, why: str, only: str | None = None, before: float | None = None, permissions_only: bool = False) -> None:
    """The question is moot: answered in the agent's own terminal, or the agent moved on."""
    for approval in pending(brain, agent_id):
        if only is not None and approval["tool_use_id"] != only or permissions_only and approval["kind"] != "permission":
            continue
        if before is None or approval["created_at"] < before:
            settle(brain, approval, "withdrawn", why)


def tick(brain: Brain, now: float) -> None:
    for approval in pending(brain):
        if approval["kind"] != "permission" or approval.get("keys"):
            continue
        last = max(brain.last_waited.get(approval["id"], 0), approval["created_at"], brain.started_at)
        if approval["expires_at"] and now >= approval["expires_at"]:
            settle(brain, approval, "expired", "nobody answered in time; the maker's own prompt is still open")
        elif approval["id"] not in brain.waiting and now - last > GRACE:
            settle(brain, approval, "withdrawn", "the maker no longer waits for an answer here")


# An agent asking for a group

def ask_group(brain: Brain, agent: Record, request_id: str, name: str, reason: str, helpers: int) -> Record:
    if groups.of_agent(brain, agent["id"]):
        raise Refused("already_grouped", "you are in a ring already")
    if agent["started_by"]:
        raise Refused("too_deep", "a helper can't lead a ring")
    if any(a["kind"] == "group" for a in pending(brain, agent["id"])):
        raise Refused("already_asked", "the user hasn't answered your last request yet")
    detail = {"name": name, "description": f"#{name}, up to {helpers} helpers: {reason}", "helpers": helpers}
    asked = new_record(brain, agent, "group", request_id, "request_group", detail, False, 86_400 if brain.config.actions else None)
    # With actions on, a no counts for a day and for the whole project, as for every other request.
    return brain.store.update("approval", asked["id"], action="group.lead", project=agent["project"], target=["new"]) if brain.config.actions else asked


def _answer_group(brain: Brain, approval: Record) -> None:
    agent = brain.store.get("agent", approval["agent"])
    if agent is None or not agents.is_live(agent):
        return
    current = groups.of_agent(brain, agent["id"])
    if approval["state"] == "allowed" and current:
        text = f"The user approved your ring, but you are in #{current['name']} by now, so it was not made."
    elif approval["state"] == "allowed":
        group = groups.create(brain, approval["detail"]["name"], [agent], agent, "owner_click", approval["detail"]["helpers"])
        text = f"The user approved your ring. You lead #{group['name']} and may start up to {group['limit']['helpers_max']} helpers with start_helper."
    else:
        text = "The user said no to your ring. Do the work yourself." + (f" They wrote: {approval['reason']}" if approval["reason"] else "")
    messages.create(brain, messages.TAKO, agent, text)
