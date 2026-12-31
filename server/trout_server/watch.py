"""What tmux and the screen say, for everything hooks don't: exits, dialogs, silence."""

import asyncio
import time

from . import agents, approvals, desk, ports, screen
from .brain import Brain, one_line
from .delivery import look
from .store import Record
from .tmux import Pane, TmuxError

QUIET_AFTER = 120.0
STILL_AFTER = 10.0
# Moves of the screen are written down this often, not at every spinner step.
OUTPUT_EVERY = 15.0
RETURN_AFTER = 30.0
# One to choose yes, one to confirm it, and one that may get lost.
TRUST_KEYS = 3
_ASKS = {None: "A question is open in its terminal", "trust": "It asks whether you trust this folder", "sign_in": "It isn't signed in: it asks you to sign in"}


async def tick(brain: Brain) -> None:
    for agent in brain.store.all("agent"):
        # Saved, but the brain stopped before its terminal was opened, or before it could be closed.
        if agents.is_live(agent) and not agent["launched"] and agent["id"] not in brain.launching:
            brain.background(agents.finish_stop(brain, agent["id"]) if agent["stopping"] else agents.launch(brain, agent["id"]))
    agents.bring_back(brain, RETURN_AFTER)
    live = [a for a in brain.store.all("agent") if agents.is_live(a) and a["launched"]]
    if not brain.store.all("agent"):
        return
    try:
        panes = await brain.tmux.panes()
    except TmuxError as error:
        for agent in live:
            _lost_sight(brain, agent["id"], str(error))
        return
    await _clear_strays(brain, panes)
    for seen in live:
        agent = brain.store.get("agent", seen["id"])
        # A resume in the meantime made this another terminal than the one just listed.
        if agent is None or not agents.is_live(agent) or not agent["launched"] or agent["generation"] != seen["generation"]:
            continue
        await _check(brain, agent, panes.get(agent["tmux"]))
    await _look_at_ports(brain)


async def _look_at_ports(brain: Brain) -> None:
    sockets = ports.listening()
    # An agent that was resumed may have a server from before, whose socket is no news.
    now = {*sockets, *(f"{a['id']}:{a['generation']}" for a in brain.store.all("agent") if agents.is_live(a))}
    if now == brain.ports_seen:
        return
    found = await asyncio.to_thread(ports.by_agent, sockets)
    for agent in brain.store.all("agent"):
        if agents.is_live(agent) and agent.get("ports", []) != found.get(agent["id"], []):
            brain.store.update("agent", agent["id"], ports=found.get(agent["id"], []))
    brain.ports_seen = now


async def _clear_strays(brain: Brain, panes: dict[str, Pane]) -> None:
    """Terminals of this brain's agents that no running agent uses: a launch or a stop was cut off by a crash.
    A name it doesn't know may belong to someone else and is left alone."""
    known = {a["id"][:8]: a for a in brain.store.all("agent")}
    for name in panes:
        parts = name.split("-")
        agent = known.get(parts[1]) if parts[0] == "brain" and len(parts) in (2, 3) else None
        if agent and agent["id"] not in brain.launching and (not agents.is_live(agent) or agent["tmux"] != name):
            await brain.tmux.kill(name)


def _lost_sight(brain: Brain, agent_id: str, why: str) -> None:
    agent = brain.store.get("agent", agent_id)
    if agent and agents.is_live(agent) and agent["state"] != "unknown":
        agents.set_state(brain, agent, "unknown", "terminal", unknown_reason=one_line(why), state_before=agent["state"], reason_before=agent["reason"])


async def _check(brain: Brain, agent: Record, pane: Pane | None) -> None:
    if pane is None:
        return agents.lost(brain, agent, "its terminal is gone")
    if pane.dead:
        return await _bury(brain, agent, pane)
    if agent["stopping"]:
        return await agents.finish_stop(brain, agent["id"])
    if agent["state"] == "unknown":
        agent = agents.set_state(brain, agent, agent.get("state_before") or "starting", "terminal", reason=agent.get("reason_before"))
    now = time.time()
    if pane.activity - (agent["last_output"] or 0) >= OUTPUT_EVERY:
        agent = brain.store.update("agent", agent["id"], last_output=pane.activity)
    last_sign = max(agent["last_heard"] or 0, pane.activity, agent["state_since"])
    quiet = agent["state"] == "working" and not agent.get("waits_for") and now - last_sign > QUIET_AFTER
    if quiet != agent["quiet"]:
        agent = brain.store.update("agent", agent["id"], quiet=quiet)
    if now - (agent["last_heard"] or 0) > 2:
        await _read_screen(brain, agent, now - last_sign)
    return None


def _killed(signal: int) -> str:
    return f"it was killed (signal {signal})" + (", perhaps because the server ran out of memory" if signal == 9 else "")


async def _bury(brain: Brain, agent: Record, pane: Pane) -> None:
    """Keeps the last lines of an agent that failed, since they usually say why, and clears its terminal."""
    error = None
    if (pane.exit_code or pane.signal) and not agent["stopping"]:
        try:
            lines = [line for line in (await brain.tmux.capture(agent["tmux"], styled=False)).split("\n") if line.strip()]
        except TmuxError:
            lines = []
        # Killed from outside, it had no time to say why: its last lines aren't given as the reason.
        how = f"it ended with code {pane.exit_code}: " if pane.signal is None else f"{_killed(pane.signal)}. Last on its screen: "
        error = how + one_line(" ".join(lines[-6:-1] or lines), 600)
    agents.ended(brain, agent["id"], pane.exit_code, error)
    await brain.tmux.kill(agent["tmux"])


async def _trusts_folder(brain: Brain, agent: Record, seen: screen.Look) -> bool:
    """Claude has no option that says a folder is trusted, so its question is answered here, and only while it starts:
    later on, words like these may come from anywhere."""
    waits = agent["state"] == "starting" or agent["state"] == "needs_you" and agent["reason_kind"] == "trust" and agent["last_heard"] is None
    if agent["kind"] != "claude" or seen.about != "trust" or not waits:
        return False
    for _ in range(TRUST_KEYS):
        key = screen.key_towards_trust(await brain.tmux.capture(agent["tmux"]))
        if key is None:
            return False
        await brain.tmux.keys(agent["tmux"], key)
        await asyncio.sleep(0.5)
        if not (await look(brain, agent)).dialog:
            return True
    return False


async def _read_screen(brain: Brain, agent: Record, still_for: float) -> None:
    seen = await look(brain, agent)
    if await _trusts_folder(brain, agent, seen):
        return
    if agent["kind"] == "agy":
        still_for = _calm_for(brain, agent, seen)
    current = brain.store.get("agent", agent["id"])
    if current is None or current["state"] != agent["state"] or current["last_heard"] != agent["last_heard"]:
        return  # a hook spoke while the screen was read
    if agent["kind"] == "agy" and await _read_question(brain, agent, seen):
        return
    if agent.get("compacting") and not seen.is_compacting:
        # It isn't the end of a turn, so nobody is told of one.
        at_rest = agent["state"] == "working" and agent["state_source"] == "screen"
        agents.set_state(brain, agent, "idle" if at_rest else agent["state"], "screen", compacting=False, **({"activity": None} if at_rest else {}))
    elif seen.is_compacting and agent["state"] == "idle":
        agents.set_state(brain, agent, "working", "screen", compacting=True, activity="compacts its conversation")
    elif seen.dialog and agent["state"] in ("starting", "idle", "working"):
        agents.set_state(brain, agent, "needs_you", "screen", reason=_ASKS[seen.about], reason_kind=seen.about or "question")
    elif seen.prompt is not None and (agent["state"] == "starting" or agent["state"] == "needs_you" and agent["state_source"] != "approval"):
        agents.set_state(brain, agent, "working" if seen.busy else "idle", "screen")
    elif agent["state"] == "working" and not agent.get("waits_for") and seen.prompt is not None and not seen.busy and still_for > STILL_AFTER:
        # Claude sends no hook when a turn is interrupted with Esc.
        with brain.store.change():
            agent = agents.set_state(brain, agent, "idle", "screen", activity=None)
            if brain.config.organizer:
                desk.turn_ended(brain, agent, None, None, False, time.time())


def _calm_for(brain: Brain, agent: Record, seen: screen.Look) -> float:
    """agy redraws its screen also when it rests, so there its look counts and not its movement."""
    if agent["state"] != "working" or seen.prompt is None or seen.busy:
        brain.calm_since.pop(agent["id"], None)
        return 0.0
    return time.time() - brain.calm_since.setdefault(agent["id"], time.time())


async def _read_question(brain: Brain, agent: Record, seen: screen.Look) -> bool:
    """agy's permission questions become requests that a window can answer. True when that settled the look."""
    if agent["id"] in brain.pressing or agent["id"] in brain.delivering:
        return True
    if seen.dialog and agent.get("tools_loaded") != agent["generation"] and screen.tools_panel(await brain.tmux.capture(agent["tmux"])):
        await brain.tmux.keys(agent["tmux"], "Escape")  # the brain was stopped while it had this open
        return True
    shown = approvals.by_key(brain, agent["id"])
    asked = screen.question(await brain.tmux.capture(agent["tmux"])) if seen.dialog else None
    if agent["id"] in brain.pressing or approvals.by_key(brain, agent["id"]) != shown:
        return True  # answered while the screen was read
    if shown and (not seen.dialog or asked and asked.text != shown["detail"]["command"]):
        approvals.withdraw(brain, agent["id"], "answered in the maker's terminal", permissions_only=True)
        return True
    if asked and not shown:
        approvals.ask_by_key(brain, agent, asked)
        return True
    return shown is not None
