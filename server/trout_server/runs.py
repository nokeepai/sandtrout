"""`trout-server run`: one agent, one brief, one turn. The command waits for its end, so a scheduler sees how it went.

The agent belongs to the command. If the command goes away, because it was stopped or took too long, the
agent is stopped too. Across a restart of the brain the command asks again under the same id.
"""

import asyncio
import time

from . import access, agents, messages, names
from .brain import Brain, text_of
from .errors import Refused
from .store import Record

# How long a command may be away, as while the brain restarts, before its agent is stopped.
AWAY = 15.0


def begin(brain: Brain, client: Record, params: Record, project: str, branch: str | None) -> Record:
    cwd = agents.checked_folder(params)
    brief = text_of(params, "task", messages.MAX_MESSAGE) or ""
    known = [a for a in brain.store.all("agent") if a["project"] == project]
    record = {**agents.new_record(brain, params, cwd, project, branch, None), "run": params.get("label")}
    for old in known:
        if old.get("run") == record["run"] and not agents.is_live(old):
            agents.forget(brain, old, "a newer run")
    agent = brain.store.put("agent", record)
    task = messages.create(brain, client, agent, brief)
    return {"agent": agent["id"], "message": task["id"]}


def _outcome(brain: Brain, agent_id: str, message_id: str) -> Record | None:
    """None while it isn't over."""
    agent, task = brain.store.get("agent", agent_id), brain.store.get("message", message_id)
    if agent is None or not agents.is_live(agent):
        return {"worked": False, "text": f"the maker ended before it was done: {agent['last_error'] or 'it was stopped'}" if agent else "the maker is gone"}
    if task is None or task["state"] in ("refused", "cancelled", "uncertain"):
        return {"worked": False, "text": f"the brief didn't arrive: {task['reason'] if task else 'it is gone'}"}
    if task["state"] != "read" or agent["state"] not in ("idle", "failed"):
        return None
    if agent["state"] == "failed":
        return {"worked": False, "text": f"its turn failed: {agent['last_error']}"}
    return {"worked": True, "text": agent["last_reply"]} if agent["last_reply"] else {"worked": False, "text": "its turn ended without a word"}


async def follow(brain: Brain, begun: Record) -> Record:
    agent_id = begun["agent"]
    while (outcome := _outcome(brain, agent_id, begun["message"])) is None:
        brain.attended[agent_id] = time.time()
        await asyncio.sleep(0.3)
    stop(brain, agent_id)
    return outcome


def stop(brain: Brain, agent_id: str) -> None:
    agent = brain.store.get("agent", agent_id)
    if agents.is_live(agent) and agent:
        agents.request_stop(brain, agent)
        brain.background(agents.finish_stop(brain, agent_id))


def tick(brain: Brain, now: float) -> None:
    for agent in brain.store.all("agent"):
        if agent.get("run") and agents.is_live(agent) and not agent["stopping"] and now - max(brain.attended.get(agent["id"], 0), brain.started_at) > AWAY:
            stop(brain, agent["id"])


async def method(brain: Brain, client: Record, params: Record) -> Record:
    if client["label"] != access.COMMAND_LINE:
        raise Refused("forbidden", f"only {names.PROGRAM} run on the server does that")
    project, branch = await agents.project_of(agents.checked_folder(params))
    call = {"method": "agent.run", **{k: v for k, v in params.items() if k != "request_id"}}
    begun = brain.commit(client["id"], params.get("request_id"), call, lambda: begin(brain, client, params, project, branch))
    brain.attended[begun["agent"]] = time.time()
    brain.background(agents.launch(brain, begun["agent"]))
    return await follow(brain, begun)
