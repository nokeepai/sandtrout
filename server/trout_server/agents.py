"""Agents: starting, stopping, resuming and finding them."""

import asyncio
import re
import shutil
import time
import uuid
from pathlib import Path

from . import adapters, browser, facts, legacy_names, names
from .brain import Brain, ENDED, free_name, log, slug, text_of
from .errors import Refused
from .store import Record
from .tmux import TmuxError, clean_environment

_KEYS = {"enter": "Enter", "esc": "Escape", "up": "Up", "down": "Down", "left": "Left", "right": "Right", "tab": "Tab",
         "shift-tab": "BTab", "space": "Space", "backspace": "BSpace", "ctrl-c": "C-c", **{str(n): str(n) for n in range(10)}, "y": "y", "n": "n"}
MODES = ("manual", "acceptEdits", "plan", "auto")


# Both lead to the organizer and nobody else may have either. Who it is, is never decided by a name:
# only by the flag on its record, which no agent can set.
ORGANIZERS_NAMES = (names.ORGANIZER, legacy_names.ORGANIZER)


def label_for(brain: Brain, wanted: str) -> str:
    """`wanted`, or with a number behind it when a live agent has it or it is the organizer's."""
    return free_name(wanted, {*ORGANIZERS_NAMES, *(a["label"] for a in brain.store.all("agent") if is_live(a))})


def by_label(among: list[Record], label: str) -> Record | None:
    """The one that has this label, or had it. A live one goes first, then the newest."""
    if label in ORGANIZERS_NAMES:
        named = [a for a in among if a.get("organizer")]
    else:
        named = [a for a in among if a["label"] == label] or [a for a in among if label in a.get("old_labels", ())]
    return max(named, key=lambda a: (is_live(a), a["created_at"]), default=None)


def settle_names(brain: Brain) -> None:
    """Records from before the organizer had a name of its own that nobody else can take."""
    with brain.store.change():
        for kind in ("agent", "closed"):
            for agent in brain.store.all(kind):
                if agent.get("organizer"):
                    label = names.ORGANIZER
                else:
                    label = label_for(brain, agent["label"]) if agent["label"] in ORGANIZERS_NAMES else agent["label"]
                if label != agent["label"]:
                    brain.store.update(kind, agent["id"], label=label)


def find(brain: Brain, name: object) -> Record:
    """By id or @label. A live agent goes before one that ended under the same label."""
    if not isinstance(name, str) or not name.strip("@ "):
        raise Refused("bad_request", "say which maker")
    by_id = brain.store.get("agent", name)
    if by_id:
        return by_id
    label = name.strip().lstrip("@").lower()
    found = by_label(brain.store.all("agent"), label)
    if found is None:
        raise Refused("not_found", f"no maker named @{label[:40]}")
    return found


def is_live(agent: Record | None) -> bool:
    return agent is not None and agent["state"] not in ENDED


async def project_of(cwd: Path) -> tuple[str, str | None]:
    """The repository's main folder, shared by its worktrees, and the branch checked out in `cwd`."""
    async def git(*args: str) -> str | None:
        process = await asyncio.create_subprocess_exec("git", "-C", str(cwd), *args, stdout=asyncio.subprocess.PIPE,
                                                       stderr=asyncio.subprocess.DEVNULL, stdin=asyncio.subprocess.DEVNULL)
        out, _ = await process.communicate()
        return out.decode().strip() if process.returncode == 0 else None
    common = await git("rev-parse", "--path-format=absolute", "--git-common-dir")
    if not common:
        return str(cwd), None
    folder = Path(common)
    return str(folder.parent if folder.name == ".git" else folder), await git("symbolic-ref", "--short", "-q", "HEAD")


def checked_folder(params: Record) -> Path:
    cwd = Path(text_of(params, "cwd", 4000) or "").expanduser()
    if not cwd.is_absolute() or not cwd.is_dir():
        raise Refused("bad_request", "cwd must be the full path of a folder on the server")
    return cwd.resolve()


NAME = re.compile(r"[A-Za-z0-9][A-Za-z0-9._:/\[\]-]{0,80}")


def checked_name(params: Record, key: str) -> str | None:
    """A model or effort name. It becomes an argument, so nothing that could be read as a flag."""
    value = params.get(key)
    if value is None:
        return None
    if not isinstance(value, str) or not NAME.fullmatch(value):
        raise Refused("bad_request", f"{key} is not a valid name")
    return value


def check_installed(brain: Brain, kind: str) -> None:
    """Without its CLI an agent would seem to start and then be gone."""
    program = (brain.config.programs.get(kind) or [kind])[0]
    given = {**brain.config.environment.get("all", {}), **brain.config.environment.get(kind, {})}
    if not shutil.which(program, path=given.get("PATH") or clean_environment()["PATH"]):
        raise Refused("not_installed", f"{program} isn't installed on this server")


def new_record(brain: Brain, params: Record, cwd: Path, project: str, branch: str | None, started_by: Record | None) -> Record:
    kind = params.get("kind")
    if kind not in adapters.KINDS:
        raise Refused("bad_request", f"kind must be one of {', '.join(adapters.KINDS)}")
    check_installed(brain, kind)
    if params.get("mode") not in (None, *MODES):
        raise Refused("bad_request", f"mode must be one of {', '.join(MODES)}")
    args = params.get("args") or []
    if not isinstance(args, list) or not all(isinstance(a, str) for a in args):
        raise Refused("bad_request", "args must be a list of texts")
    now, agent_id = time.time(), str(uuid.uuid4())
    return {
        "id": agent_id, "label": label_for(brain, slug(text_of(params, "label", 100) or "", "label")), "kind": kind,
        "cwd": str(cwd), "project": project, "branch": branch, "worktree": None, "worktree_from": None, "model": checked_name(params, "model"), "effort": checked_name(params, "effort"),
        "mode": params.get("mode"), "args": args, "keep": params.get("keep") is True,
        "started_by": started_by["id"] if started_by else None, "depth": started_by["depth"] + 1 if started_by else 0,
        "state": "starting", "state_since": now, "state_source": "launch", "reason": None, "reason_kind": None, "stop_kind": None, "unknown_reason": None, "last_error": None,
        "activity": None, "last_reply": None, "last_reply_at": None, "turn_began_at": None, "waits_for": None, "last_heard": None, "last_output": None, "quiet": False, "exit_code": None,
        "usage": facts.NO_USAGE, "todos": None, "tests": None, "result": None, "model_now": None,
        # Claude is told its conversation id; the others tell theirs in the first hook.
        "conversation": str(uuid.uuid4()) if kind == "claude" else None, "can_resume": False,
        "tmux": "brain-" + agent_id[:8], "generation": 1, "launched": False, "stopping": False, "lost": False, "owes_lead": started_by is not None,
        "created_at": now,
    }


def set_state(brain: Brain, agent: Record, state: str, source: str, **fields: object) -> Record:
    if state != agent["state"]:
        fields = {"state": state, "state_since": time.time(), "state_source": source, "quiet": False, **fields}
        if state != "needs_you":
            fields.setdefault("reason", None)
            fields.setdefault("reason_kind", None)
        if state != "failed":
            fields.setdefault("stop_kind", None)
        if state != "unknown":
            fields.setdefault("unknown_reason", None)
    return brain.store.update("agent", agent["id"], **fields)


async def launch(brain: Brain, agent_id: str) -> None:
    if agent_id in brain.launching:
        return
    brain.launching.add(agent_id)
    try:
        await _launch(brain, agent_id)
    finally:
        brain.launching.discard(agent_id)


def _same_launch(brain: Brain, agent: Record) -> bool:
    now = brain.store.get("agent", agent["id"])
    return now is not None and is_live(now) and not now["stopping"] and now["generation"] == agent["generation"]


async def _launch(brain: Brain, agent_id: str) -> None:
    """Starts the terminal of an agent whose record is already saved. Safe to call again after a crash:
    tmux refuses a second session of the same name."""
    agent = brain.store.get("agent", agent_id)
    if agent is None or agent["launched"] or agent["stopping"] or not is_live(agent):
        return
    from . import worktrees  # it needs this module's records only
    try:
        await worktrees.ensure(agent)
        if not Path(agent["cwd"]).is_dir():  # tmux would quietly start it in the home folder instead
            raise FileNotFoundError(f"its folder {agent['cwd']} is gone")
        launcher = adapters.write_launcher(agent, brain.token(agent), brain.paths.home, brain.paths.runtime, brain.config.programs,
                                           {**brain.config.environment.get("all", {}), **brain.config.environment.get(agent["kind"], {})},
                                           brain.tmux.in_scope, brain.config.actions, browser.read_only(brain))
        await brain.tmux.new_session(agent["tmux"], agent["cwd"], launcher)
    except (TmuxError, OSError) as error:
        if "duplicate session" not in str(error):
            log.warning("@%s didn't start: %s", agent["label"], error)
            if _same_launch(brain, agent):
                if isinstance(error, OSError):
                    brain.store.update("agent", agent_id, lost=False)  # trying again won't help
                ended(brain, agent_id, None, f"it didn't start: {error}")
            return
    if not _same_launch(brain, agent):
        return await brain.tmux.kill(agent["tmux"])  # stopped, or even resumed, while its terminal opened
    brain.store.update("agent", agent_id, launched=True, lost=False, last_output=time.time())


def ended(brain: Brain, agent_id: str, exit_code: int | None, error: str | None) -> None:
    """The agent's process is gone. Everything that waited on it is settled in the same change."""
    from . import approvals, desk, groups, messages  # they need this module too
    agent = brain.store.get("agent", agent_id)
    if agent is None or not is_live(agent):
        return
    if agent["stopping"] and agent.get("restart") is not None:
        return _start_again(brain, agent)
    with brain.store.change():
        fields: Record = {"exit_code": exit_code, "activity": None, "stopping": False, "waits_for": None}
        if error:
            fields["last_error"] = error
        if agent.get("ports"):
            fields["ports"] = []
        agent = set_state(brain, agent, "exited", "terminal", **fields)
        approvals.withdraw(brain, agent_id, "the agent ended")
        messages.target_gone(brain, agent)
        groups.member_ended(brain, agent, error)
        if brain.config.organizer:
            desk.ended(brain, agent, error)


def _start_again(brain: Brain, agent: Record) -> None:
    """A restart the owner asked for: the agent never ended, so its group, its messages and its claims stay as they are."""
    from . import approvals
    with brain.store.change():
        approvals.withdraw(brain, agent["id"], "the maker was restarted")
        _fresh_terminal(brain, brain.store.update("agent", agent["id"], **agent["restart"], restart=None, activity=None, waits_for=None))
    # The watch opens its terminal, also when the brain stops right here.


def _fresh_terminal(brain: Brain, agent: Record) -> Record:
    # One that never had a prompt has no conversation to go on with. It just starts again.
    if not agent["can_resume"] and agent["kind"] == "claude":
        agent = brain.store.update("agent", agent["id"], conversation=str(uuid.uuid4()))
    return set_state(brain, agent, "starting", "launch", launched=False, stopping=False, generation=agent["generation"] + 1,
                     # A name of its own, so nothing left of the old terminal can be taken for the new one.
                     tmux=f"brain-{agent['id'][:8]}-{agent['generation'] + 1}", exit_code=None, last_error=None)


def request_restart(brain: Brain, agent: Record, params: Record) -> Record:
    changed = {key: checked_name(params, key) for key in ("model", "effort") if params.get(key) is not None}
    if params.get("mode") is not None:
        if params["mode"] not in MODES:
            raise Refused("bad_request", f"mode must be one of {', '.join(MODES)}")
        changed["mode"] = params["mode"]
    if not is_live(agent):
        return request_resume(brain, brain.store.update("agent", agent["id"], **changed))
    return brain.store.update("agent", agent["id"], stopping=True, restart=changed)


def is_in_turn(agent: Record) -> bool:
    """While it only waits for its own background command its turn is over and its prompt rests."""
    return agent["state"] == "needs_you" or agent["state"] == "working" and not agent.get("waits_for")


async def interrupt(brain: Brain, agent_id: str, hard: bool) -> None:
    """Esc in a prompt that rests opens other things, so it is pressed only while a turn runs."""
    agent = brain.store.get("agent", agent_id)
    if agent is None or not is_in_turn(agent):
        raise Refused("not_running", f"@{agent['label'] if agent else '?'} isn't in a turn, so there is nothing to stop")
    await press(brain, agent_id, ["C-c" if hard else "Escape"])


def lost(brain: Brain, agent: Record, why: str) -> None:
    """Its terminal vanished, as in a restart of the server. One that was to be kept is marked, and `bring_back` starts it."""
    with brain.store.change():
        brain.store.update("agent", agent["id"], lost=agent["keep"] and not agent["stopping"])
        ended(brain, agent["id"], None, None if agent["stopping"] else why)


def bring_back(brain: Brain, after: float) -> None:
    """`after`: how long ago it must have ended. It keeps a tmux that fails from being asked without a pause."""
    for agent in brain.store.all("agent"):
        if agent["lost"] and not is_live(agent) and time.time() - agent["state_since"] >= after:
            try:
                request_resume(brain, agent, by_itself=True)
            except Refused as refusal:  # as when the organizer was switched off meanwhile
                brain.store.update("agent", agent["id"], lost=False, last_error=str(refusal))
            else:
                brain.background(launch(brain, agent["id"]))


def request_stop(brain: Brain, agent: Record) -> Record:
    if not is_live(agent):
        return brain.store.update("agent", agent["id"], lost=False)
    return brain.store.update("agent", agent["id"], stopping=True, restart=None)


async def finish_stop(brain: Brain, agent_id: str) -> None:
    agent = brain.store.get("agent", agent_id)
    if agent is None or not agent["stopping"]:
        return
    await brain.tmux.kill(agent["tmux"])
    from . import signals  # it needs this module too
    signals.take_in(brain)  # its last words, such as which conversation it had, count only under the old terminal's token
    now = brain.store.get("agent", agent_id)
    if now and now["stopping"] and now["generation"] == agent["generation"]:
        ended(brain, agent_id, None, None)


def check_organizer(brain: Brain) -> None:
    if not brain.config.organizer:
        raise Refused("off", 'the organizer is off; "organizer": true in config.json turns it on')
    if any(a.get("organizer") and is_live(a) for a in brain.store.all("agent")):
        raise Refused("already_running", "there is one organizer, and it runs")


def request_resume(brain: Brain, agent: Record, by_itself: bool = False) -> Record:
    if is_live(agent):
        raise Refused("still_running", f"@{agent['label']} is still running")
    if agent["id"] in brain.closing:
        raise Refused("not_found", f"@{agent['label']} is being closed")
    if agent.get("organizer"):
        check_organizer(brain)
    label = names.ORGANIZER if agent.get("organizer") else label_for(brain, agent["label"])
    return _fresh_terminal(brain, brain.store.update("agent", agent["id"], label=label, **({} if by_itself else {"resumed_at": time.time()})))


def rename(brain: Brain, agent: Record, label: str, by_owner: bool = True) -> Record:
    wanted = slug(label, "label")
    if agent.get("organizer"):
        if wanted in ORGANIZERS_NAMES:
            return agent
        raise Refused("forbidden", f"the organizer is always @{names.ORGANIZER}")
    if wanted in ORGANIZERS_NAMES:
        if not by_owner:
            raise Refused("name_taken", f"@{wanted} is the organizer's name")
        wanted = agent["label"] if agent["label"].startswith(f"{wanted}-") else label_for(brain, wanted)
    if not by_owner and agent.get("named_by_owner"):
        raise Refused("forbidden", f"the user named you @{agent['label']}, so it stays")
    if any(a["label"] == wanted and a["id"] != agent["id"] and is_live(a) for a in brain.store.all("agent")):
        raise Refused("name_taken", f"@{wanted} is taken")
    # Others may still use the old name: in a plan, a message or their notes.
    old = [name for name in (agent["label"], *agent.get("old_labels", ())) if name != wanted][:5]
    return brain.store.update("agent", agent["id"], label=wanted, old_labels=old, **({"named_by_owner": True} if by_owner else {}))


def forget(brain: Brain, agent: Record, why: str) -> None:
    with brain.store.change():
        for group in brain.store.all("group"):
            if agent["id"] in group["members"]:
                brain.store.update("group", group["id"], members=[m for m in group["members"] if m != agent["id"]])
        from . import history  # it needs this module too
        history.remember(brain, agent, why)
        brain.store.remove("agent", agent["id"], why)


async def put_away(brain: Brain, agent: Record) -> Record:
    """What became of an ended agent's worktree when it is closed."""
    if not agent["worktree"]:
        return {"worktree": None, "kept_because": None}
    other = next((a for a in brain.store.all("agent") if a["id"] != agent["id"] and Path(a["cwd"]).is_relative_to(agent["worktree"])), None)
    from . import worktrees
    why = f"@{other['label']} has its folder there" if other else await worktrees.put_away(agent)
    return {"worktree": "kept" if why else "removed", "kept_because": why}


async def screen_text(brain: Brain, agent: Record, lines: int) -> str:
    if not is_live(agent):
        return ""
    try:
        text = await brain.tmux.capture(agent["tmux"], history=max(0, min(lines, 2000)), styled=False)
    except TmuxError as error:
        raise Refused("unreachable", f"its terminal can't be read now: {error}") from None
    return "\n".join(text.rstrip().split("\n")[-lines:])


def checked_keys(params: Record) -> list[str]:
    keys = params.get("keys")
    if not isinstance(keys, list) or not 1 <= len(keys) <= 20 or not all(k in _KEYS for k in keys):
        raise Refused("bad_request", f"keys must be 1 to 20 of: {', '.join(_KEYS)}")
    return [_KEYS[k] for k in keys]


async def press(brain: Brain, agent_id: str, keys: list[str]) -> None:
    agent = brain.store.get("agent", agent_id)
    if agent and is_live(agent):
        for key in keys:
            await brain.tmux.keys(agent["tmux"], key)
            await asyncio.sleep(0.08)  # menus redraw between keys
