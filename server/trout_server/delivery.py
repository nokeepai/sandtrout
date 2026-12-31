"""Typing a message into an agent's prompt, without ever sending somebody else's words.

The order matters more than the speed:
  1. The prompt is empty, no dialog is open, nobody scrolls. Otherwise wait.
  2. Save "typing", then paste.
  3. Look again until the prompt holds exactly this text. Anything else there: don't press Return.
  4. Save "submitting", look once more, press Return.
  5. The text has left the prompt: "delivered". The agent's own prompt hook makes it "read".
A crash between any two steps leaves a record that says which question to ask the screen.

What agents and Sandtrout wrote while an agent was busy goes in together, as one prompt: a turn for each would
cost far more than the messages are worth. The first of them carries the others, and all go through the same steps.
"""

import asyncio
import time

from . import agents, groups, messages, screen
from .brain import Brain
from .store import Record
from .tmux import TmuxError

READ_PATIENCE = 15.0
LAND_SECONDS = 4.0
LEAVE_SECONDS = 4.0
HOOK_PATIENCE = 5.0
# Not "needs_you": once its question is answered, the agent goes on with its turn.
AT_REST = ("idle", "failed")
RETRY_SECONDS = 1.0
# Codex draws its prompt first and may then ask whether it can trust the folder.
SETTLE_SECONDS = 4.0
# How long agy may take to start its MCP servers.
TOOLS_PATIENCE = 12.0
TOOLS_COMMAND = "/mcp"
# Together at most this many messages and characters in one prompt.
MOST_TOGETHER = 20
MOST_TOGETHER_LENGTH = 8000
QUESTION_OPENED = "a question opened in its terminal just as it was sent"


async def look(brain: Brain, agent: Record) -> screen.Look:
    scrolled = await brain.tmux.is_scrolled(agent["tmux"])
    return screen.read(await brain.tmux.capture(agent["tmux"]), agent["kind"], scrolled)


def _next(brain: Brain, agent: Record) -> Record | None:
    """The message to work on, or None. One at a time, in order; "now" may pass one that waits for a rest."""
    open_messages = messages.of_target(brain, agent["id"], *messages.OPEN)
    under_way = next((m for m in open_messages if m["state"] == "sending"), None)
    if under_way:
        return under_way
    recent = [m for m in messages.of_target(brain, agent["id"], "delivered") if time.time() - m["state_at"] < READ_PATIENCE]
    group = groups.of_agent(brain, agent["id"])
    paused = bool(group and group["paused"])
    # After a message just went in, the agent only looks idle: its turn hasn't been reported yet.
    at_rest = not recent and (agent["state"] in AT_REST or bool(agent.get("waits_for")))
    ready = [m for m in open_messages if (not paused or m["sender"]["kind"] == "client") and (at_rest or m["when"] == "now")]
    return next((m for m in ready if m["when"] == "now"), ready[0] if ready else None)


def _may_share(brain: Brain, message: Record) -> bool:
    """The owner's words get a turn of their own. So does a brief, or a lead's word: how that turn ends is reported."""
    return (message["sender"]["kind"] != "client" and message["when"] == "idle" and not message["from_lead"]
            and all(task["brief_message"] != message["id"] for task in brain.store.all("task")))


def _along(brain: Brain, first: Record) -> list[str]:
    """What waits right behind `first` and may share its turn. It ends at one that may not, so the order stays."""
    found: list[str] = []
    length = len(first["typed"])
    if not _may_share(brain, first):
        return found
    for message in messages.of_target(brain, first["target"], "queued"):
        if message["number"] <= first["number"]:
            continue
        length += len(message["typed"]) + 2
        if not _may_share(brain, message) or len(found) + 1 >= MOST_TOGETHER or length > MOST_TOGETHER_LENGTH:
            break
        found.append(message["id"])
    return found


def _carried(brain: Brain, message: Record) -> list[Record]:
    return [m for m in (brain.store.get("message", i) for i in message.get("carries") or ()) if m]


def _whole(brain: Brain, message: Record) -> str:
    """What is pasted: its own words and those of the messages it carries."""
    return "\n\n".join(m["typed"] for m in (message, *_carried(brain, message)))


def _move(brain: Brain, message: Record, state: str, reason: str | None = None, step: str | None = None) -> None:
    """The message and what it carries, except what the agent's hook has settled already."""
    with brain.store.change():
        for one in (message, *_carried(brain, message)):
            if one["state"] in messages.OPEN:
                messages.move(brain, one, state, reason, step)


def tick(brain: Brain) -> None:
    waiting = {m["target"] for m in brain.store.all("message") if m["state"] in messages.OPEN}
    for agent_id in waiting - brain.delivering:
        if time.monotonic() < brain.retry_at.get(agent_id, 0):
            continue
        agent = brain.store.get("agent", agent_id)
        if agent and agent["launched"] and not agent["stopping"] and agent["state"] in ("idle", "working", "needs_you", "failed"):
            if agent["last_heard"] is None and time.time() - agent["state_since"] < SETTLE_SECONDS:
                continue
            message = _next(brain, agent)
            if message is None and agent["state"] == "needs_you":
                for waits in messages.of_target(brain, agent_id, "queued"):
                    _hold(brain, waits["id"], "the maker has an open question; this goes in after its turn")
            if message:
                brain.delivering.add(agent_id)
                brain.background(_deliver(brain, agent, message))


async def _deliver(brain: Brain, agent: Record, message: Record) -> None:
    try:
        if agent["kind"] == "agy" and agent.get("tools_loaded") != agent["generation"]:
            await _load_tools(brain, agent)
        await _step(brain, agent, message)
    except TmuxError:
        _hold(brain, message["id"], "its terminal can't be reached")
    finally:
        brain.delivering.discard(agent["id"])


async def _load_tools(brain: Brain, agent: Record) -> None:
    """agy starts its MCP servers with its first turn, too late for that turn to have Sandtrout's tools.
    Its own /mcp panel starts them at once, so that is opened and closed before the first message."""
    async def panel() -> str | None:
        return screen.tools_panel(await brain.tmux.capture(agent["tmux"]))
    if await panel() is None:
        seen = await look(brain, agent)
        if seen.is_free:
            await brain.tmux.keys(agent["tmux"], "-l", TOOLS_COMMAND)
        elif seen.prompt != TOOLS_COMMAND or seen.scrolled:  # there already: the brain was stopped before Return
            return  # somebody is at it; the message waits for the same reason
        if not await _until(brain, agent, lambda now: now.prompt == TOOLS_COMMAND, LAND_SECONDS):
            return
        await brain.tmux.keys(agent["tmux"], "Enter")
    until = time.monotonic() + TOOLS_PATIENCE
    while await panel() != "settled" and time.monotonic() < until:
        await asyncio.sleep(0.3)
    if await panel():
        await brain.tmux.keys(agent["tmux"], "Escape")
        await _until(brain, agent, lambda now: now.is_free, LAND_SECONDS)
    # Also when it didn't work: agy has the tools from its second turn on.
    brain.store.update("agent", agent["id"], tools_loaded=agent["generation"])


def _hold(brain: Brain, message_id: str, why: str) -> None:
    message = brain.store.get("message", message_id)
    if message and message["state"] in messages.OPEN:
        brain.retry_at[message["target"]] = time.monotonic() + RETRY_SECONDS
        brain.store.update("message", message_id, reason=why)


def _is_still(brain: Brain, message: Record, state: str, step: str | None) -> bool:
    now = brain.store.get("message", message["id"])
    return now is not None and now["state"] == state and now["step"] == step


async def _step(brain: Brain, agent: Record, message: Record) -> None:
    seen, whole = await look(brain, agent), _whole(brain, message)
    if not _is_still(brain, message, message["state"], message["step"]):
        return None  # settled while the screen was read
    if message["step"] == "submitting":
        return await _after_return(brain, agent, message, seen)
    if message["step"] == "typing" and screen.shows(seen, whole) and not seen.scrolled:
        # Pasted before (or landed late): it only needs Return. Text that is there before anything was
        # pasted is never this message, however much it looks like it.
        return await _submit(brain, agent, message)
    if message["step"] == "typing" and seen.prompt == "" and not seen.dialog:
        return _emptied(brain, message)
    brain.emptied.pop(message["id"], None)
    why = _why_not(seen)
    if why:
        return _hold(brain, message["id"], why)
    if not _is_still(brain, message, "queued", None):
        return None  # taken back while the screen was read
    with brain.store.change():
        message = brain.store.update("message", message["id"], carries=_along(brain, message))
        _move(brain, message, "sending", step="typing")
    whole = _whole(brain, message)
    await brain.tmux.paste(agent["tmux"], whole)
    if await _until(brain, agent, lambda now: screen.shows(now, whole), LAND_SECONDS):
        return await _submit(brain, agent, message)
    return _hold(brain, message["id"], "someone is typing in the same prompt")


def _emptied(brain: Brain, message: Record) -> None:
    """The brain didn't press Return, but the text has left the prompt. Someone cleared it, or sent it
    together with words of their own: then the agent's hook says so in a moment."""
    now = brain.store.get("message", message["id"]) or message
    if now["overtaken"]:
        _move(brain, now, "uncertain", "someone typed in the same prompt and sent it, so the maker may have this only in part")
    elif time.time() - brain.emptied.setdefault(message["id"], time.time()) > HOOK_PATIENCE:
        _move(brain, now, "queued", "it was cleared from the prompt before it went in; it will be typed again")
    else:
        return
    brain.emptied.pop(message["id"], None)


def _why_not(seen: screen.Look) -> str | None:
    if seen.scrolled:
        return "someone is reading back in its terminal"
    if seen.dialog:
        return "a dialog is open in its terminal"
    if seen.prompt is None:
        return "its prompt isn't on the screen"
    return "there is an unsent draft in its prompt" if seen.prompt else None


async def _until(brain: Brain, agent: Record, done: object, seconds: float) -> bool:
    deadline = time.monotonic() + seconds
    while True:
        await asyncio.sleep(0.15)
        if done(await look(brain, agent)):  # type: ignore[operator]
            return True
        if time.monotonic() > deadline:
            return False


async def _submit(brain: Brain, agent: Record, message: Record) -> None:
    current = brain.store.get("message", message["id"])
    if current is None or current["state"] not in messages.OPEN:
        return
    whole = _whole(brain, current)
    _move(brain, current, "sending", step="submitting")
    # The save took a moment. This look and Return are as close together as they can be.
    seen = await look(brain, agent)
    if not screen.shows(seen, whole) or seen.scrolled or seen.dialog:
        if _is_still(brain, message, "sending", "submitting"):
            _move(brain, brain.store.get("message", message["id"]) or current, "sending", "the prompt changed just before Return", "typing")
        return
    await brain.tmux.keys(agent["tmux"], "Enter")
    for _ in range(3):
        if await _until(brain, agent, lambda now: now.prompt is not None and not screen.shows(now, whole), LEAVE_SECONDS):
            return _delivered(brain, message)
        seen = await look(brain, agent)
        if seen.prompt is None or seen.dialog:
            return _hold(brain, message["id"], QUESTION_OPENED)  # Return would answer it
        if screen.shows(seen, whole):
            # Still there, all of it: the CLI took Return as part of the paste.
            await brain.tmux.keys(agent["tmux"], "Enter")
    _hold(brain, message["id"], "Return was pressed, but the text is still in the prompt")


def _delivered(brain: Brain, message: Record) -> None:
    if _is_still(brain, message, "sending", "submitting"):
        _move(brain, brain.store.get("message", message["id"]) or message, "delivered")


async def _after_return(brain: Brain, agent: Record, message: Record, seen: screen.Look) -> None:
    """The brain stopped around pressing Return. Waiting hooks were read before this, so a message that
    arrived is `read` by now unless its hook is still coming."""
    if screen.shows(seen, _whole(brain, message)):
        return await _submit(brain, agent, message)
    if seen.prompt is None:
        return _hold(brain, message["id"], QUESTION_OPENED)
    if time.time() - max(brain.started_at, message["state_at"]) > READ_PATIENCE and _is_still(brain, message, "sending", "submitting"):
        _move(brain, brain.store.get("message", message["id"]) or message, "uncertain",
              "something came between just as it was sent, and the maker didn't confirm it")
