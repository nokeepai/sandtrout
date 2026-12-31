"""The table of actions: fields, level, and what each does.

`me` is the agent that asks, or None for the owner's own click. An agent sees and changes only its own
project; the organizer sees all and needs the same yes.
"""

import re
import zoneinfo
from collections.abc import Awaitable, Callable
from pathlib import Path

from . import actions, agents, board, desk, groups, history, load, messages, pages, schedules, worktrees
from .actions import Action, Asked
from .brain import Brain, Config, one_line, slug, text_of
from .errors import Refused
from .store import Record

Check = Callable[[str, object], object]
Work = Callable[[Brain, Record | None, Record], Awaitable[Record]]


# Fields

def text(limit: int, required: bool = True) -> Check:
    return lambda name, value: text_of({name: value}, name, limit, required)


def number(least: int, most: int, usual: int | None = None, required: bool = True) -> Check:
    def check(name: str, value: object) -> object:
        value = usual if value is None else value
        if value is None and not required:
            return None
        if type(value) is not int or not least <= value <= most:
            raise Refused("bad_request", f"{name} must be a whole number from {least} to {most}")
        return value
    return check


def texts(most: int, limit: int) -> Check:
    def check(name: str, value: object) -> object:
        if not isinstance(value, list) or not 1 <= len(value) <= most:
            raise Refused("bad_request", f"{name} must be a list of 1 to {most}")
        return list(dict.fromkeys(text_of({name: item}, name, limit) for item in value))
    return check


def one_of(*choices: str, required: bool = True) -> Check:
    def check(name: str, value: object) -> object:
        if value is None and not required:
            return None
        if value not in choices:
            raise Refused("bad_request", f"{name} must be one of {', '.join(choices)}")
        return value
    return check


def _time_of_day(value: Record) -> Record:
    """Checked before the card: the owner shouldn't say yes to a time the scheduler then refuses."""
    at, days, zone = value["at"], value["days"], value["zone"]
    if not isinstance(at, str) or not re.fullmatch(r"([01][0-9]|2[0-3]):[0-5][0-9]", at):
        raise Refused("bad_request", "at must be a time from 00:00 to 23:59")
    if not isinstance(days, list) or not days or any(day not in schedules.WEEK for day in days):
        raise Refused("bad_request", f"days must be a list of {', '.join(schedules.WEEK)}")
    if not isinstance(zone, str) or zone not in zoneinfo.available_timezones():
        raise Refused("bad_request", "zone must be a time zone such as Europe/Berlin")
    return {"at": at, "days": [day for day in schedules.WEEK if day in days], "zone": zone}


def _when(required: bool = True) -> Check:
    def check(name: str, value: object) -> object:
        if value is None and not required:
            return None
        if isinstance(value, dict) and set(value) == {"at", "days", "zone"}:
            return _time_of_day(value)
        if not isinstance(value, dict) or set(value) != {"every_minutes"}:
            raise Refused("bad_request", 'when must be {"every_minutes": N} or {"at": "09:00", "days": ["mon"], "zone": "Europe/Berlin"}')
        return {"every_minutes": number(1, 525_600)("every_minutes", value["every_minutes"])}
    return check


def _new_agents(name: str, value: object) -> object:
    if not isinstance(value, list) or not 1 <= len(value) <= groups.MOST_HELPERS or not all(isinstance(v, dict) for v in value):
        raise Refused("bad_request", f"{name} must be a list of 1 to {groups.MOST_HELPERS} objects with label, task and kind")
    checks = {"label": text(60), "task": text(messages.MAX_MESSAGE), "kind": one_of("claude", "codex", "agy", required=False)}
    if any(set(v) - set(checks) for v in value):
        raise Refused("bad_request", "a maker has label, task and kind")
    return [{key: found for key, check in checks.items() if (found := check(key, v.get(key))) is not None} for v in value]


REASON = text(500, required=False)
_NAME = re.compile(r"[a-z][a-z0-9_-]{0,47}")


# What is asked, without a yes about a thing that could change

def _simply(title: str) -> actions.Prepare:
    async def prepare(brain: Brain, me: Record | None, fields: Record) -> Asked:
        return Asked(fields, _project(me, fields), title)
    return prepare


def _project(me: Record | None, fields: Record) -> str:
    return str(fields.get("project") or (me["project"] if me else ""))


def _reading(work: Callable[[Brain, Record | None, Record], Record]) -> Work:
    async def reach(brain: Brain, me: Record | None, fields: Record) -> Record:
        return work(brain, me, fields)
    return reach


async def _named_project(me: Record | None, fields: Record) -> str:
    """The owner and the organizer say which project. Anybody else has one."""
    if me is not None and not me.get("organizer"):
        if fields.get("project", me["project"]) != me["project"]:
            raise Refused("not_yours", "you can do that only in your own project")
        return me["project"]
    if "project" not in fields:
        raise Refused("bad_request", "say which project: the full path of its folder")
    return (await agents.project_of(agents.checked_folder({"cwd": fields["project"]})))[0]


# Groups

def _group(brain: Brain, me: Record | None, fields: Record, for_lead: bool = True) -> Record:
    if "group" in fields and (me is None or me.get("organizer")):
        return groups.find(brain, fields["group"])
    if me is None:
        raise Refused("bad_request", "say which ring")
    group = groups.of_agent(brain, me["id"])
    if group is None or for_lead and group["lead"] != me["id"]:
        raise Refused("not_lead", "only the lead of a ring can do that. request_group asks the user for one")
    return group


def _list_groups(brain: Brain, me: Record | None, fields: Record) -> Record:
    def member(agent_id: str) -> Record | None:
        return brain.store.get("agent", agent_id)
    seen = [g for g in brain.store.all("group") if me is None or me.get("organizer") or me["id"] in g["members"]
            or any((a := member(m)) and a["project"] == me["project"] for m in g["members"])]
    lines = [f"#{g['name']}: " + ", ".join(f"@{a['label']}{' (lead)' if g['lead'] == a['id'] else ''}" for m in g["members"] if (a := member(m))) for g in seen]
    return {"text": "\n".join(lines) or "No rings.", "groups": seen}


def _rename_group(brain: Brain, me: Record | None, fields: Record) -> Record:
    group, wanted = _group(brain, me, fields), slug(fields["new_name"])
    if any(g["name"] == wanted and g["id"] != group["id"] for g in brain.store.all("group")):
        raise Refused("name_taken", f"there already is a ring #{wanted}")
    group = brain.store.update("group", group["id"], why="renamed", name=wanted)
    return {"text": f"Your ring is #{wanted} now.", "group": group}


def _leave_group(brain: Brain, me: Record | None, fields: Record) -> Record:
    if me is None:
        raise Refused("bad_request", "use group.remove")
    group = groups.of_agent(brain, me["id"])
    if group is None:
        raise Refused("not_found", "you are in no ring")
    if me["started_by"] and group["lead"] != me["id"]:
        # Outside the group it would still run, but no longer count against the number of helpers the owner allowed.
        raise Refused("forbidden", "a helper stays in its ring. End your turn when your task is done; your lead or the user can stop you")
    groups.remove(brain, group, me["id"])
    return {"text": f"You left #{group['name']}."}


def _invited(brain: Brain, me: Record | None, group: Record, name: str) -> Record:
    agent = agents.find(brain, name)
    seen = me is None or me.get("organizer") or agent["project"] == me["project"]
    if not seen or not agents.is_live(agent) or agent.get("organizer"):
        raise Refused("not_found", f"no maker named {name[:40]} that you can invite")
    if agent["id"] in group["members"]:
        raise Refused("bad_request", f"@{agent['label']} is in #{group['name']} already")
    return agent


async def _prepare_invite(brain: Brain, me: Record | None, fields: Record) -> Asked:
    group = _group(brain, me, fields)
    invited = [_invited(brain, me, group, name) for name in fields["agents"]]
    # By id: by the time of the yes a label may be another agent's.
    kept = {**fields, "group": group["id"], "agents": [a["id"] for a in invited]}
    now = {a["id"]: (g := groups.of_agent(brain, a["id"])) and g["id"] for a in invited}
    title = f"Let {', '.join('@' + a['label'] for a in invited)} join #{group['name']}?"
    return Asked(kept, me["project"] if me else invited[0]["project"], title, tuple(f"{group['id']}:{a['id']}" for a in invited), {"groups": now, "lead": group["lead"]})


def _invite(brain: Brain, me: Record | None, fields: Record) -> Record:
    group = groups.find(brain, fields["group"])
    joined = [_invited(brain, me, group, name) for name in fields["agents"]]
    lead = brain.store.get("agent", group["lead"]) if group["lead"] else None
    for agent in joined:
        group = groups.add(brain, group, agent)
        messages.create(brain, messages.TAKO, agent, f"The user put you in #{group['name']}{', led by @' + lead['label'] if lead else ''}. Go on with your work; its lead may write to you.")
    return {"text": f"In #{group['name']} now: {', '.join('@' + a['label'] for a in joined)}.", "group": group}


# Agents, for the owner and the organizer

async def _prepare_start(brain: Brain, me: Record | None, fields: Record) -> Asked:
    project, branch = await agents.project_of(agents.checked_folder({"cwd": fields["project"]}))
    names = ", ".join(f"@{agents.label_for(brain, slug(a['label'], 'label'))}" for a in fields["agents"])
    into = f" in #{slug(fields['group'].lstrip('#'))}" if "group" in fields else ""
    return Asked({**fields, "project": project}, project, f"Start {names}{into} in {project}?", ("new",), {"branch": branch})


def _start_agents(brain: Brain, me: Record | None, fields: Record) -> Record:
    started = []
    for wanted in fields["agents"]:
        kind = wanted.get("kind") or (me["kind"] if me else "claude")
        # As for any helper: the mode of whoever starts it, never more.
        like_me = {"mode": me["mode"], "args": me["args"], "model": me["model"]} if me and me["kind"] == kind else {"mode": "manual"} if me else {}
        record = {**agents.new_record(brain, {"label": wanted["label"], "kind": kind, **like_me}, Path(fields["project"]), fields["project"], None, me), "owes_lead": False}
        agent = brain.store.put("agent", worktrees.planned(record))
        started.append(agent)
    if "group" in fields:
        groups.put_in(brain, slug(fields["group"].lstrip("#")), started)
    sender = {"kind": "agent", "id": me["id"], "label": me["label"]} if me else messages.TAKO
    for agent, wanted in zip(started, fields["agents"], strict=True):
        message = messages.create(brain, sender, agent, board.for_brief(brain, agent, wanted["task"]))
        if me and brain.config.organizer:
            desk.wrote(brain, agent, message)  # it hears when they finish
    return {"text": f"Started {', '.join('@' + a['label'] for a in started)}, each in its own worktree where the folder is a git repository.", "agents": [a["id"] for a in started]}


async def _prepare_stop(brain: Brain, me: Record | None, fields: Record) -> Asked:
    agent = agents.find(brain, fields["agent"])
    if not agents.is_live(agent) or me and agent["id"] == me["id"]:
        raise Refused("bad_request", f"@{agent['label']} is you" if me and agent["id"] == me["id"] else f"@{agent['label']} has ended already")
    return Asked({**fields, "agent": agent["id"]}, agent["project"], f"Stop @{agent['label']}?", (agent["id"],), {"generation": agent["generation"]})


def _stop_agent(brain: Brain, me: Record | None, fields: Record) -> Record:
    return {"text": f"@{agents.request_stop(brain, agents.find(brain, fields['agent']))['label']} is stopping. Its folder stays."}


async def _prepare_restart(brain: Brain, me: Record | None, fields: Record) -> Asked:
    asked = await _prepare_stop(brain, me, fields)
    changed = ", ".join(f"{key} {fields[key]}" for key in ("model", "effort") if key in fields)
    label = asked.title.removeprefix("Stop ").removesuffix("?")
    return Asked(asked.fields, asked.project, f"Restart {label}{f' with {changed}' if changed else ''}? It goes on with its conversation.", asked.targets, asked.seen)


def _restart_agent(brain: Brain, me: Record | None, fields: Record) -> Record:
    agent = agents.request_restart(brain, agents.find(brain, fields["agent"]), {k: fields.get(k) for k in ("model", "effort")})
    return {"text": f"@{agent['label']} is restarting."}


async def _prepare_interrupt(brain: Brain, me: Record | None, fields: Record) -> Asked:
    asked = await _prepare_stop(brain, me, fields)
    agent = agents.find(brain, asked.fields["agent"])
    if not agents.is_in_turn(agent):
        raise Refused("bad_request", f"@{agent['label']} isn't in a turn, so there is nothing to stop")
    return Asked(asked.fields, asked.project, f"Stop the present turn of @{agent['label']}? It keeps running.", asked.targets, {**asked.seen, "turn": agent.get("turn_began_at")})


async def _interrupt_agent(brain: Brain, me: Record | None, fields: Record) -> Record:
    agent = agents.find(brain, fields["agent"])
    await agents.interrupt(brain, agent["id"], False)
    return {"text": f"@{agent['label']} was told to stop its turn. Its conversation stays."}


async def _prepare_reopen(brain: Brain, me: Record | None, fields: Record) -> Asked:
    past = history.find(brain, fields["agent"])
    return Asked({**fields, "agent": past["id"]}, past["project"], f"Open @{past['label']} again, on its conversation in {past['project']}?", (past["id"],), {"generation": past["generation"]})


def _reopen_agent(brain: Brain, me: Record | None, fields: Record) -> Record:
    agent = history.reopen(brain, fields["agent"])
    return {"text": f"@{agent['label']} is starting on its old conversation.", "agent": agent}


# Schedules

async def _prepare_schedule(brain: Brain, me: Record | None, fields: Record) -> Asked:
    if not _NAME.fullmatch(fields["name"]):
        raise Refused("bad_request", "name must be lower case letters, digits, - and _, and start with a letter")
    project = await _named_project(me, fields)
    schedules.in_home(project)
    if await schedules.exists(brain, fields["name"]):
        raise Refused("name_taken", f"there already is a schedule {fields['name']}")
    if not schedules.signed_in(brain.config, fields["kind"]):
        raise Refused("not_signed_in", f"{fields['kind']} isn't signed in on this server")
    title = f"Turn on \"{fields['name']}\", {schedules.when_text(fields['when'], fields['stop_after'])}?"
    return Asked({**fields, "project": project}, project, title, ("new",))


def _about_schedule(title: str, may_be_busy: bool = False) -> actions.Prepare:
    async def prepare(brain: Brain, me: Record | None, fields: Record) -> Asked:
        job, record = await schedules.look(brain, me, fields["name"])
        if "version" in fields:
            schedules.check_version(job, record, fields["version"])
        if schedules.is_busy(job) and not may_be_busy:
            raise Refused("running", f"{record['id']} runs or waits to run right now; try again when it is done")
        return Asked(fields, record["project"], title.format(name=record["id"]), (record["id"],), {"version": schedules.version_of(job, record), "enabled": job["enabled"]})
    return prepare


# Pages

async def _prepare_page(brain: Brain, me: Record | None, fields: Record) -> Asked:
    project = await _named_project(me, fields)
    return Asked({**fields, **({"project": project} if me is None else {})}, project, f"Make the page \"{fields['title']}\"?")


async def _prepare_pin(brain: Brain, me: Record | None, fields: Record) -> Asked:
    page = pages.find(brain, me, fields["page"])
    return Asked(fields, page["project"], f"Pin the page \"{page['title']}\"?", (page["id"],), {"title": page["title"]})


async def _prepare_data(brain: Brain, me: Record | None, fields: Record) -> Asked:
    page, known = pages.find(brain, me, fields["page"]), pages.sources(brain)
    missing = [name for name in fields["data"] if name not in known]
    if missing:
        raise Refused("no_source", f"the user has no data named {', '.join(missing)}. There is: {', '.join(known) or 'none'}")
    title = f"Let the page \"{page['title']}\" show {', '.join(fields['data'])}?"
    return Asked(fields, page["project"], title, tuple(f"{page['id']}:{name}" for name in fields["data"]), {"title": page["title"]})


# Settings: the app reports which can be asked for. What it doesn't report doesn't exist here.

def _settings(brain: Brain) -> list[Record]:
    reported = brain.store.get("app", "app")
    return reported["settings"] if reported else []


def _search_settings(brain: Brain, me: Record | None, fields: Record) -> Record:
    words = fields["words"].lower().split()
    found = [s for s in _settings(brain) if all(w in f"{s['key']} {s['name']} {s['about']} {s['words']}".lower() for w in words)][:20]
    lines = [f"{s['key']} = {s['value']} · {s['name']}: {s['about']}{' · one of ' + ', '.join(s['allowed']) if s['allowed'] else ''}" for s in found]
    return {"text": "\n".join(lines) or "No setting that can be asked for matches.", "settings": found}


async def _prepare_setting(brain: Brain, me: Record | None, fields: Record) -> Asked:
    setting = next((s for s in _settings(brain) if s["key"] == fields["key"]), None)
    if setting is None:
        raise Refused("not_found", "no such setting can be asked for; settings.search shows which")
    if setting["allowed"] and fields["value"] not in setting["allowed"] or fields["value"] == setting["value"]:
        raise Refused("bad_value", f"{setting['key']} is {setting['value']}" + (f" and can be {', '.join(setting['allowed'])}" if setting["allowed"] else ""))
    return Asked(fields, me["project"] if me else "", f"Change {setting['name']} from {setting['value']} to {fields['value']}?", (setting["key"],), {"value": setting["value"]})


def report_settings(brain: Brain, params: Record) -> Record:
    def items(key: str, most: int, limits: dict[str, int]) -> list[Record]:
        given = params.get(key) or []
        if not isinstance(given, list) or len(given) > most or not all(isinstance(g, dict) for g in given):
            raise Refused("bad_request", f"{key} must be a list of at most {most} objects")
        return [{name: one_line(str(g.get(name) if g.get(name) is not None else ""), limit) for name, limit in limits.items()} | (
            {"allowed": [str(a)[:200] for a in g.get("allowed") or []][:50]} if key == "settings" else {}) for g in given]
    settings = items("settings", 300, {"key": 60, "name": 100, "about": 300, "words": 300, "value": 200})
    sources = items("sources", 100, {"name": 60, "sample": 300})
    brain.store.put("app", {"id": "app", "settings": settings, "sources": sources})
    return {"settings": len(settings), "sources": len(sources)}


async def _prepare_notice(brain: Brain, me: Record | None, fields: Record) -> Asked:
    return Asked(fields, _project(me, fields), fields["text"])


async def _prepare_chrome(brain: Brain, me: Record | None, fields: Record) -> Asked:
    if me and any(a.get("action") == "mac.chrome" and a["agent"] == me["id"] and a["state"] == "allowed" and a["outcome"] in (None, "running") for a in brain.store.all("approval")):
        raise Refused("too_many", "one task for the user's Chrome at a time; wait for the answer")
    return Asked(fields, _project(me, fields), f"In your Chrome: {fields['task']}")


_SCHEDULE = {"name": text(48), "version": text(20), "reason": REASON}
_PAGE = {"title": text(80), "html": text(pages.MOST_BYTES * 2)}  # more than allowed, so too large gets its own answer

actions.CATALOG.update({
    "group.list": Action("does", {}, _simply("List the rings"), reach=_reading(_list_groups)),
    "group.rename": Action("does", {"new_name": text(60), "group": text(100, False)}, _simply("Rename the ring"), act=_rename_group),
    "group.leave": Action("does", {}, _simply("Leave the ring"), act=_leave_group),
    "group.invite": Action("asks", {"agents": texts(8, 100), "group": text(100, False), "reason": REASON}, _prepare_invite, act=_invite),
    "agent.start": Action("asks", {"project": text(4000), "group": text(60, False), "agents": _new_agents, "reason": REASON}, _prepare_start, act=_start_agents, organizer_only=True),
    "agent.stop": Action("asks", {"agent": text(100), "reason": REASON}, _prepare_stop, act=_stop_agent, organizer_only=True),
    "agent.restart": Action("asks", {"agent": text(100), "model": text(80, False), "effort": text(40, False), "reason": REASON}, _prepare_restart, act=_restart_agent, organizer_only=True),
    "agent.interrupt": Action("asks", {"agent": text(100), "reason": REASON}, _prepare_interrupt, reach=_interrupt_agent, once=True, organizer_only=True),
    "agent.reopen": Action("asks", {"agent": text(100), "reason": REASON}, _prepare_reopen, act=_reopen_agent, organizer_only=True),
    "schedule.list": Action("does", {}, _simply("List the schedules"), reach=schedules.listed),
    "schedule.result": Action("does", {"name": text(48)}, _simply("Read a schedule's result"), reach=schedules.result),
    "schedule.ask": Action("asks", {"name": text(48), "kind": one_of("claude", "codex"), "brief": text(messages.MAX_MESSAGE), "when": _when(), "stop_after": number(1, 60, 10),
                                    "project": text(4000, False), "reason": REASON}, _prepare_schedule, reach=schedules.create, once=True, look_back=schedules.was_created),
    "schedule.change": Action("asks", {**_SCHEDULE, "kind": one_of("claude", "codex", required=False), "brief": text(messages.MAX_MESSAGE, False), "when": _when(False),
                                       "stop_after": number(1, 60, required=False)}, _about_schedule("Change \"{name}\"?"), reach=schedules.change, once=True),
    "schedule.resume": Action("asks", _SCHEDULE, _about_schedule("Turn \"{name}\" on again?"), reach=schedules.resume, once=True),
    "schedule.run_now": Action("asks", _SCHEDULE, _about_schedule("Run \"{name}\" now?"), reach=schedules.run_now, once=True),
    "schedule.pause": Action("does", {"name": text(48)}, _simply("Pause a schedule"), reach=schedules.pause, once=True),
    "schedule.delete": Action("does", {"name": text(48)}, _simply("Delete a schedule"), reach=schedules.delete, once=True, owner_only=True),
    "page.list": Action("does", {}, _simply("List the pages"), reach=_reading(lambda b, me, f: pages.listed(b, me))),
    "page.read": Action("does", {"page": text(40), "version": number(1, 1_000_000, required=False)}, _simply("Read a page"), reach=_reading(pages.read)),
    "page.make": Action("does", {**_PAGE, "project": text(4000, False)}, _prepare_page, act=pages.make),
    "page.update": Action("does", {"page": text(40), "version": number(1, 1_000_000), **_PAGE, "title": text(80, False)}, _simply("Update a page"), act=pages.update),
    "page.pin": Action("asks", {"page": text(40), "reason": REASON}, _prepare_pin, act=pages.pin),
    "page.use_data": Action("asks", {"page": text(40), "data": texts(20, 60), "reason": REASON}, _prepare_data, act=pages.use_data),
    "page.unpin": Action("does", {"page": text(40)}, _simply("Unpin a page"), act=pages.unpin, owner_only=True),
    "page.drop_data": Action("does", {"page": text(40), "data": texts(20, 60)}, _simply("Take data back from a page"), act=pages.drop_data, owner_only=True),
    "page.delete": Action("does", {"page": text(40)}, _simply("Delete a page"), reach=pages.delete, once=True, owner_only=True),
    "server.load": Action("does", {}, _simply("Measure the server"), reach=lambda b, me, f: load.read(b, me)),
    "settings.search": Action("does", {"words": text(100)}, _simply("Search the settings"), reach=_reading(_search_settings)),
    "settings.change": Action("asks", {"key": text(60), "value": text(200), "reason": REASON}, _prepare_setting, runs_on="mac"),
    "mac.chrome": Action("does", {"task": text(2000)}, _prepare_chrome, runs_on="mac"),
    "notify_user": Action("does", {"text": text(1000)}, _prepare_notice, runs_on="mac"),
})
