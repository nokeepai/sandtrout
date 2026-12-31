"""Export and import of the organizer's memory and plan, in the Mac app's own shapes.

An import only adds: the newest fact of a kind wins, a second import changes nothing, and a plan goes only
into an empty one. It starts no agent. Whatever can't be taken over is listed, never dropped in silence.
"""

import json
import re
import time
from datetime import datetime, timezone
from pathlib import Path

from . import adapters, desk, memory, names, plan
from .brain import Brain, one_line
from .errors import Refused
from .store import Record

FORMAT = "tako.organizer"  # rebrand:keep: in every export there is
MOST_NOTES = 64_000
_SECTIONS = {"preferences": "preference", "lessons": "lesson"}
_KEY_BLOCK = re.compile(r"-----BEGIN [^\n]*PRIVATE KEY.*?(?:-----END [^\n]*|\Z)", re.S)
_MAC_PATH = re.compile(r"/(?:Users|Volumes)/[^\s\"'`),;]+")


def _iso(at: float) -> str:
    return datetime.fromtimestamp(at, timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def _time(raw: object) -> float:
    if isinstance(raw, str):
        try:
            return min(time.time(), datetime.fromisoformat(raw).timestamp())
        except ValueError:
            pass
    raise Refused("bad_request", f"not a date: {str(raw)[:40]}")


# Export

def _entry(fact: Record) -> Record:
    return {"text": fact["text"], "at": _iso(fact["at"]), **({"topic": fact["topic"]} if fact["topic"] else {})}


def _task(task: Record) -> Record:
    out = {"id": task["id"], "title": task["title"], "deps": task["deps"], "status": task["status"], "owner": task["owner_label"], "brief": task["brief"],
           "folder": task["folder"], "kind": task["kind"], "note": task["note"], "ownerWorked": False, "announced": bool(task["announced"])}
    return {key: value for key, value in out.items() if value is not None}  # the Mac's decoder wants a missing key, not null


def export(brain: Brain) -> Record:
    goal = desk.read(brain)["goal"]
    return {"format": FORMAT, "version": 1, "exported_at": _iso(time.time()),
            "memory": {"projects": {p: [_entry(f) for f in memory.facts(brain, "project", p)] for p in memory.projects(brain)},
                       **{name: [_entry(f) for f in memory.facts(brain, section)] for name, section in _SECTIONS.items()}},
            "plan": {**({"goal": goal} if goal else {}), "tasks": [_task(t) for t in plan.tasks(brain)]},
            **({"notes": notes[:MOST_NOTES]} if (notes := _notes_here(brain)) else {})}


def _notes_file(brain: Brain) -> Path:
    return desk.own_folder(brain) / "notes.md"


def _notes_here(brain: Brain) -> str | None:
    try:
        return _notes_file(brain).read_text(errors="replace") or None
    except OSError:
        return None


# Folders

def _checkouts(brain: Brain) -> list[str]:
    work = Path.home() / "work"
    near = [str(f) for f in work.iterdir() if f.is_dir() and not f.name.startswith(".")] if work.is_dir() else []
    return sorted({*near, *(a["project"] for a in brain.store.all("agent"))})


def _here(path: str, maps: dict[str, str]) -> str | None:
    """Where a folder of the Mac is on this server. None when nobody said and it isn't there under the same name."""
    for old in sorted(maps, key=len, reverse=True):
        if path == old or path.startswith(old + "/"):
            path = maps[old] + path[len(old):]
            break
    return path if Path(path).is_dir() else None


def _checked_maps(maps: object) -> dict[str, str]:
    if not isinstance(maps, dict) or not all(isinstance(k, str) and isinstance(v, str) for k, v in maps.items()):
        raise Refused("bad_request", "maps must be an object of folders")
    clean = {old.rstrip("/"): new.rstrip("/") for old, new in maps.items()}
    missing = [new for old, new in clean.items() if not old.startswith("/") or not Path(new).is_absolute() or not Path(new).is_dir()]
    if missing:
        raise Refused("bad_request", f"not a folder on this server: {', '.join(missing)}")
    return clean


# Import

def _list(given: Record, key: str, most: int) -> list[Record]:
    found = given.get(key) or []
    if not isinstance(found, list) or len(found) > most or not all(isinstance(f, dict) for f in found):
        raise Refused("bad_request", f"{key} isn't a list this version can read")
    return found


def _add_facts(brain: Brain, section: str, project: str | None, entries: list[Record], notes: list[str], dropped: list[str]) -> None:
    for entry in sorted(entries, key=lambda e: _time(e.get("at"))):
        text = entry.get("text")
        if not isinstance(text, str) or not text.strip():
            raise Refused("bad_request", "a fact has no text")
        secret = memory.secret_in(text)
        if secret:
            notes.append(f"left out: a {section} that looks like it holds {secret}")
            continue
        topic = entry.get("topic") if entry.get("topic") in memory.TOPICS and section == "project" else None
        memory.add(brain, section, text, project, topic, _time(entry.get("at")), dropped)
        notes += [f"names a folder of the Mac: {one_line(text, 120)}"] if _MAC_PATH.search(text) else []


def _folders(brain: Brain, parts: list[Record], maps: dict[str, str]) -> list[Record]:
    """Every folder of the Mac that is named, where it is here, and else the one of the same name, for a person to confirm."""
    projects = parts[0].get("projects") or {}
    named = [*projects, *(str(t["folder"]) for t in parts[1].get("tasks") or [] if t.get("folder"))]
    tops = [path for path in dict.fromkeys(named) if not any(path.startswith(p + "/") for p in projects)]
    near = _checkouts(brain)
    return [{"path": path, "here": (here := _here(path, maps)), "facts": len(projects.get(path) or []),
             "guess": None if here else next((c for c in near if Path(c).name == Path(path).name), None)} for path in sorted(tops)]


def _unmapped(brain: Brain, path: str, what: str) -> str:
    same = next((c for c in _checkouts(brain) if Path(c).name == Path(path).name), None)
    return f"not on this server: {path} ({what})" + (f". Perhaps --map {path}={same}" if same else "")


def _add_memory(brain: Brain, given: Record, maps: dict[str, str], notes: list[str]) -> int:
    projects = given.get("projects") or {}
    if not isinstance(projects, dict):
        raise Refused("bad_request", "projects isn't something this version can read")
    before, dropped = {f["id"] for f in brain.store.all("fact")}, []
    for path in sorted(projects):
        entries = _list(projects, path, 100)
        here = _here(path, maps)
        if here is None:
            notes.append(_unmapped(brain, path, f"{len(entries)} facts left out"))
        else:
            _add_facts(brain, "project", here, entries, notes, dropped)
    for name, section in _SECTIONS.items():
        _add_facts(brain, section, None, _list(given, name, 200), notes, dropped)
    notes += [f"no room, so the oldest went: {one_line(text, 120)}" for text in dropped]
    return sum(f["id"] not in before for f in brain.store.all("fact"))


def _taken_over(brain: Brain, task: Record, maps: dict[str, str], notes: list[str], briefs: dict[Path, str]) -> Record:
    wanted = {"id": plan.tag(task.get("id")), "title": task.get("title"), "deps": [plan.tag(d) for d in task.get("deps") or []],
              **{key: task[key] for key in ("owner", "brief", "kind", "status") if task.get(key) is not None}}
    fields = {"note": one_line(str(task["note"]), 300) if task.get("note") else None}
    if memory.secret_in(str(wanted["title"] or "")):
        wanted["title"] = f"Task {wanted['id']}"
        notes.append(f"left out: the title of {wanted['id']}, which looks like it holds a secret")
    if memory.secret_in(str(task.get("note") or "")):
        fields["note"] = None
        notes.append(f"left out: the note of {wanted['id']}, which looks like it holds a secret")
    folder = task.get("folder")
    if folder:
        here = _here(str(folder), maps)
        notes += [] if here else [_unmapped(brain, str(folder), f"task {wanted['id']} has no folder now")]
        wanted |= {"folder": here} if here else {}
    if memory.secret_in(str(task.get("brief") or "")):
        del wanted["brief"]
        notes.append(f"left out: the brief of {wanted['id']}, which looks like it holds a secret")
    elif _MAC_PATH.search(str(task.get("brief") or "")):
        notes.append(f"the brief of {wanted['id']} names a folder of the Mac")
    if len(str(wanted.get("brief") or "")) > plan.MOST_BRIEF:
        file = brain.paths.home / "briefs" / f"{wanted['id'] or 'task-' + str(len(briefs) + 1)}.md"
        briefs[file], wanted["brief"] = str(wanted["brief"]), f"Read {file} and do what it says."
        notes.append(f"the brief of {wanted['id']} is too long for a message, so it is in {file}")
    if wanted.get("kind") not in (None, *adapters.KINDS):
        notes.append(f"{wanted['id']} was meant for {one_line(str(wanted.pop('kind')), 40)}, which doesn't run here, so it gets the usual kind of maker")
    owner = plan.running_owner(brain, wanted.get("owner")) if wanted.get("status") == "running" else None
    if owner:
        # The Mac's plan was about an agent of this server: its next finish is about the task.
        fields |= {"begun_at": time.time(), "owner_worked": owner["state"] == "working"}
    elif wanted.get("status") == "running":
        # Its agent stays on the Mac. As "running" here it would be started a second time.
        wanted["status"], fields["note"] = "blocked", "it was running on the Mac when the plan was moved"
        notes.append(f"{wanted['id']} was running on the Mac, so it is blocked here until you say how it goes on")
    return {"wanted": wanted, "fields": fields}


def _add_plan(brain: Brain, given: Record, maps: dict[str, str], notes: list[str], briefs: dict[Path, str]) -> int:
    tasks = _list(given, "tasks", plan.MOST_TASKS)
    if not tasks and not given.get("goal"):
        return 0
    if plan.tasks(brain):
        notes.append("the plan was left out: there is one here already (plan clear removes it)")
        return 0
    moved = [_taken_over(brain, task, maps, notes, briefs) for task in tasks]
    goal = given.get("goal")
    if memory.secret_in(str(goal or "")):
        goal = None
        notes.append("left out: the plan's goal, which looks like it holds a secret")
    plan.take_over(brain, goal, moved)
    return len(moved)


def _new_notes(brain: Brain, given: object, notes: list[str]) -> str | None:
    """The organizer's own notes, without lines that look like a secret. None when there is nothing to write."""
    if given is None:
        return None
    if not isinstance(given, str) or len(given) > MOST_NOTES:
        raise Refused("bad_request", f"the notes must be text of at most {MOST_NOTES} characters")
    lines = given.splitlines()
    # The lines of a private key look like nothing in particular one by one.
    kept = [line for line in _KEY_BLOCK.sub("", given).splitlines() if not memory.secret_in(line)]
    notes += [f"left out: {len(lines) - len(kept)} lines of the notes that look like they hold a secret"] if len(kept) < len(lines) else []
    text = "\n".join(kept).strip()
    return text + "\n" if text and text + "\n" != _notes_here(brain) else None


def _write_notes(brain: Brain, text: str) -> None:
    """Notes that are here already stay, under another name."""
    file = _notes_file(brain)
    if file.exists():
        file.rename(file.with_name(f"notes-{datetime.now(timezone.utc).strftime('%Y%m%d-%H%M%S-%f')}.md"))
    file.touch(mode=0o600)
    file.write_text(text)


def take_in(brain: Brain, given: object, maps: object, for_real: bool = True) -> Record:
    if not isinstance(given, dict) or given.get("format") != FORMAT or given.get("version") != 1:
        raise Refused("bad_request", "that isn't an export this version can read")
    parts = [given.get(key) or {} for key in ("memory", "plan")]
    if not all(isinstance(part, dict) for part in parts):
        raise Refused("bad_request", "that isn't an export this version can read")
    folders, notes, briefs = _checked_maps(maps or {}), [], {}
    with brain.store.change():
        facts, tasks = _add_memory(brain, parts[0], folders, notes), _add_plan(brain, parts[1], folders, notes, briefs)
        own_notes = _new_notes(brain, given.get("notes"), notes)
        if own_notes and for_real:
            _write_notes(brain, own_notes)
        for file, text in briefs.items() if for_real else ():  # before the plan that names them is saved
            file.parent.mkdir(mode=0o700, exist_ok=True)
            file.write_text(text)
    return {"facts": facts, "tasks": tasks, "notes": notes, "has_notes": own_notes is not None,
            "folders": _folders(brain, parts, folders), "checkouts": _checkouts(brain)}


class _OnlyLooked(Exception):
    pass


def check(brain: Brain, given: object, maps: object) -> Record:
    """What an import would do. It does it, and takes it back before anybody sees it."""
    found: Record = {}
    try:
        with brain.store.change():
            found = take_in(brain, given, maps, for_real=False)
            raise _OnlyLooked
    except _OnlyLooked:
        return found


def _read(file: Path) -> object:
    try:
        return json.loads(file.read_text())
    except OSError as error:
        raise SystemExit(f"{names.spoken()}: {file} can't be read: {error.strerror}") from None
    except ValueError:
        raise SystemExit(f"{names.spoken()}: {file} is damaged or isn't an export") from None


def read_files(source: Path) -> object:
    """An export, or the folder where the Mac app keeps its own files."""
    if not source.is_dir():
        return _read(source)
    parts = {name: source / f"organizer-{name}.json" for name in ("memory", "plan")}
    if not any(f.exists() for f in parts.values()):
        raise SystemExit(f"{names.spoken()}: no organizer-memory.json or organizer-plan.json in {source}")
    return {"format": FORMAT, "version": 1, **{name: _read(f) if f.exists() else {} for name, f in parts.items()}}
