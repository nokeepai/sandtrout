"""The team board: notes and decisions of a group or a project, and the files agents have reserved.

Notes belong to one board. A reserved file is reserved in its whole project, whatever the group.
"""

import json
import time
import uuid
from collections import Counter
from datetime import datetime, timezone
from fnmatch import fnmatchcase
from pathlib import Path

from . import agents, groups, messages
from .brain import Brain, log, one_line, text_of
from .errors import Refused
from .store import Record

MOST_NOTES = 200
MOST_CLAIMS = 40
LONGEST_NOTE = 1000
LONGEST_CLAIM = 1440
OVERVIEW = 4_000
WHOLE = 12_000
RECENT = 48 * 3600.0
SAID_TWICE = 120.0
ASK_AGAIN = 600.0


# Which board

def of_project(project: str) -> str:
    return f"project:{project}"


def of_agent(brain: Brain, agent: Record) -> str:
    group = groups.of_agent(brain, agent["id"])
    return f"group:{group['id']}" if group else of_project(agent["project"])


def name_of(brain: Brain, board: str) -> str:
    kind, _, key = board.partition(":")
    group = brain.store.get("group", key) if kind == "group" else None
    return f"#{group['name']}" if group else Path(key).name


def _chosen(brain: Brain, me: Record, wanted: str | None) -> str:
    if me.get("organizer"):
        if not wanted:
            raise Refused("bad_request", "say which board: #group, or the full path of a project's folder")
        return f"group:{groups.find(brain, wanted)['id']}" if wanted.startswith("#") else of_project(wanted.rstrip("/"))
    if wanted == "project":
        return of_project(me["project"])
    mine = of_agent(brain, me)
    if wanted and wanted not in (name_of(brain, mine), "group"):
        raise Refused("not_yours", f'your board is {name_of(brain, mine)}; "project" is the one of your project')
    return mine


# Notes

def notes(brain: Brain, board: str) -> list[Record]:
    if board.startswith("project:"):
        _take_over_file(brain, board.removeprefix("project:"))
    return sorted((n for n in brain.store.all("note") if n["board"] == board), key=lambda n: n["number"])


def _by_time(found: list[Record]) -> list[Record]:
    """Oldest first. Notes of an old board come in late, with the newest numbers."""
    return sorted(found, key=lambda n: (n["at"], n["number"]))


def post(brain: Brain, board: str, author: str, author_id: str | None, text: str, is_decision: bool = False) -> tuple[Record, bool]:
    """The note, and whether it is new: a call repeated after its answer got lost must not say it twice."""
    now, known = time.time(), notes(brain, board)
    same = next((n for n in reversed(known) if n["author"] == author and n["text"] == text and now - n["at"] < SAID_TWICE), None)
    return (same, False) if same else (_add(brain, board, author, author_id, text, is_decision, now), True)


def _add(brain: Brain, board: str, author: str, author_id: str | None, text: str, is_decision: bool, at: float) -> Record:
    with brain.store.change():
        note = brain.store.put("note", {
            "id": str(uuid.uuid4()), "board": board, "number": brain.store.next_number(f"board:{board}"), "kind": "decision" if is_decision else "note",
            "author": author, "author_id": author_id, "text": text, "at": at})
        kept = _by_time([n for n in brain.store.all("note") if n["board"] == board])
        for old in kept[:-MOST_NOTES]:
            brain.store.remove("note", old["id"], "the board is full")
    return note


def group_deleted(brain: Brain, group: Record) -> None:
    """What was decided stays: it goes to the project most of the group's agents work in."""
    board = f"group:{group['id']}"
    projects = Counter(a["project"] for m in group["members"] if (a := brain.store.get("agent", m)))
    for note in notes(brain, board):
        if projects:
            text = one_line(f"(#{group['name']}) ", 60) + " " + note["text"]
            _add(brain, of_project(projects.most_common(1)[0][0]), note["author"], note["author_id"], text, note["kind"] == "decision", note["at"])
        brain.store.remove("note", note["id"], "its ring was deleted")


# Boards of Sandtrout 0.2.0

def _take_over_file(brain: Brain, project: str) -> None:
    if project in brain.boards_read:
        return
    brain.boards_read.add(project)
    file = Path(project, ".git/tako-board.json")
    try:
        saved = json.loads(file.read_text()) if file.is_file() else None
    except (OSError, ValueError) as error:
        log.warning("the old board %s can't be read: %s", file, error)
        return
    if isinstance(saved, list):
        take_over(brain, project, str(file), saved)


def take_over(brain: Brain, project: str, source: str, saved: list[object]) -> int:
    """How many notes came. Each source once for a project, so that a note the owner removed doesn't come back."""
    done = brain.store.get("app", "boards") or {"id": "boards", "taken": {}}
    if source in done["taken"].get(project, ()):
        return 0
    board, added = of_project(project), []
    with brain.store.change():
        brain.store.put("app", {**done, "taken": {**done["taken"], project: [*done["taken"].get(project, ()), source]}})
        known = {(n["author"], n["text"]) for n in brain.store.all("note") if n["board"] == board}
        for author, text, at in filter(None, map(_old_note, saved)):
            if (author, text) not in known:
                known.add((author, text))
                added.append(_add(brain, board, author, None, text, False, at)["id"])
    # A full board drops the oldest at once, which may be one of these.
    return sum(brain.store.get("note", note) is not None for note in added)


def _old_note(entry: object) -> tuple[str, str, float] | None:
    if not isinstance(entry, dict) or not isinstance(entry.get("text"), str) or not entry["text"].strip():
        return None
    try:
        at = datetime.fromisoformat(str(entry.get("date"))).astimezone(timezone.utc).timestamp()
    except ValueError:
        at = time.time()
    return one_line(str(entry.get("author") or "unknown"), 60), entry["text"][:LONGEST_NOTE], at


# Reserved files

def normalized(raw: str, roots: list[str]) -> str | None:
    """From the repository's root: "./src/auth/" is "src/auth". None for what names nothing in the project."""
    path = raw.strip()
    if any(ord(c) < 32 or ord(c) == 127 for c in path):
        return None
    if path.startswith("/"):
        root = next((r for r in sorted(roots, key=len, reverse=True) if path.startswith(r.rstrip("/") + "/")), None)
        if root is None:
            return None
        path = path[len(root.rstrip("/")) + 1:]
    parts = [part for part in path.split("/") if part not in ("", ".")]
    return "/".join(parts) if parts and ".." not in parts and len(path) <= 300 else None


def _is_glob(path: str) -> bool:
    return any(c in path for c in "*?[")


def _base(path: str) -> str:
    """The folder a glob lives under: "src/**/*.ts" is under "src"."""
    parts = path.split("/")
    first = next((i for i, part in enumerate(parts) if _is_glob(part)), len(parts))
    return "/".join(parts[:first])


def _contains(folder: str, path: str) -> bool:
    return not folder or path == folder or path.startswith(folder + "/")


def _matches(glob: str, path: str) -> bool:
    return fnmatchcase(path, glob) or fnmatchcase(path + "/x", glob)


def overlaps(a: str, b: str) -> bool:
    """Whether both could name the same file. In doubt they do: two globs overlap when one's folder holds the other's."""
    if _is_glob(a) and _is_glob(b):
        return _contains(_base(a), _base(b)) or _contains(_base(b), _base(a))
    if _is_glob(a):
        return _matches(a, b) or _contains(b, _base(a))
    return overlaps(b, a) if _is_glob(b) else _contains(a, b) or _contains(b, a)


def _holds(brain: Brain, claim: Record, now: float) -> bool:
    holder = brain.store.get("agent", claim["agent"])
    # One that a restart of the server cut off comes back by itself, and still has its files.
    return claim["until"] > now and holder is not None and (agents.is_live(holder) or bool(holder["lost"]))


def claims(brain: Brain, projects: set[str]) -> list[Record]:
    now = time.time()
    return sorted((c for c in brain.store.all("claim") if c["project"] in projects and _holds(brain, c, now)), key=lambda c: (c["label"], c["path"]))


def held_by(brain: Brain, agent_id: str) -> list[str]:
    now = time.time()
    return sorted(c["path"] for c in brain.store.all("claim") if c["agent"] == agent_id and _holds(brain, c, now))


def tick(brain: Brain, now: float) -> None:
    for claim in brain.store.all("claim"):
        if not _holds(brain, claim, now):
            brain.store.remove("claim", claim["id"], "it ran out" if claim["until"] <= now else "its maker ended")


def roots(me: Record) -> list[str]:
    cwd = Path(me["cwd"])
    checkout = next((str(folder) for folder in (cwd, *cwd.parents) if (folder / ".git").exists()), me["cwd"])
    return [checkout, me["project"]]


def _claim(brain: Brain, me: Record, paths: list[str], minutes: int) -> str:
    until, taken, lines, asked = time.time() + minutes * 60, [], [], False
    for path in paths:
        held = claims(brain, {me["project"]})
        others = [c for c in held if c["agent"] != me["id"] and overlaps(c["path"], path)]
        mine = [c for c in held if c["agent"] == me["id"]]
        known = next((c for c in mine if c["path"] == path), None)
        if others:
            lines.append(f"NOT claimed: {path} is held by " + ", ".join(f"@{c['label']} ({c['path']})" for c in others))
            for claim in {c["agent"]: c for c in others}.values():
                _ask_to_release(brain, me, claim, path)
            asked = True
        elif known is None and len(mine) >= MOST_CLAIMS:
            lines.append(f"NOT claimed: {path} (you hold {MOST_CLAIMS} claims; release some)")
        else:
            now = time.time()
            brain.store.put("claim", {**(known or {"id": str(uuid.uuid4()), "project": me["project"], "path": path, "agent": me["id"], "at": now}),
                                      "label": me["label"], "until": until})
            taken.append(path)
    if taken:
        lines.insert(0, f"Claimed for {minutes} min: {', '.join(taken)}")
    if asked:
        lines.append("Each holder was told you want it. Work elsewhere for now, or send_message them to agree who goes first.")
    return "\n".join(lines)


def _ask_to_release(brain: Brain, me: Record, claim: Record, path: str) -> None:
    now, key = time.time(), (me["id"], claim["agent"], claim["path"])
    holder = brain.store.get("agent", claim["agent"])
    if now - brain.asked_holders.get(key, 0) < ASK_AGAIN or not agents.is_live(holder) or holder is None:
        return
    brain.asked_holders[key] = now
    messages.create(brain, {"kind": "agent", "id": me["id"], "label": me["label"]}, holder,
                    f"I'd like to edit {path}, which you claimed as {claim['path']}. If you're done with it, release it (team_board release).", "now")


def release(brain: Brain, agent_id: str, paths: list[str] | None) -> list[str]:
    mine = [c for c in brain.store.all("claim") if c["agent"] == agent_id and (paths is None or c["path"] in paths)]
    for claim in mine:
        brain.store.remove("claim", claim["id"], "released")
    return sorted(c["path"] for c in mine)


# As text

def _line(note: Record, limit: int) -> str:
    text = note["text"] if len(note["text"]) <= limit else note["text"][:limit - 1] + "…"
    when = datetime.fromtimestamp(note["at"]).strftime("%b %d %H:%M")
    return f"{note['number']}. @{note['author']}, {when}{', DECISION' if note['kind'] == 'decision' else ''}: {text}"


def _claim_lines(held: list[Record], me: Record | None) -> list[str]:
    by_holder: dict[str, list[str]] = {}
    for claim in held:
        by_holder.setdefault(f"@{claim['label']}" + (" (you)" if me and claim["agent"] == me["id"] else ""), []).append(claim["path"])
    return ["Claims in the project:", *(f"  {who}: {', '.join(paths)}" for who, paths in by_holder.items())] if by_holder else ["No files claimed."]


def overview(brain: Brain, board: str, me: Record) -> str:
    lines, name, everything = _claim_lines(claims(brain, _projects(brain, board, me)), me), name_of(brain, board), _by_time(notes(brain, board))
    if everything:
        # A quiet board still says what was last decided.
        shown = [n for n in everything if time.time() - n["at"] < RECENT] or everything[-3:]
        listed = [_line(n, 200) for n in shown]
        while len(listed) > 1 and sum(len(line) + 1 for line in listed) > OVERVIEW:
            listed.pop(0)
        older = len(everything) - len(listed)
        lines += [f"Notes on the {name} board, newest last:", *([f"({older} older: pass since 0)"] if older else []), *listed]
        if any(line.endswith("…") for line in listed):
            lines.append("(… marks a shortened note; pass since with the number before it for the whole text)")
    else:
        lines.append(f"No notes on the {name} board yet.")
    if board.startswith("group:") and (others := len(notes(brain, of_project(me["project"])))):
        lines.append(f'(The project\'s own board has {others}: pass board "project")')
    return "\n".join(lines)


def _projects(brain: Brain, board: str, me: Record | None = None) -> set[str]:
    kind, _, key = board.partition(":")
    if me and not me.get("organizer"):
        return {me["project"]}
    group = brain.store.get("group", key) if kind == "group" else None
    return {a["project"] for m in group["members"] if (a := brain.store.get("agent", m))} if group else {key}


def _since(brain: Brain, board: str, since: int) -> str:
    everything, name = notes(brain, board), name_of(brain, board)
    newer, lines = [n for n in everything if n["number"] > since], []
    if not newer:
        return f"No notes after {since} on the {name} board (the newest is {everything[-1]['number'] if everything else 0})."
    for note in newer:
        line = _line(note, LONGEST_NOTE + 1)
        if lines and sum(map(len, lines)) + len(line) > WHOLE:
            lines.append(f"({len(newer) - len(lines)} more: pass since {note['number'] - 1})")
            break
        lines.append(line)
    return "\n".join([f"Notes on the {name} board:", *lines])


def for_brief(brain: Brain, agent: Record, task: str) -> str:
    """A new agent starts where the others are: its task, with the latest notes and claims below it."""
    board, held = of_agent(brain, agent), claims(brain, {agent["project"]})
    latest = [f"- @{n['author']}: {one_line(n['text'], 110)}" for n in _by_time(notes(brain, board))[-5:]]
    if not latest and not held:
        return task
    by_holder: dict[str, list[str]] = {}
    for claim in held:
        by_holder.setdefault(claim["label"], []).append(claim["path"])
    claimed = [one_line("Claimed: " + "; ".join(f"@{who} {', '.join(paths)}" for who, paths in by_holder.items()), 200)] if held else []
    head = f"Team board for {name_of(brain, board)} (team_board read for all of it):"
    while len(section := "\n".join([head, *latest, *claimed])) > 600 and latest:
        latest.pop(0)
    return f"{task}\n\n{section}" if len(task) + len(section) + 2 <= messages.MAX_MESSAGE else task


# The agent's tool

def _paths(me: Record, given: object) -> list[str]:
    if not isinstance(given, list) or not 1 <= len(given) <= MOST_CLAIMS or not all(isinstance(p, str) for p in given):
        raise Refused("bad_request", f"paths must be a list of 1 to {MOST_CLAIMS}")
    found = {raw: normalized(raw, roots(me)) for raw in given}
    if wrong := [raw for raw, path in found.items() if path is None]:
        raise Refused("bad_request", f"not a path in this project: {one_line(', '.join(wrong), 200)}. Paths start at the repository's root")
    return list(dict.fromkeys(path for path in found.values() if path))


def _number(args: Record, key: str, usual: int, least: int, most: int) -> int:
    value = args.get(key, usual)
    if type(value) is not int or not least <= value <= most:
        raise Refused("bad_request", f"{key} must be a whole number from {least} to {most}")
    return value


def tool(brain: Brain, me: Record, args: Record) -> str:
    action = args.get("action")
    if action in ("claim", "release") and me.get("organizer"):
        raise Refused("forbidden", "files are for the makers that edit them")
    if action == "claim":
        return _claim(brain, me, _paths(me, args.get("paths")), _number(args, "minutes", 120, 1, LONGEST_CLAIM))
    if action == "release":
        released = release(brain, me["id"], None if args.get("paths") is None else _paths(me, args["paths"]))
        return f"Released {', '.join(released)}." if released else "You held none of those."
    board = _chosen(brain, me, text_of(args, "board", 4000, required=False))
    if action == "note":
        note, is_new = post(brain, board, me["label"], me["id"], text_of(args, "text", LONGEST_NOTE) or "", args.get("decision") is True)
        return f"{'Posted' if is_new else 'Already there,'} as note {note['number']} on the {name_of(brain, board)} board."
    if action != "read":
        raise Refused("bad_request", "action is read, note, claim or release")
    return overview(brain, board, me) if args.get("since") is None else _since(brain, board, _number(args, "since", 0, 0, 10**9))


# Windows

def named(brain: Brain, params: Record) -> str:
    if params.get("group") is not None:
        return f"group:{groups.find(brain, params['group'])['id']}"
    folder = text_of(params, "project", 4000) or ""
    if not folder.startswith("/"):
        raise Refused("bad_request", "project is the full path of its folder on the server")
    return of_project(folder.rstrip("/"))


def read(brain: Brain, params: Record) -> Record:
    board = named(brain, params)
    return {"board": board, "notes": notes(brain, board), "claims": claims(brain, _projects(brain, board))}


def owner_posts(brain: Brain, client: Record, params: Record) -> Record:
    return {"note": post(brain, named(brain, params), client["label"], None, text_of(params, "text", LONGEST_NOTE) or "", params.get("decision") is True)[0]}


def owner_removes(brain: Brain, client: Record, params: Record) -> Record:
    note = brain.store.get("note", str(params.get("note")))
    if note is None:
        raise Refused("not_found", "no such note")
    brain.store.remove("note", note["id"], "removed")
    return {"removed": note["id"]}


def owner_releases(brain: Brain, client: Record, params: Record) -> Record:
    claim = brain.store.get("claim", str(params.get("claim")))
    if claim is None:
        raise Refused("not_found", "no such claim")
    brain.store.remove("claim", claim["id"], "released by the owner")
    holder = brain.store.get("agent", claim["agent"])
    if holder and agents.is_live(holder):
        messages.create(brain, messages.TAKO, holder, f"The user released your claim on {claim['path']}. Another maker may edit it now.", "now")
    return {"removed": claim["id"]}


def owner_imports(brain: Brain, client: Record, params: Record) -> Record:
    board, saved = named(brain, {"project": params.get("project")}), params.get("notes")
    if not isinstance(saved, list) or len(saved) > 1000:
        raise Refused("bad_request", "notes is the list in tako-board.json")
    return {"imported": take_over(brain, board.removeprefix("project:"), text_of(params, "source", 1000) or "", saved)}
