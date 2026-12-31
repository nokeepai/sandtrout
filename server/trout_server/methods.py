"""What windows and agents can ask for. Every changing command goes through `Brain.commit`."""

import time
from collections.abc import Awaitable, Callable
from pathlib import Path

from . import access, actions, agents, approvals, board, catalog, desk, facts, groups, history, memory, messages, names, plan, runs, screen, standup, transfer, waiting, work, worktrees
from .brain import Brain, age, one_line, slug, text_of
from .errors import Refused
from .store import Record
from .tmux import TmuxError

Method = Callable[[Brain, Record, Record], Awaitable[Record]]


def _commit(brain: Brain, client: Record, name: str, params: Record, change: Callable[[], Record]) -> Record:
    call = {"method": name, **{k: v for k, v in params.items() if k != "request_id"}}
    return brain.commit(client["id"], params.get("request_id"), call, change)


def _boolean(params: Record, key: str) -> bool:
    if not isinstance(params.get(key, False), bool):
        raise Refused("bad_request", f"{key} must be true or false")
    return params.get(key, False)


# Windows: agents

async def agent_start(brain: Brain, client: Record, params: Record) -> Record:
    if _boolean(params, "organizer") and params.get("cwd") is None:
        params = {**params, "cwd": str(desk.own_folder(brain))}
    cwd = agents.checked_folder(params)
    project, branch = await agents.project_of(cwd)

    def change() -> Record:
        record = agents.new_record(brain, params, cwd, project, branch, None)
        if params.get("conversation") is not None:  # one that began outside Sandtrout
            record |= {"conversation": agents.checked_name(params, "conversation"), "can_resume": True}
        if _boolean(params, "worktree"):
            record = worktrees.planned(record)
            if not record["worktree"]:
                raise Refused("no_repository", f"{cwd} is not in a git repository, so there can be no worktree")
        if _boolean(params, "organizer"):
            agents.check_organizer(brain)
            record |= {"organizer": True, "label": names.ORGANIZER, "keep": True}  # it comes back by itself after a restart
        agent = brain.store.put("agent", record)
        if params.get("group") is not None:
            groups.add(brain, groups.find(brain, params["group"]), agent)
        if params.get("task"):
            # A handoff is written by the app. As the user's own words it would stand in their chat with Naib.
            sender = messages.TAKO if agent.get("organizer") else client
            messages.create(brain, sender, agent, board.for_brief(brain, agent, text_of(params, "task", messages.MAX_MESSAGE) or ""))
        return {"agent": agent}
    answer = _commit(brain, client, "agent.start", params, change)
    brain.background(agents.launch(brain, answer["agent"]["id"]))
    return answer


async def agent_stop(brain: Brain, client: Record, params: Record) -> Record:
    answer = _commit(brain, client, "agent.stop", params, lambda: {"agent": agents.request_stop(brain, agents.find(brain, params.get("agent")))})
    brain.background(agents.finish_stop(brain, answer["agent"]["id"]))
    return answer


async def agent_resume(brain: Brain, client: Record, params: Record) -> Record:
    answer = _commit(brain, client, "agent.resume", params, lambda: {"agent": agents.request_resume(brain, agents.find(brain, params.get("agent")))})
    brain.background(agents.launch(brain, answer["agent"]["id"]))
    return answer


async def agent_close(brain: Brain, client: Record, params: Record) -> Record:
    """Takes an ended agent off the list. By id only: a label may by then be another agent's."""
    agent = brain.store.get("agent", str(params.get("agent")))
    if agent and (agents.is_live(agent) or agent["id"] in brain.closing):
        raise Refused("still_running", f"@{agent['label']} is still running; stop it first")
    outcome: Record = {}
    if agent:
        brain.closing.add(agent["id"])

    def change() -> Record:
        if agent is None:
            raise Refused("not_found", "no such maker")
        agents.forget(brain, agent, "closed")
        return {"removed": agent["id"], **outcome}
    try:
        outcome = await agents.put_away(brain, agent) if agent else {}
        return _commit(brain, client, "agent.close", params, change)
    finally:
        brain.closing.discard(str(params.get("agent")))


async def agent_restart(brain: Brain, client: Record, params: Record) -> Record:
    """The same agent on the same conversation, with another model, effort or mode if one is given."""
    answer = _commit(brain, client, "agent.restart", params, lambda: {"agent": agents.request_restart(brain, agents.find(brain, params.get("agent")), params)})
    brain.background(_restart(brain, answer["agent"]["id"]))
    return answer


async def _restart(brain: Brain, agent_id: str) -> None:
    await agents.finish_stop(brain, agent_id)
    await agents.launch(brain, agent_id)


async def agent_interrupt(brain: Brain, client: Record, params: Record) -> Record:
    interrupted, hard = None, _boolean(params, "hard")

    def change() -> Record:
        nonlocal interrupted
        agent = agents.find(brain, params.get("agent"))
        if not agents.is_in_turn(agent):
            raise Refused("not_running", f"@{agent['label']} isn't in a turn, so there is nothing to stop")
        interrupted = agent["id"]
        return {"agent": agent["id"]}
    answer = _commit(brain, client, "agent.interrupt", params, change)
    if interrupted:  # a repeat must not press again
        await agents.interrupt(brain, interrupted, hard)
    return answer


async def agent_closed(brain: Brain, client: Record, params: Record) -> Record:
    found = await history.closed(brain, history.checked_words(params), text_of(params, "project", 4000, required=False))
    return {"agents": found[:100], "more": max(0, len(found) - 100)}


async def agent_reopen(brain: Brain, client: Record, params: Record) -> Record:
    answer = _commit(brain, client, "agent.reopen", params, lambda: {"agent": history.reopen(brain, params.get("agent"))})
    brain.background(agents.launch(brain, answer["agent"]["id"]))
    return answer


def _wanted_paths(agent: Record, args: Record) -> Callable[[str], bool]:
    paths = args.get("paths") or []
    if not isinstance(paths, list) or not all(isinstance(p, str) for p in paths):
        raise Refused("bad_request", "paths is a list")
    chosen = [p for raw in paths if (p := board.normalized(raw, board.roots(agent)))]
    if paths and not chosen:
        raise Refused("bad_request", "none of these paths is in its project")
    return lambda path: not chosen or any(board.overlaps(c, path) for c in chosen)


async def _changes_of(agent: Record, args: Record) -> Record | None:
    if args.get("scope") not in (None, "branch", "uncommitted"):
        raise Refused("bad_request", "scope is branch or uncommitted")
    return await work.changes(agent, args.get("scope") == "uncommitted", _boolean(args, "patch"), _wanted_paths(agent, args))


async def agent_changes(brain: Brain, client: Record, params: Record) -> Record:
    return {"changes": await _changes_of(agents.find(brain, params.get("agent")), params)}


async def agent_work(brain: Brain, client: Record, params: Record) -> Record:
    """The few numbers for every card at once."""
    read = await work.read([a for a in brain.store.all("agent") if agents.is_live(a)])
    return {"work": {i: {"added": w.added, "removed": w.removed, "files": len(w.changed), "uncommitted": w.uncommitted} if w else None for i, w in read.items()}}


async def group_history(brain: Brain, client: Record, params: Record) -> Record:
    limit = params.get("limit", 100)
    if type(limit) is not int or not 1 <= limit <= 1000:
        raise Refused("bad_request", "limit must be between 1 and 1000")
    return {"history": history.of_group(brain, groups.find(brain, params.get("group")), limit)}


async def agent_rename(brain: Brain, client: Record, params: Record) -> Record:
    label = text_of(params, "label", 100) or ""
    return _commit(brain, client, "agent.rename", params, lambda: {"agent": agents.rename(brain, agents.find(brain, params.get("agent")), label)})


async def agent_read(brain: Brain, client: Record, params: Record) -> Record:
    agent, lines = agents.find(brain, params.get("agent")), params.get("lines", 60)
    if type(lines) is not int or not 1 <= lines <= 2000:
        raise Refused("bad_request", "lines must be between 1 and 2000")
    return {"agent": agent, "screen": await agents.screen_text(brain, agent, lines)}


async def agent_keys(brain: Brain, client: Record, params: Record) -> Record:
    keys, pressed_in = agents.checked_keys(params), None

    def change() -> Record:
        nonlocal pressed_in
        agent = agents.find(brain, params.get("agent"))
        if not agents.is_live(agent):
            raise Refused("not_running", f"@{agent['label']} has ended")
        pressed_in = agent["id"]
        brain.store.note("agent.keys", {"agent": agent["id"], "keys": params["keys"], "by": client})
        return {"pressed": params["keys"]}
    answer = _commit(brain, client, "agent.keys", params, change)
    if pressed_in:  # a repeat must not press them again
        await agents.press(brain, pressed_in, keys)
    return answer


async def _menu(brain: Brain, agent: Record) -> screen.Menu | None:
    if agent["state"] != "needs_you" or agent["kind"] == "agy":
        return None
    try:
        return screen.menu(await brain.tmux.capture(agent["tmux"]))
    except TmuxError:
        return None


async def agent_question(brain: Brain, client: Record, params: Record) -> Record:
    """What it asks in its terminal, when a number answers it."""
    asked = await _menu(brain, agents.find(brain, params.get("agent")))
    return {"question": asked and {"id": asked.id, "text": asked.text, "options": [{"key": k, "label": w, "detail": d or None} for k, w, d in asked.options]}}


async def agent_choose(brain: Brain, client: Record, params: Record) -> Record:
    """Picks a choice only while the question the owner saw is still the one on the screen."""
    agent, option, chosen_in = agents.find(brain, params.get("agent")), params.get("option"), None
    asked = await _menu(brain, agent)
    if asked is None or asked.id != params.get("question"):
        raise Refused("changed", "that question isn't on its screen any more, so nothing was chosen")
    if type(option) is not int or option not in [key for key, _, _ in asked.options]:
        raise Refused("bad_request", "option must be the number of one of its choices")

    def change() -> Record:
        nonlocal chosen_in
        chosen_in = agent["id"]
        brain.store.note("agent.keys", {"agent": agent["id"], "keys": [str(option)], "by": client})
        return {"chosen": option}
    answer = _commit(brain, client, "agent.choose", params, change)
    if chosen_in:  # a repeat must not press it again
        await agents.press(brain, chosen_in, [str(option)])
    return answer


# Windows: messages, approvals

def _writer(brain: Brain, client: Record, params: Record) -> Record:
    """A window may pass on the words of an agent that doesn't run here. They are then an agent's, not the owner's:
    the message names it, and it waits while a group is paused."""
    label = text_of(params, "written_by", 100, required=False)
    if not label:
        return client
    name = slug(label, "written_by")
    # The organizer runs here, so whoever has its name elsewhere is somebody else.
    if name in agents.ORGANIZERS_NAMES and brain.config.organizer:
        name = agents.label_for(brain, name)
    return {"kind": "agent", "id": None, "label": name}


async def message_send(brain: Brain, client: Record, params: Record) -> Record:
    if isinstance(params.get("to"), str) and params["to"].startswith("#"):
        return await group_post(brain, client, {**params, "group": params["to"]})
    text, when = text_of(params, "text", messages.MAX_MESSAGE) or "", params.get("when", "idle")
    return _commit(brain, client, "message.send", params,
                   lambda: {"message": messages.create(brain, _writer(brain, client, params), agents.find(brain, params.get("to")), text, when)})


async def message_cancel(brain: Brain, client: Record, params: Record) -> Record:
    def change() -> Record:
        message = brain.store.get("message", str(params.get("message")))
        if message is None:
            raise Refused("not_found", "no such message")
        return {"message": messages.cancel(brain, message)}
    return _commit(brain, client, "message.cancel", params, change)


async def approval_answer(brain: Brain, client: Record, params: Record) -> Record:
    reason, press = text_of(params, "reason", 1000, required=False), None
    asked = brain.store.get("approval", str(params.get("approval")))
    if asked and asked["kind"] == "action":
        actions.check_on(brain)
        return await actions.answer(brain, client, asked, {**params, "reason": reason})
    if asked:
        await approvals.check_still_asked(brain, asked)

    def change() -> Record:
        nonlocal press
        approval = brain.store.get("approval", str(params.get("approval")))
        if approval is None:
            raise Refused("not_found", "no such request")
        settled = approvals.answer(brain, client, approval, params.get("decision"), reason)
        press = settled if settled.get("keys") else None
        return {"approval": settled}
    answer = _commit(brain, client, "approval.answer", params, change)
    if press:  # a repeat must not press again
        await approvals.press_answer(brain, press)
    return answer


# Windows: groups

def _on_group(name: str, change: Callable[[Brain, Record, Record, Record], Record]) -> Method:
    async def method(brain: Brain, client: Record, params: Record) -> Record:
        return _commit(brain, client, name, params, lambda: change(brain, client, groups.find(brain, params.get("group")), params))
    return method


async def group_create(brain: Brain, client: Record, params: Record) -> Record:
    names = params.get("members")
    if not isinstance(names, list):
        raise Refused("bad_request", "members must be a list of makers")

    def change() -> Record:
        members = [agents.find(brain, name) for name in names]
        lead = agents.find(brain, params["lead"]) if params.get("lead") else None
        return {"group": groups.create(brain, text_of(params, "name", 100) or "", members, lead, "owner_click", params.get("helpers_max", groups.MOST_HELPERS))}
    return _commit(brain, client, "group.create", params, change)


def _delete(brain: Brain, client: Record, group: Record, params: Record) -> Record:
    board.group_deleted(brain, group)
    brain.store.remove("group", group["id"], "deleted")
    return {"removed": group["id"]}


def _pause(brain: Brain, client: Record, group: Record, params: Record) -> Record:
    return {"group": brain.store.update("group", group["id"], why="paused", paused=True, paused_reason=text_of(params, "reason", 500, required=False))}


def _unpause(brain: Brain, client: Record, group: Record, params: Record) -> Record:
    return {"group": brain.store.update("group", group["id"], why="unpaused", paused=False, paused_reason=None)}


def _set_lead(brain: Brain, client: Record, group: Record, params: Record) -> Record:
    lead = agents.find(brain, params["lead"]) if params.get("lead") else None
    return {"group": groups.set_lead(brain, group, lead)}


group_post = _on_group("group.post", lambda brain, client, group, params:
                       groups.post(brain, group, _writer(brain, client, params), text_of(params, "text", messages.MAX_MESSAGE) or "", params.get("when", "idle")))


async def board_read(brain: Brain, client: Record, params: Record) -> Record:
    return board.read(brain, params)


def _on_board(name: str, change: Callable[[Brain, Record, Record], Record]) -> Method:
    async def method(brain: Brain, client: Record, params: Record) -> Record:
        return _commit(brain, client, name, params, lambda: change(brain, client, params))
    return method


async def snapshot(brain: Brain, client: Record, params: Record) -> Record:
    everything = brain.store.snapshot()
    if brain.config.actions:
        return everything
    # Left from when actions were on: a window that doesn't know them mustn't take one for a permission.
    return {**everything, "approvals": [a for a in everything["approvals"] if a["kind"] != "action"]}


# Windows: actions

async def action_run(brain: Brain, client: Record, params: Record) -> Record:
    return await actions.run(brain, client, str(params.get("action")), params.get("fields") or {}, params.get("request_id"))


async def mac_take(brain: Brain, client: Record, params: Record) -> Record:
    actions.check_on(brain)
    return _commit(brain, client, "mac.take", params, lambda: {"approval": actions.take(brain, client, params.get("approval"))})


async def mac_finish(brain: Brain, client: Record, params: Record) -> Record:
    actions.check_on(brain)
    said = text_of(params, "text", messages.MAX_MESSAGE, required=False) or ""
    return _commit(brain, client, "mac.finish", params, lambda: {"approval": actions.finish(brain, client, params.get("approval"), params.get("worked"), said)})


async def settings_report(brain: Brain, client: Record, params: Record) -> Record:
    actions.check_on(brain)
    with brain.store.change():
        return catalog.report_settings(brain, params)


async def organizer_tool(brain: Brain, client: Record, params: Record) -> Record:
    """The owner's own use of the organizer's plan and memory: the same tools, no card."""
    _organizer_is_on(brain)
    name, arguments = params.get("name"), params.get("arguments") or {}
    if name not in ("standup", "recall", "plan", "remember") or not isinstance(arguments, dict):
        raise Refused("bad_request", "name is standup, recall, plan or remember, and arguments an object")
    if name == "standup":
        return {"text": await standup.tell(brain, arguments)}
    if name == "recall":
        return {"text": memory.recall(brain, arguments)}
    return _commit(brain, client, "organizer.tool", params, lambda: {
        "text": plan.command(brain, arguments, by_owner=True) if name == "plan" else memory.remember(brain, arguments)})


async def organizer_export(brain: Brain, client: Record, params: Record) -> Record:
    _organizer_is_on(brain)
    return transfer.export(brain)


async def organizer_import(brain: Brain, client: Record, params: Record) -> Record:
    _organizer_is_on(brain)
    if _boolean(params, "check"):
        return transfer.check(brain, params.get("data"), params.get("maps"))
    from .service import backup_now
    await backup_now(brain, "before-import")
    return transfer.take_in(brain, params.get("data"), params.get("maps"))


def _organizer_is_on(brain: Brain) -> None:
    if not brain.config.organizer:
        raise Refused("off", 'the organizer is off; "organizer": true in config.json turns it on')


# The command line on the server only

def _command_line_only(client: Record) -> None:
    if client["label"] != access.COMMAND_LINE:
        raise Refused("forbidden", f"windows are added and removed with {names.PROGRAM} on the server")


async def client_add(brain: Brain, client: Record, params: Record) -> Record:
    _command_line_only(client)
    name = slug(text_of(params, "name", 60) or "")
    return {"name": name, "token": access.add_client(brain, name)}


async def client_list(brain: Brain, client: Record, params: Record) -> Record:
    return {"clients": brain.store.clients()}


async def client_remove(brain: Brain, client: Record, params: Record) -> Record:
    _command_line_only(client)
    if params.get("name") == access.COMMAND_LINE:
        raise Refused("bad_request", "the command line can't remove itself")
    return {"removed": brain.store.remove_client(str(params.get("name")))}


async def backup(brain: Brain, client: Record, params: Record) -> Record:
    _command_line_only(client)
    from .service import backup_now
    return {"file": str(await backup_now(brain, "manual"))}


WINDOW: dict[str, Method] = {
    "snapshot": snapshot, "agent.start": agent_start, "agent.stop": agent_stop, "agent.resume": agent_resume, "agent.rename": agent_rename,
    "agent.close": agent_close, "agent.restart": agent_restart, "agent.interrupt": agent_interrupt, "agent.closed": agent_closed, "agent.reopen": agent_reopen,
    "agent.changes": agent_changes, "agent.work": agent_work, "group.history": group_history,
    "agent.read": agent_read, "agent.keys": agent_keys, "agent.question": agent_question, "agent.choose": agent_choose, "message.send": message_send, "message.cancel": message_cancel,
    "approval.answer": approval_answer, "group.create": group_create, "group.post": group_post,
    "group.add": _on_group("group.add", lambda b, c, g, p: {"group": groups.add(b, g, agents.find(b, p.get("agent")))}),
    "group.remove": _on_group("group.remove", lambda b, c, g, p: {"group": groups.remove(b, g, agents.find(b, p.get("agent"))["id"])}),
    "group.set_lead": _on_group("group.set_lead", _set_lead), "group.delete": _on_group("group.delete", _delete),
    "group.pause": _on_group("group.pause", _pause), "group.unpause": _on_group("group.unpause", _unpause),
    "board.read": board_read, "board.post": _on_board("board.post", board.owner_posts), "board.remove": _on_board("board.remove", board.owner_removes),
    "claim.release": _on_board("claim.release", board.owner_releases), "board.import": _on_board("board.import", board.owner_imports),
    "organizer.tool": organizer_tool, "organizer.export": organizer_export, "organizer.import": organizer_import,
    "action.run": action_run, "mac.take": mac_take, "mac.finish": mac_finish, "settings.report": settings_report,
    "agent.run": runs.method, "client.add": client_add, "client.list": client_list, "client.remove": client_remove, "backup": backup,
}


# Agents: the tools in agentside.py. None of them answers a request, starts anything outside the
# caller's own group, or says anything about an agent the caller can't see.

def _visible(brain: Brain, me: Record) -> list[Record]:
    if desk.is_organizer(me):
        return [a for a in brain.store.all("agent") if agents.is_live(a)]
    group = groups.of_agent(brain, me["id"])
    mine = set(group["members"]) if group else set()
    return [a for a in brain.store.all("agent") if agents.is_live(a) and (a["project"] == me["project"] or a["id"] in mine)]


def _see(brain: Brain, me: Record, name: object) -> Record:
    label = str(name or "").strip().lstrip("@").lower()
    seen = _visible(brain, me)
    found = next((a for a in seen if a["id"] == label), None) or agents.by_label(seen, label)
    if found is None:
        known = ", ".join("@" + a["label"] for a in _visible(brain, me) if a["id"] != me["id"])
        raise Refused("not_found", f"no maker named @{label[:40]}. Known: {known or 'none'}")
    return found


def _describe(brain: Brain, me: Record, agent: Record) -> str:
    group = groups.of_agent(brain, agent["id"])
    state = f"{agent['state']}{' (quiet)' if agent['quiet'] else ''}, last heard {age(agent['last_heard'])} ago"
    role = f" · {'leads' if group['lead'] == agent['id'] else 'in'} #{group['name']}" if group else ""
    is_private = desk.is_organizer(agent) and agent["id"] != me["id"]
    doing = f" · {agent['reason'] or agent['activity']}" if (agent["reason"] or agent["activity"]) and not is_private else ""
    says = f" · says: {agent['status']}" if agent.get("status") else ""
    held = board.held_by(brain, agent["id"])
    known = [facts.todos_text(agent), facts.tests_text(agent), facts.usage_text(agent)]
    says += "".join(f" · {fact}" for fact in known if fact) if not is_private else ""
    says += f" · claims: {one_line(', '.join(held), 200)}" if held else ""
    return f"@{agent['label']} [{agent['kind']}] {state}{role}{doing}{says}{' ← you' if agent['id'] == me['id'] else ''}"


def _where(agent: Record) -> str:
    ports = ", ".join(str(p["port"]) for p in agent.get("ports", ()))
    return f"{agent['cwd']}{' on ' + agent['branch'] if agent['branch'] else ''}{' · serves port ' + ports if ports else ''}"


async def tool_list_agents(brain: Brain, me: Record, args: Record) -> str:
    seen = _visible(brain, me)
    read, lines = await work.read(seen), []
    for agent in seen:
        done, same = read[agent["id"]], standup.same_files(agent, seen, read)
        facts_of = [_where(agent), done.text() if done else "changes not read", f"same files as {', '.join(same)}" if same else ""]
        lines.append(f"{_describe(brain, me, agent)}\n    {' · '.join(filter(None, facts_of))}")
    return "\n".join(lines)


def _group_of(brain: Brain, me: Record, name: str) -> Record:
    group = groups.find(brain, name) if me.get("organizer") else groups.of_agent(brain, me["id"])
    if group is None or not me.get("organizer") and group["name"] != name.lstrip("#").lower():
        raise Refused("not_found", "you can read only your own ring")
    return group


async def tool_read_agent(brain: Brain, me: Record, args: Record) -> str:
    if str(args.get("agent") or "").startswith("#"):
        return history.group_text(brain, _group_of(brain, me, args["agent"]))
    agent, lines = _see(brain, me, args.get("agent")), args.get("lines", 60)
    if type(lines) is not int or not 1 <= lines <= 500:
        raise Refused("bad_request", "lines must be between 1 and 500")
    if desk.is_organizer(agent) and agent["id"] != me["id"]:
        raise Refused("forbidden", f"what @{agent['label']} and the user say to each other is private. You can write to it with send_message")
    said = f"{_describe(brain, me, agent)}\n\n{_about_reply(agent)}:\n{agent['last_reply'] or '(none yet)'}"
    return said if _boolean(args, "last_reply") else f"{said}\n\nScreen:\n{await agents.screen_text(brain, agent, lines)}"


async def tool_session_history(brain: Brain, me: Record, args: Record) -> str:
    return await history.as_text(brain, history.checked_words(args), text_of(args, "project", 4000, required=False))


def _about_reply(agent: Record) -> str:
    said_at, began = agent.get("last_reply_at"), agent.get("turn_began_at")
    if not said_at:
        return "Last closing message"
    is_old = began and said_at < began  # also of a turn that was stopped or failed before it said anything
    return f"Last closing message, {age(said_at)} ago" + (", before its latest turn began" if is_old else "")


def tool_send_message(brain: Brain, me: Record, args: Record) -> str:
    text, to = text_of(args, "text", messages.MAX_MESSAGE) or "", str(args.get("to") or "")
    sender = {"kind": "agent", "id": me["id"], "label": me["label"]}
    group = groups.of_agent(brain, me["id"])
    if to.startswith("#"):
        if group is None or group["name"] != to.lstrip("#").lower():
            return _to_other_group(brain, me, sender, to.lstrip("#").lower(), text)
        return f"Queued for {len(groups.post(brain, group, sender, text, "now")['messages'])} makers in #{group['name']}."
    target = _see(brain, me, to)
    if target["id"] == me["id"]:
        raise Refused("bad_request", "that is you")
    leads = bool(group and target["id"] in group["members"] and me["id"] in (group["lead"], target["started_by"]))
    message = messages.create(brain, sender, target, text, "now", from_lead=leads)
    if desk.is_organizer(me):
        desk.wrote(brain, target, message)
    return f"{message['id']} is queued for @{target['label']}. It goes in as soon as their prompt is free, also in the middle of a turn."


def _to_other_group(brain: Brain, me: Record, sender: Record, name: str, text: str) -> str:
    """Another group, in any project, hears it through one agent. What is said here names groups and projects, nothing else of them."""
    group = groups.named_for(brain, me, name)
    target, project = groups.speaker(brain, group), groups.project_name(groups.project_of(brain, group))
    if target is None:
        raise Refused("nobody_there", f"nobody in #{group['name']} (project {project}) is running, so nothing was sent")
    mine = groups.of_agent(brain, me["id"])
    origin = f"{'in #' + mine['name'] if mine else 'in no ring'}, project {groups.project_name(me['project'])}"
    message = messages.create(brain, sender, target, text, "now", group, origin=origin)
    if desk.is_organizer(me):
        desk.wrote(brain, target, message)
    who = "its lead" if target["id"] == group["lead"] else "its first running member, as it has no running lead"
    return (f"{message['id']} is queued for @{target['label']} only, {who}: #{group['name']} (project {project}) isn't your ring. "
            "It goes in as soon as their prompt is free, also in the middle of a turn, unless their ring is paused.")


def tool_start_helper(brain: Brain, me: Record, args: Record) -> str:
    group = groups.may_start_helpers(brain, me)
    groups.check_room(brain, group, me)
    # Built from the few fields a lead may choose. It inherits the rest, its permission mode included.
    wanted = {"label": args.get("label"), "kind": args.get("kind") or me["kind"], "model": args.get("model"), "effort": args.get("effort")}
    if wanted["kind"] == me["kind"]:
        wanted |= {"mode": me["mode"], "args": me["args"], "model": args.get("model") or me["model"], "effort": args.get("effort") or me["effort"]}
    else:
        wanted["mode"] = "manual"
    record = agents.new_record(brain, wanted, Path(me["cwd"]), me["project"], me["branch"], me)
    record = worktrees.planned({**record, "counts_for": me.get("counts_for")})
    if args.get("base") is not None:
        if not record["worktree"]:
            raise Refused("no_repository", "this folder isn't a git repository, so there is no branch to start from")
        record["worktree_base"] = agents.checked_name(args, "base")
    helper = brain.store.put("agent", record)
    groups.add(brain, group, helper)
    task = text_of(args, "task", messages.MAX_MESSAGE) or ""
    messages.create(brain, {"kind": "agent", "id": me["id"], "label": me["label"]}, helper, board.for_brief(brain, helper, task), group=group, from_lead=True)
    where = (f"It works on branch {helper['branch']} in {helper['worktree']}, from {record.get('worktree_base') or 'your last commit'}: what you haven't committed isn't there. "
             "Merge its branch yourself." if helper["worktree"] else "This folder isn't a git repository, so it works in YOUR folder: give it files you don't touch.")
    return f"Started @{helper['label']}. {where} You get its closing words when it finishes; don't wait or poll."


def tool_stop_helper(brain: Brain, me: Record, args: Record) -> str:
    groups.may_start_helpers(brain, me)
    helper = _see(brain, me, args.get("agent"))
    if helper["started_by"] != me["id"]:
        raise Refused("forbidden", f"you didn't start @{helper['label']}, so only the user can stop it")
    agents.request_stop(brain, brain.store.update("agent", helper["id"], owes_lead=False))
    return f"@{helper['label']} is stopping."


def tool_request_group(brain: Brain, me: Record, args: Record) -> str:
    if brain.config.actions:
        actions.check_may_ask(brain, me, "group.lead", me["project"], ("new",))
    helpers = args.get("helpers", 3)
    if type(helpers) is not int or not 1 <= helpers <= groups.MOST_HELPERS:
        raise Refused("bad_request", f"helpers must be between 1 and {groups.MOST_HELPERS}")
    approvals.ask_group(brain, me, args["request_id"], slug(text_of(args, "name", 100) or ""), text_of(args, "reason", 1000) or "", helpers)
    return "Asked. You get a message with the user's answer. Go on with what you can do alone, or end your turn."


async def tool_wait_for(brain: Brain, me: Record, args: Record) -> str:
    return await waiting.wait_for(brain, me, [_see(brain, me, name) for name in waiting.targets(args)], args)


async def tool_agent_changes(brain: Brain, me: Record, args: Record) -> str:
    agent = _see(brain, me, args["terminal"]) if args.get("terminal") else me
    return work.as_text(agent, await _changes_of(agent, args))


def tool_task_result(brain: Brain, me: Record, args: Record) -> str:
    if args.get("status") not in ("done", "blocked", "question"):
        raise Refused("bad_request", "status is done, blocked or question")
    given = {"status": args["status"], "summary": text_of(args, "summary", 2000), "tests": text_of(args, "tests", 500, required=False), "at": time.time()}
    brain.store.update("agent", me["id"], result=given)
    return "Noted. It goes to whoever gave you the task when you end your turn, so end it now."


def tool_set_status(brain: Brain, me: Record, args: Record) -> str:
    if not isinstance(args.get("text"), str):
        raise Refused("bad_request", "text is missing")
    brain.store.update("agent", me["id"], status=one_line(args["text"], 140) or None)
    return "Shown on your card." if args["text"].strip() else "Cleared."


def tool_rename_terminal(brain: Brain, me: Record, args: Record) -> str:
    return f"You are @{agents.rename(brain, me, text_of(args, 'label', 100) or '', by_owner=False)['label']} now. The old name still finds you."


# The organizer's own

async def tool_standup(brain: Brain, me: Record, args: Record) -> str:
    return await standup.tell(brain, args)


async def tool_recall(brain: Brain, me: Record, args: Record) -> str:
    return memory.recall(brain, args)


def tool_plan(brain: Brain, me: Record, args: Record) -> str:
    return plan.command(brain, args, by_owner=False)


def tool_remember(brain: Brain, me: Record, args: Record) -> str:
    return memory.remember(brain, args)


def tool_watch_terminal(brain: Brain, me: Record, args: Record) -> str:
    return desk.watch(brain, _see(brain, me, args.get("terminal")), text_of(args, "note", 1000, required=False), _boolean(args, "repeat"))


ORGANIZER_ONLY = ("standup", "session_history", "recall", "plan", "remember", "watch_terminal")
READING = {"list_agents": tool_list_agents, "read_agent": tool_read_agent, "wait_for": tool_wait_for, "agent_changes": tool_agent_changes, "standup": tool_standup, "session_history": tool_session_history, "recall": tool_recall}
CHANGING: dict[str, Callable[[Brain, Record, Record], str]] = {
    "send_message": tool_send_message, "start_helper": tool_start_helper, "stop_helper": tool_stop_helper, "request_group": tool_request_group,
    "set_status": tool_set_status, "team_board": board.tool, "task_result": tool_task_result, "rename_terminal": tool_rename_terminal,
    "plan": tool_plan, "remember": tool_remember, "watch_terminal": tool_watch_terminal,
}


# Actions under a name of their own, and those that are tools already.
SHORTHANDS = {"leave_group": "group.leave", "rename_group": "group.rename", "invite_agents": "group.invite", "server_load": "server.load",
              "notify_user": "notify_user", "ask_chrome": "mac.chrome",
              "interrupt_agent": "agent.interrupt", "restart_agent": "agent.restart", "reopen_session": "agent.reopen"}
SAME_AS_TOOLS = {"group.lead": "request_group", "helper.start": "start_helper", "helper.stop": "stop_helper"}


async def _request_action(brain: Brain, me: Record, name: str, arguments: Record, request_id: str | None) -> Record:
    wanted, fields = (arguments.get("action"), arguments.get("fields") or {}) if name == "request_action" else (SHORTHANDS[name], arguments)
    if wanted in SAME_AS_TOOLS:
        actions.check_on(brain)
        given = {"agent" if wanted == "helper.stop" and k == "helper" else k: v for k, v in fields.items()} if isinstance(fields, dict) else None
        return await agent_tool(brain, me, {"name": SAME_AS_TOOLS[wanted], "arguments": given, "request_id": request_id})
    return {"text": await actions.ask(brain, me, str(wanted), fields, request_id)}


async def agent_tool(brain: Brain, me: Record, params: Record) -> Record:
    name, arguments = params.get("name"), params.get("arguments")
    if not isinstance(arguments, dict):
        raise Refused("bad_request", "arguments must be an object")
    if name in ORGANIZER_ONLY:
        _organizer_is_on(brain)
        if not desk.is_organizer(me):
            raise Refused("forbidden", "only the organizer has that tool")
    if name == "request_action" or name in SHORTHANDS:
        return await _request_action(brain, me, name, arguments, params.get("request_id"))
    if name in READING:
        return {"text": await READING[name](brain, me, arguments)}
    if name not in CHANGING:
        raise Refused("bad_request", "unknown tool")
    arguments = {**arguments, "request_id": params.get("request_id")}
    answer = brain.commit(me["id"], params.get("request_id"), {"tool": name, **arguments}, 
                          lambda: {"text": CHANGING[name](brain, me, arguments)})
    for agent in brain.store.all("agent"):
        if agent["state"] == "starting" and not agent["launched"] and agent["started_by"] == me["id"]:
            brain.background(agents.launch(brain, agent["id"]))
        elif agent["stopping"] and agents.is_live(agent) and agent["started_by"] == me["id"]:
            brain.background(agents.finish_stop(brain, agent["id"]))
    return answer
