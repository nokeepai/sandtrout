"""wait_for: an agent waits for others instead of looking again and again."""

import asyncio
import time
from collections import Counter

from . import agents, desk, messages
from .brain import Brain, age
from .errors import Refused
from .store import Record
from .tmux import TmuxError

MOST_TARGETS = 16
MOST_OPEN = 8
USUAL, LONGEST = 600, 1500
GOALS = ("done", "needs-input", "exited")
# As much of the terminal as is looked through for new lines.
LINES = 200


def _is_done(brain: Brain, me: Record, agent: Record, goal: str) -> bool:
    if agent["state"] == "exited":
        return True
    if goal == "exited":
        return False
    if goal == "needs-input":
        return agent["state"] == "needs_you"
    # What the caller sent it a moment ago comes first: until then it only looks free.
    unread = any(m["sender"].get("id") == me["id"] for m in messages.of_target(brain, agent["id"], "queued", "sending", "delivered"))
    return agent["state"] == "needs_you" or agent["state"] in ("idle", "failed") and not unread


def _is_private(me: Record, agent: Record) -> bool:
    """What the organizer and the owner say to each other is theirs: others get her state alone."""
    return desk.is_organizer(agent) and agent["id"] != me["id"]


def _outcome(me: Record, agent: Record) -> str:
    if _is_private(me, agent):
        return f"@{agent['label']} is {agent['state']}"
    said = {"needs_you": agent["reason"], "failed": agent["last_error"], "exited": agent["last_error"]}.get(agent["state"])
    word = "waits on the user" if agent["state"] == "needs_you" else f"is {agent['state']}"
    reply = f"\nLast closing message, {age(agent.get('last_reply_at'))} ago:\n{agent['last_reply']}" if agent["last_reply"] and agent["state"] != "needs_you" else ""
    return f"@{agent['label']} {word}{': ' + said if said else ''}{reply}"


async def _screen(brain: Brain, agent: Record) -> list[str]:
    try:
        return [line.rstrip() for line in (await agents.screen_text(brain, agent, LINES)).split("\n") if line.strip()]
    except (Refused, TmuxError):
        return []


async def _match(pattern: str, lines: list[str]) -> str | None:
    """In a process of its own: a pattern can take forever, and the brain has other things to do."""
    async def grep(kind: str) -> tuple[int, str]:
        process = await asyncio.create_subprocess_exec("grep", kind, "-i", "-m1", "-e", pattern, stdin=asyncio.subprocess.PIPE,
                                                       stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.DEVNULL)
        try:
            out, _ = await asyncio.wait_for(process.communicate("\n".join(lines).encode()), 2)
        except TimeoutError:
            raise Refused("bad_request", "that pattern takes too long; use a simpler one") from None
        finally:
            if process.returncode is None:
                process.kill()
                await process.wait()
        return process.returncode or 0, out.decode(errors="replace").strip()
    code, found = await grep("-P")
    if code > 1:  # not a regular expression, so it is meant as it stands
        code, found = await grep("-F")
    return found if code == 0 and found else None


async def _printed(brain: Brain, agent: Record, pattern: str, before: Counter[str]) -> str | None:
    now = Counter(await _screen(brain, agent))
    new = list((now - before).elements())
    return await _match(pattern, new) if new else None


def targets(args: Record) -> list[str]:
    several = args.get("terminals") or []
    if not isinstance(several, list) or not all(isinstance(name, str) for name in several):
        raise Refused("bad_request", "terminals is a list of labels")
    names = list(dict.fromkeys([*([str(args["terminal"])] if args.get("terminal") else []), *several]))
    if not 1 <= len(names) <= MOST_TARGETS:
        raise Refused("bad_request", f"say which makers, 1 to {MOST_TARGETS}")
    return names


def _checked(args: Record) -> tuple[str, bool, str | None, int]:
    goal, mode, pattern, timeout = args.get("until", "done"), args.get("mode", "all"), args.get("pattern"), args.get("timeout", USUAL)
    if goal not in GOALS or mode not in ("all", "any"):
        raise Refused("bad_request", f"until is one of {', '.join(GOALS)}, and mode is all or any")
    if pattern is not None and (not isinstance(pattern, str) or not 0 < len(pattern) <= 500 or "\n" in pattern):
        raise Refused("bad_request", "pattern is one line of at most 500 characters")
    if type(timeout) is not int or timeout < 1:
        raise Refused("bad_request", f"timeout is a number of seconds, up to {LONGEST}")
    return goal, mode == "any", pattern, min(timeout, LONGEST)


async def wait_for(brain: Brain, me: Record, targets: list[Record], args: Record) -> str:
    goal, is_any, pattern, timeout = _checked(args)
    if any(t["id"] == me["id"] for t in targets):
        raise Refused("bad_request", "that's you; wait for another maker")
    if pattern and (private := next((t for t in targets if _is_private(me, t)), None)):
        raise Refused("forbidden", f"what is on @{private['label']}'s screen is private; wait for it without a pattern")
    if brain.waits[me["id"]] >= MOST_OPEN:
        raise Refused("too_many", f"{MOST_OPEN} of your waits are still open")
    brain.waits[me["id"]] += 1
    try:
        return await _wait(brain, me, [t["id"] for t in targets], goal, is_any, pattern, timeout)
    finally:
        brain.waits[me["id"]] -= 1


async def _wait(brain: Brain, me: Record, order: list[str], goal: str, is_any: bool, pattern: str | None, timeout: int) -> str:
    deadline, found = time.monotonic() + timeout, {}
    labels = {agent_id: (brain.store.get("agent", agent_id) or {}).get("label", "?") for agent_id in order}
    before = {i: Counter(await _screen(brain, a)) for i in order if pattern and (a := brain.store.get("agent", i))}
    while True:
        for agent_id in order:
            agent = brain.store.get("agent", agent_id)
            if agent_id in found:
                continue
            if agent is None:
                found[agent_id] = f"@{labels[agent_id]} was closed"
            elif pattern and (line := await _printed(brain, agent, pattern, before[agent_id])):
                found[agent_id] = f"@{agent['label']} printed: {line[:500]}"
            elif pattern and agent["state"] == "exited":
                found[agent_id] = f"@{agent['label']} has exited; nothing more will print"
            elif not pattern and _is_done(brain, me, agent, goal):
                found[agent_id] = _outcome(me, agent)
        if len(found) == len(order) or is_any and found:
            return _answer(brain, me, order, found, None)
        if time.monotonic() >= deadline:
            return _answer(brain, me, order, found, timeout)
        await asyncio.sleep(1 if pattern else 0.3)


def _answer(brain: Brain, me: Record, order: list[str], found: dict[str, str], timed_out: int | None) -> str:
    def still(agent_id: str) -> str:
        agent = brain.store.get("agent", agent_id)
        if agent is None:
            return "it was closed"
        doing = f", {agent['activity']}" if agent["activity"] and not _is_private(me, agent) else ""
        return f"not yet: @{agent['label']} is {agent['state']}{doing}"
    lines = [found.get(i) or still(i) for i in order]
    late = f"Timed out after {timed_out} s. " if timed_out else ""
    return late + (lines[0] if len(order) == 1 else f"{len(found)} of {len(order)} done:\n" + "\n".join(lines))
