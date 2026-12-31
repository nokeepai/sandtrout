"""Groups, their lead, and what a lead hears from its helpers."""

import time
import uuid
from pathlib import Path

from . import agents, messages
from .brain import Brain, free_name, one_line, slug
from .errors import Refused
from .store import Record

MOST_HELPERS = 8
DEEPEST = 2  # a helper may start helpers; those may not
REPORT = 4000


def find(brain: Brain, name: object) -> Record:
    if not isinstance(name, str) or not name.strip("# "):
        raise Refused("bad_request", "say which ring")
    wanted = name.strip().lstrip("#").lower()
    for group in brain.store.all("group"):
        if group["id"] == name or group["name"] == wanted:
            return group
    raise Refused("not_found", f"no ring named #{wanted[:40]}")


def of_agent(brain: Brain, agent_id: str) -> Record | None:
    return next((g for g in brain.store.all("group") if agent_id in g["members"]), None)


def create(brain: Brain, name: str, members: list[Record], lead: Record | None, approved_by: str, helpers_max: int = MOST_HELPERS) -> Record:
    if not members:
        raise Refused("bad_request", "a ring needs at least one maker")
    if lead and lead["id"] not in [m["id"] for m in members]:
        raise Refused("bad_request", "the lead must be a member of the ring")
    if type(helpers_max) is not int or not 1 <= helpers_max <= 50:
        raise Refused("bad_request", "helpers_max must be between 1 and 50")
    with brain.store.change():
        for member in members:
            _leave(brain, member["id"])
        taken = {g["name"] for g in brain.store.all("group")}
        return brain.store.put("group", {
            "id": str(uuid.uuid4()), "name": free_name(slug(name), taken), "lead": lead["id"] if lead else None,
            "members": list(dict.fromkeys(m["id"] for m in members)), "limit": {"helpers_max": helpers_max, "usage": None},
            "paused": False, "paused_reason": None, "approved_by": approved_by, "created_at": time.time()})


def _leave(brain: Brain, agent_id: str) -> None:
    group = of_agent(brain, agent_id)
    if group:
        remove(brain, group, agent_id)


def add(brain: Brain, group: Record, agent: Record) -> Record:
    if agent["id"] in group["members"]:
        return group
    with brain.store.change():
        _leave(brain, agent["id"])
        return brain.store.update("group", group["id"], members=[*group["members"], agent["id"]])


def put_in(brain: Brain, name: str, members: list[Record]) -> None:
    """Into the group of that name, which is made if there is none."""
    group = next((g for g in brain.store.all("group") if g["name"] == name), None)
    if group is None:
        create(brain, name, members, None, "owner_click")
        return
    for agent in members:
        group = add(brain, group, agent)


def remove(brain: Brain, group: Record, agent_id: str) -> Record:
    if agent_id not in group["members"]:
        raise Refused("not_found", "that maker isn't in the ring")
    was_lead = group["lead"] == agent_id
    return brain.store.update("group", group["id"], why="lead_removed" if was_lead else None,
                              members=[m for m in group["members"] if m != agent_id], lead=None if was_lead else group["lead"])


def _members(brain: Brain, group: Record) -> list[Record]:
    """The lead first, then the others in their order."""
    found = [a for a in (brain.store.get("agent", m) for m in group["members"]) if a]
    return sorted(found, key=lambda a: a["id"] != group["lead"])


def speaker(brain: Brain, group: Record) -> Record | None:
    """Who hears for the group what comes from outside: its lead, or else its first running member."""
    return next((a for a in _members(brain, group) if agents.is_live(a)), None)


def project_of(brain: Brain, group: Record) -> str | None:
    """A group has no project of its own: it counts to the one of whoever hears for it."""
    told = speaker(brain, group) or next(iter(_members(brain, group)), None)
    return told["project"] if told else None


def project_name(project: str | None) -> str:
    """Never the path, which other projects needn't know. No colon: that is where a message's words begin."""
    return one_line(Path(project).name.replace(":", " "), 60) if project and Path(project).name else "unknown"


def named_for(brain: Brain, me: Record, name: str) -> Record:
    """The group `me` means by a name. One of its own project comes first; what that leaves open is refused, not guessed."""
    found = [g for g in brain.store.all("group") if g["name"] == name]
    if not found:
        raise Refused("not_found", f"no ring named #{name[:40]} on this server")
    near = [g for g in found if project_of(brain, g) == me["project"]] or found
    if len(near) > 1:
        choices = ", ".join(f"#{name} in project {project_name(project_of(brain, g))}" for g in near)
        raise Refused("ambiguous", f"several rings have that name: {choices}. Nothing was sent. Ask the user to rename one")
    return near[0]


def set_lead(brain: Brain, group: Record, lead: Record | None) -> Record:
    if lead and lead["id"] not in group["members"]:
        raise Refused("bad_request", "the lead must be a member of the ring")
    return brain.store.update("group", group["id"], why="handed_over", lead=lead["id"] if lead else None)


def post(brain: Brain, group: Record, sender: Record, text: str, when: str = "idle") -> Record:
    """One message per live member, each with its own state. The writer doesn't get its own."""
    targets = [a for a in (brain.store.get("agent", m) for m in group["members"]) if a and agents.is_live(a) and a["id"] != sender["id"]]
    if not targets:
        raise Refused("nobody_there", f"nobody else in #{group['name']} is running")
    post_id = str(uuid.uuid4())
    with brain.store.change():
        sent = [messages.create(brain, sender, a, text, when, group, post_id, from_lead=sender["id"] is not None and sender["id"] == group["lead"]) for a in targets]
    return {"post_id": post_id, "messages": [m["id"] for m in sent]}


# The lead

def led_by(brain: Brain, agent: Record) -> Record:
    group = of_agent(brain, agent["id"])
    if group is None or group["lead"] != agent["id"]:
        raise Refused("not_lead", "only the lead of a ring can do that. request_group asks the user for one")
    return group


def may_start_helpers(brain: Brain, agent: Record) -> Record:
    """The lead, and the helpers it started. All of them count against the one limit of the group."""
    group = of_agent(brain, agent["id"])
    if group is None or group["lead"] != agent["id"] and not agent["started_by"]:
        raise Refused("not_lead", "only the lead of a ring and its helpers can do that. request_group asks the user for a ring")
    return group


def running_helpers(brain: Brain, group: Record) -> list[Record]:
    """All that count against the number the owner allowed."""
    return [a for a in brain.store.all("agent") if a["started_by"] and (a["id"] in group["members"] or a.get("counts_for") == group["id"]) and a["id"] != group["lead"] and agents.is_live(a)]


def _whose_yes(brain: Brain, group: Record, starter: Record) -> list[Record]:
    """The groups whose number and pause hold for a helper of `starter`. It may sit in another group than the one the owner's yes was for."""
    if starter.get("counts_for"):
        allowed = brain.store.get("group", starter["counts_for"])
        if allowed:
            return [allowed] if allowed["id"] == group["id"] else [allowed, group]
    elif group["lead"]:
        return [group]
    raise Refused("not_lead", "nobody's yes covers helpers of yours. request_group asks the user for a ring")


def check_room(brain: Brain, group: Record, starter: Record, coming: int = 0) -> None:
    """`coming`: helpers that are about to start and have no record yet."""
    if starter["depth"] >= DEEPEST:
        raise Refused("too_deep", "you were started by a helper, so you can't start helpers of your own")
    for one in _whose_yes(brain, group, starter):
        if one["paused"]:
            raise Refused("paused", f"#{one['name']} is paused" + (f": {one['paused_reason']}" if one["paused_reason"] else ""))
        most = one["limit"]["helpers_max"]
        if len(running_helpers(brain, one)) + coming >= most:
            raise Refused("limit", f"#{one['name']} may have {most} helpers at a time and has them. Stop one of yours that is done, or do the task yourself")


def report(brain: Brain, helper: Record, outcome: str, text: str | None) -> None:
    """Tells whoever asked a helper for something how it ended, once: the agent that started it, or the lead."""
    if not helper["owes_lead"]:
        return
    if helper["worktree"]:
        text = f"{text or ''}\n(Its work is on branch {helper['branch']} in {helper['worktree']}; what it didn't commit is only there.)"
    brain.store.update("agent", helper["id"], owes_lead=False)
    group = of_agent(brain, helper["id"])
    starter = brain.store.get("agent", helper["started_by"]) if group and helper["started_by"] in group["members"] else None
    lead = starter if agents.is_live(starter) else brain.store.get("agent", group["lead"]) if group and group["lead"] else None
    if lead is None or not agents.is_live(lead) or lead["id"] == helper["id"]:
        return
    body = (text or "").strip()
    if len(body) > REPORT:
        body = body[:REPORT] + "\n[cut; read_agent shows its screen]"
    sender = {"kind": "agent", "id": helper["id"], "label": helper["label"]}
    messages.create(brain, sender, lead, f"{outcome}{': ' + body if body else '.'}", "now", group=group)


def member_ended(brain: Brain, agent: Record, error: str | None) -> None:
    group = of_agent(brain, agent["id"])
    if group is None:
        return
    if group["lead"] == agent["id"]:
        brain.store.update("group", group["id"], why="lead_exited", lead=None)
    else:
        report(brain, agent, "I ended before finishing", one_line(error, 500) if error else None)
