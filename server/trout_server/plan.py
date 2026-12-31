"""The organizer's task board: who does what, after what.

It moves by itself. When a task's dependencies are done its owner gets the brief, or an agent is
started for it. A task ends on its owner's word ("TASK t1: done"), never on the mere end of a turn:
that may be a question, the user's own prompt, or a pause halfway. The rules are the Mac app's.
"""

import re
import time
from pathlib import Path

from . import agents, board, desk, groups, messages, worktrees
from .brain import Brain, one_line, slug
from .errors import Refused
from .store import Record
from .tmux import TmuxError

MOST_TASKS = 40
MOST_BRIEF = 7500  # with the request below it must fit in one message
STATUSES = ("todo", "running", "done", "failed", "blocked")
_MARKS = " \t*_`>#-."
LOOK_AGAIN = 30.0  # seconds, after a draft was seen
MAKES_ROOM = "a finished helper is stopped first, to make room"


def request(task_id: str) -> str:
    return (f' When this task is finished, end your reply with the line "TASK {task_id}: done"; '
            f'if you can\'t finish it, with "TASK {task_id}: blocked: <why>".')


def result(reply: str | None, task_id: str) -> tuple[str, str] | None:
    """What the last such line in the reply says, with or without Markdown around it."""
    head = f"task {task_id}:".lower()
    for line in reversed((reply or "").splitlines()):
        text = line.strip(_MARKS)
        if not text.lower().startswith(head):
            continue
        word = text[len(head):].strip()
        word = re.sub(r"[*`]", "", word).strip()  # TASK a: **done**
        # "done, all tests pass" is done; "done except the tests" isn't.
        if word.lower().startswith("done") and not word[4:].lstrip()[:1].isalpha():
            return "done", ""
        if word.lower().startswith("blocked"):
            return "blocked", word[len("blocked"):].strip(" :") or "it gave no reason"
        return None
    return None


def is_settled_by(brain: Brain, agent: Record, reply: str | None) -> bool:
    """The agent said how a task of its ended, whatever else it left running."""
    return any(result(reply, t["id"]) for t in running_on(brain, agent["id"]))


def tag(raw: object) -> str:
    return re.sub(r"[^\w.-]", "-", str(raw or "").strip().lower().removeprefix("@"))[:60]


def tasks(brain: Brain) -> list[Record]:
    return sorted(brain.store.all("task"), key=lambda t: t["number"])


def running_on(brain: Brain, agent_id: str) -> list[Record]:
    return [t for t in tasks(brain) if t["owner"] == agent_id and t["status"] == "running"]


def _owner(brain: Brain, task: Record) -> Record | None:
    """The live agent that does it, by id or, when none was there yet, by label."""
    found = brain.store.get("agent", task["owner"]) if task["owner"] else None
    if not agents.is_live(found):
        found = agents.by_label([a for a in brain.store.all("agent") if agents.is_live(a)], task["owner_label"])
    return None if found is None or desk.is_organizer(found) else found


def running_owner(brain: Brain, name: object) -> Record | None:
    """The live agent with this label, as the owner of a task that comes from elsewhere."""
    return _owner(brain, {"owner": None, "owner_label": tag(name)}) if isinstance(name, str) and name else None


def _label(brain: Brain, task: Record) -> str | None:
    owner = brain.store.get("agent", task["owner"]) if task["owner"] else None
    return owner["label"] if owner else task["owner_label"]


def _open_deps(brain: Brain, task: Record) -> list[str]:
    return [d for d in task["deps"] if (brain.store.get("task", d) or {}).get("status") != "done"]


def _set(brain: Brain, task: Record, status: str, **fields: object) -> Record:
    if status != task["status"]:
        fields |= {"status": status, "status_at": time.time()}
    return brain.store.update("task", task["id"], **fields)


# Showing it

def describe(brain: Brain) -> str:
    board = tasks(brain)
    if not board:
        return "No plan yet."
    goal, lines = desk.read(brain)["goal"], []
    done = sum(t["status"] == "done" for t in board)
    for task in board:
        after, owner = _open_deps(brain, task), _label(brain, task)
        state = "ready" if task["status"] == "todo" and not after else task["status"]
        line = f"  {task['id']} [{state}] {task['title']}"
        line += f" · @{owner}" if owner else f" · new maker in {task['folder']}" if task["folder"] else ""
        line += f" · after {', '.join(after)}" if after else ""
        line += f" · waits: {one_line(task['waits'], 200)}" if state == "ready" and task.get("waits") else ""
        lines.append(line + (f" · {task['note']}" if task["note"] else ""))
    return "\n".join([f"Plan{': ' + goal if goal else ''} ({done}/{len(board)} done)", *lines])


def for_standup(brain: Brain, now: float) -> str | None:
    """Whole while it runs, one line once it is done, nothing a day later."""
    board = tasks(brain)
    if not board or any(t["status"] != "done" for t in board):
        return describe(brain) if board else None
    if now - max(t["status_at"] for t in board) > 86_400:
        return None
    goal = desk.read(brain)["goal"]
    return f"Plan: {goal + ', ' if goal else ''}{len(board)}/{len(board)} done"


# Changing it

def command(brain: Brain, args: Record, by_owner: bool) -> str:
    """The plan tool. `by_owner`: a click or command of the owner, which is also their yes to starting agents."""
    action = args.get("action") or "show"
    if action == "show":
        return describe(brain)
    if action not in _ACTIONS:
        raise Refused("bad_request", "action is show, add, update, remove or clear")
    with brain.store.change():
        said = _ACTIONS[action](brain, args, by_owner)
        moved = advance(brain) if action != "clear" else []
    return "\n".join([said, *moved, *([describe(brain)] if action != "clear" else [])])


def _text(args: Record, key: str, limit: int) -> str | None:
    value = args.get(key)
    if value is not None and not isinstance(value, str):
        raise Refused("bad_request", f"{key} must be text")
    if value and len(value) > limit:
        raise Refused("too_long", f"{key} has {len(value)} characters; at most {limit} are allowed. Write a file and name its path")
    return value or None


def _named(brain: Brain, name: str | None) -> Record:
    label = tag(name) if name else None
    live = [a for a in brain.store.all("agent") if agents.is_live(a)] if label else []
    found = agents.by_label(live, label) if label else None
    if found and desk.is_organizer(found):
        raise Refused("bad_request", "the organizer can't own a task")
    return {"owner": found["id"] if found else None, "owner_label": found["label"] if found else label}


def _wanted(brain: Brain, given: object, by_owner: bool) -> Record:
    if not isinstance(given, dict) or not one_line(_text(given, "title", 2000) or ""):
        raise Refused("bad_request", "every task needs a title")
    deps, folder = given.get("deps") or [], _text(given, "folder", 1000)
    if not isinstance(deps, list) or given.get("status") not in (None, *STATUSES) or given.get("kind") not in (None, *agents.adapters.KINDS):
        raise Refused("bad_request", f"deps is a list of ids, status one of {', '.join(STATUSES)}, kind one of {', '.join(agents.adapters.KINDS)}")
    return {"id": tag(given.get("id")), "title": one_line(given["title"], 120), **_named(brain, _text(given, "owner", 100)),
            "deps": [tag(d) for d in deps], "status": given.get("status") or "todo", "brief": _text(given, "brief", MOST_BRIEF),
            "folder": str(Path(folder).expanduser()) if folder else None, "kind": given.get("kind"), "group": _group_name(given), "by_owner": by_owner}


_FRESH: Record = {"note": None, "owner_worked": False, "begun_at": None, "stopped_by_error": False, "announced": False, "waits": None, "told": None, "brief_message": None}


def _free_id(brain: Brain) -> str:
    number = len(tasks(brain)) + 1
    while brain.store.get("task", f"t{number}"):
        number += 1
    return f"t{number}"


def _add(brain: Brain, args: Record, by_owner: bool) -> str:
    goal, given = _text(args, "goal", 500), args.get("tasks") or []
    if not isinstance(given, list) or not given and goal is None:
        raise Refused("bad_request", "pass tasks: [{title, owner?, deps?, brief?, folder?}]")
    if goal:
        desk.write(brain, goal=goal)
    ids, news = [], []
    for one in given:
        wanted = _wanted(brain, one, by_owner)
        wanted["id"] = wanted["id"] or _free_id(brain)
        now, before = time.time(), brain.store.get("task", wanted["id"])
        if before:
            # What isn't named stays. Above all the owner: without one, a running task gets a second agent.
            named = {"id", "title", "by_owner", "status", *(set(one) - {"owner"}), *(("owner", "owner_label") if one.get("owner") else ())}
            wanted = {key: value for key, value in wanted.items() if key in named}
            # A plain change of a task that runs doesn't start it over.
            status = before["status"] if wanted["status"] == "todo" else wanted["status"]
            changed = brain.store.put("task", {**before, **wanted, "status": status, "status_at": before["status_at"] if status == before["status"] else now})
            news += _brief_again(brain, before, changed)
        else:
            brain.store.put("task", {**_FRESH, **wanted, "number": brain.store.next_number("tasks"), "status_at": now})
        ids.append(wanted["id"])
    _check(brain)
    return "\n".join([f"added {', '.join(ids)}" if ids else "goal set", *news])


def take_over(brain: Brain, goal: object, moved: list[Record]) -> None:
    """A plan from an export. Nothing moves on by it: ready tasks wait for the organizer, and new agents for the owner's yes."""
    with brain.store.change():
        if isinstance(goal, str) and goal.strip():
            desk.write(brain, goal=one_line(goal, 500))
        for task in moved:
            try:
                wanted = _wanted(brain, task["wanted"], by_owner=False)
            except Refused as refusal:
                raise Refused(refusal.code, f"task {task['wanted'].get('id') or one_line(str(task['wanted'].get('title')), 60)}: {refusal}") from None
            if not wanted["id"] or brain.store.get("task", wanted["id"]):
                raise Refused("bad_request", f"the plan has a task without an id, or two named {wanted['id']}")
            brain.store.put("task", {**_FRESH, **wanted, **task["fields"], "number": brain.store.next_number("tasks"), "status_at": time.time()})
        _check(brain)


def _check(brain: Brain) -> None:
    """A plan that can always finish: not too long, nothing unknown, no loops. Raising undoes the change."""
    board = {t["id"]: t["deps"] for t in tasks(brain)}
    if len(board) > MOST_TASKS:
        raise Refused("limit", f"a plan holds at most {MOST_TASKS} tasks; remove done ones first")
    for task_id, deps in board.items():
        missing = next((d for d in deps if d not in board), None)
        if missing is not None:
            raise Refused("bad_request", f"{task_id} depends on {missing}, which isn't in the plan")
    left = dict(board)
    while free := [t for t, deps in left.items() if not any(d in left for d in deps)]:
        for task_id in free:
            del left[task_id]
    if left:
        raise Refused("bad_request", f"dependencies loop through {next(iter(left))}")


def _known(brain: Brain, args: Record) -> Record:
    task = brain.store.get("task", tag(args.get("id")))
    if task is None:
        raise Refused("not_found", f"no task {args.get('id') or '(none)'}; plan show lists them")
    return task


def _renamed(args: Record) -> Record:
    """Title, order and group change without sending the whole task again, so nothing else of it can get lost."""
    fields: Record = {}
    if args.get("title") is not None:
        fields["title"] = one_line(_text(args, "title", 2000) or "", 120)
        if not fields["title"]:
            raise Refused("bad_request", "every task needs a title")
    if args.get("deps") is not None:
        if not isinstance(args["deps"], list):
            raise Refused("bad_request", "deps is a list of ids; an empty one means it waits for nothing")
        fields["deps"] = [tag(d) for d in args["deps"]]
    if args.get("group") is not None:
        fields["group"] = _group_name(args)
    return fields


def _group_name(given: Record) -> str | None:
    name = (_text(given, "group", 60) or "").strip().lstrip("#")
    return slug(name) if name else None


def _update(brain: Brain, args: Record, by_owner: bool) -> str:
    task, status = _known(brain, args), args.get("status")
    if status not in (None, *STATUSES):
        raise Refused("bad_request", "status is todo, running, done, failed or blocked")
    # The owner's yes was to the task as they gave it, once. Started over or told otherwise, it needs the usual one.
    fields: Record = {} if by_owner or not (status in ("todo", "running") or args.get("brief") or args.get("owner")) else {"by_owner": False}
    if status:
        fields |= {"stopped_by_error": False}
    if status == "todo":
        fields |= {"announced": False, "waits": None, "told": None, "owner_worked": False}
    if status == "running" and task["begun_at"] is None:
        fields |= {"begun_at": time.time()}
    if args.get("owner"):
        fields |= _named(brain, _text(args, "owner", 100))
        fields |= {"announced": False, "waits": None, "told": None}
    if args.get("note") is not None:
        fields["note"] = one_line(_text(args, "note", 2000) or "") or None
    if args.get("brief") is not None:
        fields["brief"] = _text(args, "brief", MOST_BRIEF)
    fields |= _renamed(args)
    changed = _set(brain, task, status or task["status"], **fields)
    _check(brain)
    return "\n".join([f"updated {task['id']}", *_brief_again(brain, task, changed)])


def _brief_text(task: Record) -> str:
    return f"(plan task {task['id']}) {task['brief'] or task['title']}{request(task['id'])}"


def _take_back(brain: Brain, task: Record) -> str | None:
    """Its brief, if that still waits for a busy agent. Otherwise the label of the agent that has it."""
    brief = brain.store.get("message", task["brief_message"]) if task["brief_message"] else None
    if brief and brief["state"] == "queued":
        messages.cancel(brain, brief)
    if not task["brief_message"] or brief and brief["state"] in ("queued", "refused", "cancelled"):
        return None
    owner = brain.store.get("agent", brief["target"] if brief else task["owner"] or "")
    return owner["label"] if owner and agents.is_live(owner) else None


def _brief_again(brain: Brain, before: Record, task: Record) -> list[str]:
    """After a change: the old words must not reach an agent that still waits for them."""
    runs, is_moved = task["status"] == "running", before["owner"] != task["owner"]
    if before["status"] != "running" or runs and not is_moved and _brief_text(before) == _brief_text(task):
        return []
    has_it = _take_back(brain, before)
    if runs and has_it:
        return [f"@{has_it} already has the brief of {task['id']}, so @{_label(brain, task)} gets none: plan update {task['id']} status todo sends it"] if is_moved \
            else [f"@{has_it} already has the old brief of {task['id']}: send_message it what changed"]
    if has_it and task["status"] in ("blocked", "failed"):
        return [f"@{has_it} already has the brief of {task['id']}: send_message it to stop if it should"]
    owner = _owner(brain, task) if runs and before["brief_message"] else None
    brain.store.update("task", task["id"], brief_message=_send_brief(brain, task, owner) if owner else None)
    return []


def _taken_out(brain: Brain, gone: list[Record]) -> list[str]:
    """Nobody starts on a task that isn't in the plan any more. Those at it already are named."""
    at_it = [(t["id"], _take_back(brain, t)) for t in gone if t["status"] == "running"]
    return [f"@{label} already has the brief of {task_id}: send_message it to stop if it should" for task_id, label in at_it if label]


def _remove(brain: Brain, args: Record, by_owner: bool) -> str:
    known = _known(brain, args)
    gone, news = known["id"], _taken_out(brain, [known])
    brain.store.remove("task", gone)
    for task in tasks(brain):
        if gone in task["deps"]:
            brain.store.update("task", task["id"], deps=[d for d in task["deps"] if d != gone])
    return "\n".join([f"removed {gone}", *news])


def _clear(brain: Brain, args: Record, by_owner: bool) -> str:
    news = _taken_out(brain, tasks(brain))
    for task in tasks(brain):
        brain.store.remove("task", task["id"])
    desk.write(brain, goal=None)
    return "\n".join(["plan cleared", *news])


_ACTIONS = {"add": _add, "update": _update, "remove": _remove, "clear": _clear}


# Moving it

def advance(brain: Brain) -> list[str]:
    """Starts every task whose dependencies are done. One line per step, for the organizer."""
    return [line for task in tasks(brain) if task["status"] == "todo" and not _open_deps(brain, task) for line in _begin(brain, task)]


def _begin(brain: Brain, task: Record) -> list[str]:
    owner, now = _owner(brain, task), time.time()
    begun: Record = {"begun_at": now, "note": None, "stopped_by_error": False, "waits": None, "told": None}
    if owner:
        begun |= {"owner": owner["id"], "owner_label": owner["label"]}
        if task["brief"]:
            _set(brain, task, "running", **begun, brief_message=_send_brief(brain, task, owner), owner_worked=False)
            return [f"{task['id']} ready: briefed @{owner['label']}"]
        # Already at it, briefed when it was started: its present turn counts.
        _set(brain, task, "running", **begun, owner_worked=owner["state"] == "working")
        idle = f", which is idle: if its work is already done, plan update {task['id']} status done" if owner["state"] == "idle" else ""
        return [f"{task['id']} running on @{owner['label']}{idle}"]
    if task["folder"] and Path(task["folder"]).is_dir():
        why = None if task["by_owner"] else _why_no_start(brain, _to_start(brain))
        if why is None:
            # `tick` starts it: that needs git, and must also happen when the brain stops right here.
            _set(brain, task, "running", **begun, owner=None, owner_worked=False, brief_message=None)
            return [f"{task['id']} ready: starting a maker in {task['folder']}"]
        said = f"{task['id']} is ready, but no maker can be started for it: {why}"
    else:
        why = "it has no live owner or folder"
        said = f"{task['id']} is ready but has no live owner or folder: plan update it with an owner"
    return [said] if _waits_for(brain, task, why) else []


def _waits_for(brain: Brain, task: Record, why: str) -> bool:
    """Whether that is news. The same reason isn't told twice, also when room was being made in between, which isn't told at all."""
    is_news = why not in (MAKES_ROOM, task.get("told"))
    if is_news or task.get("waits") != why:
        brain.store.update("task", task["id"], announced=True, waits=why, **({"told": why} if is_news else {}))
    return is_news


def _send_brief(brain: Brain, task: Record, owner: Record) -> str:
    me = desk.organizer(brain)
    sender = {"kind": "agent", "id": me["id"], "label": me["label"]} if me else messages.TAKO
    text = _brief_text(task)
    return messages.create(brain, sender, owner, text if owner["launched"] else board.for_brief(brain, owner, text))["id"]


def _to_start(brain: Brain) -> int:
    """Tasks that were given an agent which `_start` has yet to make."""
    return sum(t["status"] == "running" and t["owner"] is None and bool(t["folder"]) and not t["by_owner"] for t in tasks(brain))


def _is_finished(brain: Brain, agent: Record) -> bool:
    """A helper the plan started, with its task done and nothing else asked of it since."""
    # Also a task that names it by label, written before there was such an agent.
    own = [t for t in tasks(brain) if t["owner"] == agent["id"] or (_owner(brain, t) or {}).get("id") == agent["id"]]
    if not any(t.get("made") == agent["id"] for t in own) or any(t["status"] != "done" for t in own):
        return False
    if any(a["started_by"] == agent["id"] and agents.is_live(a) for a in brain.store.all("agent")):
        return False  # it still waits for helpers of its own
    done_at = max(t["status_at"] for t in own)
    if agent.get("resumed_at") and agent["resumed_at"] > done_at or time.monotonic() < brain.drafts.get(agent["id"], 0):
        return False  # somebody wanted to see it again, or writes to it
    # A turn after that was about something else: whoever asked may not be through with it.
    return agent["state"] == "idle" and (agent["turn_began_at"] or 0) <= done_at and not agent.get("left_running") \
        and not messages.of_target(brain, agent["id"], "queued", "sending", "delivered", "uncertain")


def _finished(brain: Brain, group: Record) -> list[Record]:
    """Those that stop already come first, so no second one is stopped for the same task."""
    found = [a for a in groups.running_helpers(brain, group) if a["stopping"] or _is_finished(brain, a)]
    return sorted(found, key=lambda a: not a["stopping"])


def _make_room(brain: Brain, waiting: int) -> None:
    """The owner's number counts agents that run at the same time. So a finished one stops before the next starts; its work stays, and it can be resumed."""
    me = desk.organizer(brain)
    group = groups.of_agent(brain, me["id"]) if me else None
    if group is None or group["paused"]:
        return
    free = group["limit"]["helpers_max"] - len(groups.running_helpers(brain, group)) - _to_start(brain)
    for agent in _finished(brain, group)[:max(0, waiting - free)]:
        if not agent["stopping"] and agent["id"] not in brain.looking:
            brain.looking.add(agent["id"])
            brain.background(_stop_finished(brain, agent))


async def _stop_finished(brain: Brain, agent: Record) -> None:
    """Unless somebody has begun to write in its prompt: those words are nowhere else."""
    from . import delivery  # it needs modules that need this one
    try:
        try:
            is_free = (await delivery.look(brain, agent)).is_free
        except TmuxError:
            is_free = False
        now = brain.store.get("agent", agent["id"])
        if not is_free:
            brain.drafts[agent["id"]] = time.monotonic() + LOOK_AGAIN
        elif now and agents.is_live(now) and not now["stopping"] and _is_finished(brain, now):
            agents.request_stop(brain, now)
            await agents.finish_stop(brain, now["id"])
    finally:
        brain.looking.discard(agent["id"])


def _why_no_start(brain: Brain, coming: int = 0) -> str | None:
    """Starting agents costs money, so it takes the owner's yes: the organizer's group and its number of helpers."""
    me = desk.organizer(brain)
    if me is None:
        return "the organizer isn't running"
    group = groups.of_agent(brain, me["id"])
    if group is None or group["lead"] != me["id"]:
        return "ask the user once with request_group; the plan goes on by itself after their yes"
    try:
        groups.check_room(brain, group, me, coming)
    except Refused as refusal:
        if refusal.code == "limit" and _finished(brain, group):
            return MAKES_ROOM
        return f"{refusal}. Tell the user: it waits for them" if refusal.code == "paused" else str(refusal)
    return None


def _can_move(brain: Brain, task: Record, is_led: bool) -> bool:
    """What it waited for is there: the owner's yes, or room for one more agent. Or it waits for something else by now, which is news."""
    if _owner(brain, task):
        return True
    if not task["folder"] or not Path(task["folder"]).is_dir():
        return False
    why = None if task["by_owner"] else _why_no_start(brain, _to_start(brain))
    return why is None or is_led and bool(task.get("waits")) and task["waits"] != why


def tick(brain: Brain) -> None:
    # Those that came with an import were never announced: they go on once the organizer is there.
    is_led = desk.organizer(brain) is not None
    waits = [t for t in tasks(brain) if t["status"] == "todo" and (t["announced"] or is_led) and not _open_deps(brain, t)]
    if any(_can_move(brain, t, is_led) for t in waits):
        with brain.store.change():
            if started := advance(brain):
                desk.tell(brain, "plan", "plan: " + "; ".join(started))
    _make_room(brain, sum(t.get("waits") == MAKES_ROOM for t in tasks(brain) if t["status"] == "todo"))
    for task in tasks(brain):
        if task["status"] == "running" and task["owner"] is None and task["folder"] and task["id"] not in brain.starting:
            brain.starting.add(task["id"])
            brain.background(_start(brain, task))
        elif task["status"] == "running" and task["brief_message"]:
            _follow_brief(brain, task)


def _follow_brief(brain: Brain, task: Record) -> None:
    message = brain.store.get("message", task["brief_message"])
    if message is None or message["state"] not in ("uncertain", "cancelled"):
        return
    with brain.store.change():
        brain.store.update("task", task["id"], brief_message=None)
        what = "may not have arrived" if message["state"] == "uncertain" else "was taken back before it arrived"
        desk.tell(brain, "plan", f"plan: the brief of {task['id']} to @{_label(brain, task)} {what}: read_agent shows whether it works on it")


async def _start(brain: Brain, task: Record) -> None:
    try:
        folder = Path(task["folder"])
        try:
            cwd = agents.checked_folder({"cwd": task["folder"]})
            agents.check_installed(brain, _kind(brain, task))
            project, branch = await agents.project_of(cwd)
        except (Refused, OSError) as error:
            return _cannot_start(brain, task, "failed", str(error))
        with brain.store.change():
            now = brain.store.get("task", task["id"])
            if now is None or now["status"] != "running" or now["owner"] is not None:
                return None  # changed while git was asked
            why = None if now["by_owner"] else _why_no_start(brain)
            if why:
                return _cannot_start(brain, now, "todo", why)
            agent = brain.store.put("agent", _new_agent(brain, now, cwd, project, branch))
            _join(brain, now, agent)
            brain.store.update("task", now["id"], owner=agent["id"], owner_label=agent["label"], made=agent["id"], brief_message=_send_brief(brain, now, agent))
        await agents.launch(brain, agent["id"])
        return None
    finally:
        brain.starting.discard(task["id"])


def _cannot_start(brain: Brain, task: Record, status: str, why: str) -> None:
    with brain.store.change():
        task = _set(brain, task, status, announced=True, note=one_line(why) if status == "failed" else None)
        if status == "failed" or _waits_for(brain, task, why):
            desk.tell(brain, "plan", f"plan: {task['id']} is ready, but no maker can be started for it: {why}")


def _kind(brain: Brain, task: Record) -> str:
    me = None if task["by_owner"] else desk.organizer(brain)
    return task["kind"] or (me["kind"] if me else "claude")


def _new_agent(brain: Brain, task: Record, cwd: Path, project: str, branch: str | None) -> Record:
    me = None if task["by_owner"] else desk.organizer(brain)
    kind = _kind(brain, task)
    wanted: Record = {"label": f"{task['id']}-{' '.join(task['title'].split()[:3])}", "kind": kind}
    if me:
        # As for any helper: the mode of whoever starts it, never more.
        wanted |= {"mode": me["mode"], "args": me["args"], "model": me["model"]} if kind == me["kind"] else {"mode": "manual"}
    record = agents.new_record(brain, wanted, cwd, project, branch, me)
    # The plan hears of its end itself, so the lead isn't told twice.
    return worktrees.planned({**record, "owes_lead": False})


def _join(brain: Brain, task: Record, agent: Record) -> None:
    me = None if task["by_owner"] else desk.organizer(brain)
    group = groups.of_agent(brain, me["id"]) if me else None
    if task.get("group"):
        # It works there, and still counts against the number the owner allowed the organizer.
        brain.store.update("agent", agent["id"], counts_for=group["id"] if group else None)
        groups.put_in(brain, task["group"], [agent])
    elif group:
        groups.add(brain, group, agent)


# What its owners do

def prompted(brain: Brain, agent: Record, prompt: str, seen: list[Record]) -> None:
    """A turn begins. Whether it is about a task decides whether its end says anything about that task."""
    for task in tasks(brain):
        if task["owner"] == agent["id"] and task["status"] == "failed" and task["stopped_by_error"]:
            _set(brain, task, "running", stopped_by_error=False, note="went on after an error")
    from_agents = bool(seen) and all(m["sender"]["kind"] != "client" for m in seen)
    for task in running_on(brain, agent["id"]):
        brief = brain.store.get("message", task["brief_message"]) if task["brief_message"] else None
        has_brief = brief is None or brief["state"] == "read"
        brain.store.update("task", task["id"], owner_worked=has_brief and (from_agents or f"TASK {task['id']}:" in prompt))


def turn_ended(brain: Brain, agent: Record, reply: str | None, error: str | None, is_late: bool) -> None:
    running = running_on(brain, agent["id"])
    if error:
        if running and not is_late:
            _set(brain, running[0], "failed", stopped_by_error=True, note="failed: " + one_line(error, 120))
            _moved(brain, f"{running[0]['id']} stopped on @{agent['label']}: {one_line(error, 300)}. It goes on when @{agent['label']} works again")
        return
    # A late signal is of an earlier turn than the one now known, so only its explicit word counts.
    ended = [t for t in running if result(reply, t["id"])] or [t for t in running if t["owner_worked"] and not is_late][:1]
    if ended:
        _moved(brain, "; ".join([_end_turn(brain, t, agent, reply) for t in ended]))


def _end_turn(brain: Brain, task: Record, agent: Record, reply: str | None) -> str:
    name, said = task["id"], one_line(reply, 160) if reply else None
    word, why = result(reply, name) or (None, "")
    if word == "done":
        _set(brain, task, "done", note=f"finished: {said}")
        return f"{name} done (@{agent['label']}, finished: {said})"
    if word == "blocked":
        _set(brain, task, "blocked", note="blocked: " + one_line(why, 120))
        return f"{name} blocked on @{agent['label']}: {one_line(why)}"
    return (f"{name} still runs: @{agent['label']} ended its turn without saying whether it is done{f' ({said})' if said else ''}. "
            f"If it is, plan update {name} status done; if not, send_message it what is missing")


def owner_ended(brain: Brain, agent: Record) -> None:
    for task in running_on(brain, agent["id"]):
        if agent["lost"]:  # the server restarted, and the brain brings this one back
            _moved(brain, f"{task['id']} was running on @{agent['label']}, whose turn a restart cut off. It is coming back: send_message it to go on")
        else:
            _set(brain, task, "failed", note="owner exited")
            _moved(brain, f"{task['id']} failed: @{agent['label']} exited")


def _moved(brain: Brain, news: str) -> None:
    started = advance(brain)
    tail = " · plan complete: wrap up with the user" if all(t["status"] == "done" for t in tasks(brain)) else ""
    desk.tell(brain, "plan", "plan: " + "; ".join([news, *started]) + tail)
