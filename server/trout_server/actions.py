"""One set of actions for the owner, the organizer and agents.

Each is in the catalog with a level. "does" happens at once. "asks" becomes a card, and nothing happens
before the owner's yes. What a yes covers is stored and looked at again right before acting.
"""

import asyncio
import hashlib
import json
import time
from collections.abc import Awaitable, Callable, Coroutine
from dataclasses import dataclass
from typing import Any

from . import agents, approvals, messages
from .brain import Brain, log, one_line
from .errors import Refused
from .store import Record

DAY = 86_400.0
MOST_OPEN = 3
# How long a window may take over a request before nobody can say how it went.
PATIENCE = {"mac.chrome": 1800.0}
USUAL_PATIENCE = 120.0


@dataclass(frozen=True)
class Asked:
    """What somebody wants, checked against how things are now."""
    fields: Record
    project: str
    title: str
    # What a no counts for.
    targets: tuple[str, ...] = ()
    # The state of the thing that a yes is about. If it differs later, the yes doesn't count.
    seen: Any = None


Prepare = Callable[[Brain, Record | None, Record], Awaitable[Asked]]


@dataclass(frozen=True)
class Action:
    level: str
    fields: dict[str, Callable[[str, object], object]]
    prepare: Prepare
    # In the database's transaction, so it happens together with the answer.
    act: Callable[[Brain, Record | None, Record], Record] | None = None
    # Reaches outside the database: it can be cut off in the middle.
    reach: Callable[[Brain, Record | None, Record], Awaitable[Record]] | None = None
    # Doing it a second time would change something again.
    once: bool = False
    # After it was cut off: did it happen?
    look_back: Callable[[Brain, Record], Awaitable[bool]] | None = None
    runs_on: str = "brain"
    organizer_only: bool = False
    # Taking back what the owner allowed, or throwing it away: only their own click.
    owner_only: bool = False


CATALOG: dict[str, Action] = {}


def find(name: object, me: Record | None) -> Action:
    action = CATALOG.get(str(name))
    if action is None:
        known = [name for name, action in CATALOG.items() if me is None or not action.owner_only]
        raise Refused("bad_request", f"no action {str(name)[:60]}. There are: {', '.join(known)}")
    if action.owner_only and me is not None:
        raise Refused("forbidden", "only the user does that, in Sandtrout's window. Tell them if it should be done")
    if action.organizer_only and me is not None and not me.get("organizer"):
        raise Refused("forbidden", "only the organizer can ask for that. For helpers of your own, use request_group")
    return action


def check_on(brain: Brain) -> None:
    if not brain.config.actions:
        raise Refused("off", 'actions are off; "actions": true in config.json turns them on')


def checked(action: Action, given: object) -> Record:
    if not isinstance(given, dict):
        raise Refused("bad_request", "fields must be an object")
    unknown = set(given) - set(action.fields)
    if unknown:
        raise Refused("bad_request", f"unknown field {', '.join(sorted(unknown))}. It takes: {', '.join(action.fields) or 'nothing'}")
    values = {name: check(name, given.get(name)) for name, check in action.fields.items()}
    return {name: value for name, value in values.items() if value is not None}


def _digest(*parts: object) -> str:
    return hashlib.sha256(json.dumps(parts, sort_keys=True, ensure_ascii=False).encode()).hexdigest()


def _call(name: object, given: object) -> Record:
    # Only a fingerprint is kept of a call: a page's HTML would otherwise stay in the database for a month.
    return {"action": str(name), "hash": _digest(given)}


# Asking

async def _one_at_a_time(brain: Brain, caller: str, request_id: object, work: Callable[[], Coroutine[Any, Any, Record]]) -> Record:
    """A repeat that comes while the first still runs waits for it, and then gets its answer. What was begun
    also goes on when the connection it came from is gone."""
    key = (caller, str(request_id))
    while key in brain.acting:
        await asyncio.wait({brain.acting[key]})
    task = asyncio.create_task(work())
    brain.acting[key] = task

    def over(done: asyncio.Task[Record]) -> None:
        brain.acting.pop(key, None)
        if not done.cancelled():
            done.exception()  # its caller may be gone, and then nobody else would look
    task.add_done_callback(over)
    return await asyncio.shield(task)


async def ask(brain: Brain, me: Record, name: str, given: object, request_id: str | None) -> str:
    return (await _one_at_a_time(brain, me["id"], request_id, lambda: _ask(brain, me, name, given, request_id)))["text"]


async def _ask(brain: Brain, me: Record, name: str, given: object, request_id: str | None) -> Record:
    """An agent wants something. What it is told: the result, or that the owner was asked."""
    check_on(brain)
    call = _call(name, given)
    if isinstance(request_id, str) and (earlier := brain.store.answered(me["id"], request_id, call)):
        return earlier
    action = find(name, me)
    asked = await action.prepare(brain, me, checked(action, given))
    if action.level == "asks" or action.runs_on == "mac":
        return brain.commit(me["id"], request_id, call, lambda: {"text": _file(brain, me, name, action, asked)})
    return await _do(brain, me["id"], request_id, call, action, me, asked)


async def run(brain: Brain, client: Record, name: str, given: object, request_id: str | None) -> Record:
    return await _one_at_a_time(brain, client["id"], request_id, lambda: _run(brain, client, name, given, request_id))


async def _run(brain: Brain, client: Record, name: str, given: object, request_id: str | None) -> Record:
    """The owner's own click: no card."""
    check_on(brain)
    call = _call(name, given)
    if isinstance(request_id, str) and (earlier := brain.store.answered(client["id"], request_id, call)):
        return earlier
    action = find(name, None)
    if action.runs_on == "mac":
        raise Refused("bad_request", "the app does that itself")
    asked = await action.prepare(brain, None, checked(action, given))
    return await _do(brain, client["id"], request_id, call, action, None, asked)


async def _do(brain: Brain, caller: str, request_id: str | None, call: Record, action: Action, me: Record | None, asked: Asked) -> Record:
    if action.reach is None:
        assert action.act is not None
        act = action.act
        return brain.commit(caller, request_id, call, lambda: act(brain, me, asked.fields))
    if action.once:
        return await _do_once(brain, caller, brain.checked_id(request_id), call, action.reach(brain, me, asked.fields))
    result = await action.reach(brain, me, asked.fields)
    # A list, a page or a measurement is not worth remembering: a repeat reads it again.
    return brain.commit(caller, request_id, call, lambda: result) if len(json.dumps(result)) < 10_000 else result


async def _do_once(brain: Brain, caller: str, request_id: str, call: Record, work: Awaitable[Record]) -> Record:
    brain.store.begin_answer(caller, request_id, call)
    try:
        result = await work
    except Refused:
        brain.store.forget_begun(caller, request_id)  # it wasn't done
        raise
    with brain.store.change():
        brain.store.forget_begun(caller, request_id)
        return brain.commit(caller, request_id, call, lambda: result)


def check_may_ask(brain: Brain, me: Record, name: str, project: str, targets: tuple[str, ...]) -> None:
    """A no holds for a day, for every agent of the project: a helper or a new name doesn't get past it."""
    since = time.time() - DAY
    for earlier in brain.store.all("approval"):
        if (earlier["state"] == "denied" and earlier.get("action") == name and earlier.get("project") == project
                and earlier["answered_at"] > since and set(earlier["target"]) & set(targets)):
            said = f": {earlier['reason']}" if earlier["reason"] else ""
            raise Refused("declined", f"the user said no to this{said}. Don't ask again today; go on without it")
    if sum(a["kind"] != "permission" for a in approvals.pending(brain, me["id"])) >= MOST_OPEN:
        raise Refused("too_many", f"{MOST_OPEN} of your requests are still open. Wait for an answer")


def _waits_for_mac(brain: Brain, agent_id: str | None = None) -> list[Record]:
    return [a for a in brain.store.all("approval") if a["kind"] == "action" and a["runs_on"] == "mac" and a["state"] == "allowed"
            and a["outcome"] is None and agent_id in (None, a["agent"])]


def _file(brain: Brain, me: Record, name: str, action: Action, asked: Asked) -> str:
    if action.level == "does":
        if len(_waits_for_mac(brain, me["id"])) >= MOST_OPEN:
            raise Refused("too_many", f"{MOST_OPEN} of your requests still wait for the user's Mac")
        _card(brain, me, name, action, asked, state="allowed", answered_at=time.time())
        return "Passed on. It is shown when Sandtrout is open on the user's Mac." if name == "notify_user" else \
            "Asked. It waits for the user's Mac, and you get the answer as a message. Go on with something else, or end your turn."
    check_may_ask(brain, me, name, asked.project, asked.targets)
    same = _digest(name, asked.fields, asked.seen)
    if not any(a.get("hash") == same for a in approvals.pending(brain, me["id"])):
        _card(brain, me, name, action, asked)
    return "The user was asked. Nothing happens before their yes; you get a message with the answer. Go on with something else, or end your turn."


def _card(brain: Brain, me: Record, name: str, action: Action, asked: Asked, **more: object) -> Record:
    with brain.store.change():
        new = approvals.new_record(brain, me, "action", f"action-{brain.store.next_number('actions')}", name, asked.fields, False, DAY)
        return brain.store.put("approval", {**new, "summary": one_line(asked.title, 300), "action": name, "fields": asked.fields, "project": asked.project,
                                            "target": list(asked.targets), "seen": asked.seen, "hash": _digest(name, asked.fields, asked.seen),
                                            "runs_on": action.runs_on, "outcome": None, "outcome_text": None, "taken_by": None, "taken_at": None, **more})


# Answering

async def answer(brain: Brain, client: Record, approval: Record, params: Record) -> Record:
    call = {"method": "approval.answer", **{k: v for k, v in params.items() if k != "request_id"}}
    earlier = brain.store.answered(client["id"], str(params.get("request_id")), call)
    if earlier:
        return earlier
    decision, reason, changed = params.get("decision"), params.get("reason"), params.get("fields")

    def commit(change: Callable[[], Record]) -> Record:
        return brain.commit(client["id"], params.get("request_id"), call, lambda: {"approval": change()})
    if decision != "allow" or approval["state"] != "pending":
        return commit(lambda: _refuse(brain, client, approval["id"], decision, reason))
    action, me = CATALOG[approval["action"]], brain.store.get("agent", approval["agent"])
    fields = approval["fields"] if changed is None else checked(action, changed)
    try:
        asked = await action.prepare(brain, me, fields)
    except Refused as refusal:
        if changed is not None or refusal.code == "unavailable":
            raise  # the owner's own terms can't work, or it may work later: the card stays
        why = str(refusal)
        return commit(lambda: _moot(brain, approval["id"], why))
    if (asked.seen if changed is None else await _seen_now(brain, action, me, approval)) != approval["seen"]:
        return commit(lambda: _ask_again(brain, me or {}, approval["id"], action, asked))
    try:
        return commit(lambda: _agree(brain, client, approval["id"], action, asked, reason, True))
    except _Failed as failure:
        why = str(failure)
        return commit(lambda: _finish(brain, _agree(brain, client, approval["id"], action, asked, reason, False), "failed", why))


async def _seen_now(brain: Brain, action: Action, me: Record | None, approval: Record) -> Any:
    """With terms of the owner's own, what they saw is still the card: so that is what must not have changed."""
    try:
        return (await action.prepare(brain, me, approval["fields"])).seen
    except Refused as refusal:
        if refusal.code == "unavailable":
            raise
        return "gone"


class _Failed(Exception):
    """The action itself was refused, so what it began is rolled back."""


def _open(brain: Brain, approval_id: str) -> Record:
    approval = brain.store.get("approval", approval_id)
    if approval is None:
        raise Refused("not_found", "no such request")
    approvals.check_open(approval)
    return approval


def _refuse(brain: Brain, client: Record, approval_id: str, decision: object, reason: str | None) -> Record:
    settled = approvals.answer(brain, client, _open(brain, approval_id), decision, reason)
    _tell(brain, settled, f"The user said no to: {settled['summary']}{' They wrote: ' + settled['reason'] if settled['reason'] else ''} "
                          "Don't ask for it again today, and don't look for another way to it.")
    return settled


def _moot(brain: Brain, approval_id: str, why: str) -> Record:
    settled = approvals.settle(brain, _open(brain, approval_id), "withdrawn", f"it changed meanwhile: {why}")
    _tell(brain, settled, f"The user said yes, but it can't be done any more: {settled['summary']} ({why})")
    return settled


def _ask_again(brain: Brain, me: Record, approval_id: str, action: Action, asked: Asked) -> Record:
    old = approvals.settle(brain, _open(brain, approval_id), "withdrawn", "it changed meanwhile, so there is a new request")
    _card(brain, me, old["action"], action, asked)
    return old


def _agree(brain: Brain, client: Record, approval_id: str, action: Action, asked: Asked, reason: str | None, acting: bool) -> Record:
    before = _open(brain, approval_id)
    terms = {"fields": asked.fields, "fields_asked": before["fields"], "summary": one_line(asked.title, 300),
             "hash": _digest(before["action"], asked.fields, asked.seen)} if asked.fields != before["fields"] else None
    settled = approvals.settle(brain, before, "allowed", reason, client, terms=terms)
    if not acting or action.runs_on == "mac":
        return settled
    if action.act is None:
        # Written down first. If the brain is stopped now, it knows on its return that this may have happened.
        settled = brain.store.update("approval", approval_id, outcome="running")
        brain.background(_carry_out(brain, approval_id, action, asked.fields))
        return settled
    try:
        result = action.act(brain, brain.store.get("agent", settled["agent"]), asked.fields)
    except Refused as refusal:
        raise _Failed(str(refusal)) from None
    return _finish(brain, settled, "done", result["text"])


async def _carry_out(brain: Brain, approval_id: str, action: Action, fields: Record) -> None:
    approval = brain.store.get("approval", approval_id)
    if approval is None or approval["outcome"] != "running" or action.reach is None:
        return
    try:
        outcome, text = "done", (await action.reach(brain, brain.store.get("agent", approval["agent"]), fields))["text"]
    except Refused as refusal:
        outcome, text = "failed", str(refusal)
    except Exception:
        log.exception("%s failed", approval["action"])
        outcome, text = "uncertain", "it broke off, so look whether it worked"
    with brain.store.change():
        _finish(brain, approval, outcome, text)


def _finish(brain: Brain, approval: Record, outcome: str, text: str) -> Record:
    done = brain.store.update("approval", approval["id"], outcome=outcome, outcome_text=text[:messages.MAX_MESSAGE])
    if done["action"] == "notify_user":
        return done
    said = {"done": "Done", "failed": "It didn't work", "uncertain": "Nobody can say whether it worked"}[outcome]
    asked = "" if CATALOG[done["action"]].level == "does" else "The user said yes. "
    different = f" They changed the terms to: {json.dumps(done['fields'], ensure_ascii=False)[:1500]}" if done.get("fields_asked") else ""
    _tell(brain, done, f"{asked}{said}: {done['summary']}{different}\n{text}")
    return done


def _tell(brain: Brain, approval: Record, text: str) -> None:
    agent = brain.store.get("agent", approval["agent"])
    if agents.is_live(agent):
        messages.create(brain, messages.TAKO, agent, text if len(text) <= 7500 else text[:7500] + "\n[cut]")


# What only the app on the owner's Mac can do

def take(brain: Brain, client: Record, approval_id: object) -> Record:
    approval = brain.store.get("approval", str(approval_id))
    if approval is None or approval not in _waits_for_mac(brain):
        raise Refused("too_late", "that request isn't waiting for a window")
    if approval["action"] == "settings.change" and approval["answered_by"]["id"] != client["id"]:
        raise Refused("forbidden", "the window that said yes changes the setting")
    return brain.store.update("approval", approval["id"], outcome="running", taken_by=client, taken_at=time.time())


def finish(brain: Brain, client: Record, approval_id: object, worked: object, text: str) -> Record:
    approval = brain.store.get("approval", str(approval_id))
    if approval is None or approval.get("taken_by") is None or approval["taken_by"]["id"] != client["id"]:
        raise Refused("not_found", "you didn't take that request")
    if not isinstance(worked, bool):
        raise Refused("bad_request", "worked must be true or false")
    if approval["outcome"] not in ("running", "uncertain"):  # after "uncertain", a late word still helps
        raise Refused("already_answered", f"that request is already {approval['outcome']}", approval=approval)
    return _finish(brain, approval, "done" if worked else "failed", text)


# Time passing

def tick(brain: Brain, now: float) -> None:
    for approval in brain.store.all("approval"):
        if approval["kind"] == "permission":
            continue
        if approval["state"] == "pending" and approval["expires_at"] and now >= approval["expires_at"]:
            with brain.store.change():
                approvals.settle(brain, approval, "expired", "nobody answered for a day")
                _tell(brain, approval, f"The user didn't answer for a day: {approval['summary']} That is not a no. Ask again if you still need it.")
        elif approval["kind"] == "action" and approval["state"] == "allowed" and approval["runs_on"] == "mac":
            _watch_mac(brain, approval, now)


def _watch_mac(brain: Brain, approval: Record, now: float) -> None:
    with brain.store.change():
        if approval["outcome"] == "running" and now - approval["taken_at"] > PATIENCE.get(approval["action"], USUAL_PATIENCE):
            _finish(brain, approval, "uncertain", "the Mac didn't say how it went")
        elif approval["outcome"] is None and now >= max(approval["expires_at"], (approval["answered_at"] or 0) + (DAY if CATALOG[approval["action"]].level == "asks" else 0)):
            _finish(brain, approval, "failed", "Sandtrout wasn't open on the user's Mac for a day")
        elif approval["outcome"] is None and approval["action"] == "mac.chrome" and not agents.is_live(brain.store.get("agent", approval["agent"])):
            _finish(brain, approval, "failed", "the maker that asked has ended")


async def recover(brain: Brain) -> None:
    """The brain was stopped while it acted. It looks at the real state, and never does it again by itself."""
    for approval in brain.store.all("approval"):
        if approval["kind"] != "action" or approval["runs_on"] != "brain" or approval["outcome"] != "running":
            continue
        look_back = CATALOG[approval["action"]].look_back
        try:
            happened = await look_back(brain, approval["fields"]) if look_back else False
        except Refused:
            happened = False
        with brain.store.change():
            _finish(brain, approval, *(("done", "it had worked") if happened else ("uncertain", "the brain was stopped in the middle, so look whether it worked")))
