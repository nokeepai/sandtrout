"""Agents that were closed: to find again, and to open on their conversation. And a group's messages in one place."""

import asyncio
import os
import time
from pathlib import Path

from . import agents, facts
from .brain import Brain, age, one_line, text_of
from .errors import Refused
from .store import Record

MOST_CLOSED = 300
KEPT_DAYS = 90
MOST_SEARCHED = 60
LEFT_OUT = ("activity", "ports", "ports_before", "waits_for", "running", "left_running", "reason", "status")


def remember(brain: Brain, agent: Record, why: str) -> None:
    if not agent["can_resume"] or agent.get("organizer"):
        return  # nothing to go on with
    first = min((m for m in brain.store.all("message") if m["target"] == agent["id"]), key=lambda m: m["number"], default=None)
    brain.store.put("closed", {**{k: v for k, v in agent.items() if k not in LEFT_OUT}, "first_task": one_line(first["text"], 500) if first else None,
                               "closed_at": time.time(), "closed_because": why})
    kept = sorted(brain.store.all("closed"), key=lambda a: a["closed_at"])
    for old in kept[:-MOST_CLOSED] + [a for a in kept[-MOST_CLOSED:] if time.time() - a["closed_at"] > KEPT_DAYS * 86_400]:
        brain.store.remove("closed", old["id"], "old")


def _transcript(brain: Brain, agent: Record) -> Path | None:
    """Where its program keeps the conversation. Only ever read."""
    place, thread = facts.environment(brain, agent["kind"]), str(agent["conversation"])
    if agent["kind"] == "codex":
        return facts.codex_log(Path(place.get("CODEX_HOME") or "~/.codex").expanduser(), thread)
    if agent["kind"] == "agy":
        found = Path("~/.gemini/antigravity-cli/brain").expanduser() / thread / ".system_generated/logs/transcript_full.jsonl"
        return found if found.exists() else None
    root = Path(place.get("CLAUDE_CONFIG_DIR") or "~/.claude").expanduser() / "projects"
    return next(iter(root.glob(f"*/{thread}.jsonl")), None)


async def _said(file: Path, words: list[str]) -> bool:
    """Whether each word is somewhere in the conversation."""
    for word in words:
        process = await asyncio.create_subprocess_exec("grep", "-q", "-i", "-F", "-e", word, "--", str(file), stdin=asyncio.subprocess.DEVNULL,
                                                       stdout=asyncio.subprocess.DEVNULL, stderr=asyncio.subprocess.DEVNULL, env={**os.environ, "LC_ALL": "C.UTF-8"})
        try:
            if await process.wait() != 0:
                return False
        finally:  # the search as a whole has a time limit
            if process.returncode is None:
                process.kill()
    return True


async def _search(brain: Brain, candidates: list[Record], words: list[str]) -> list[Record]:
    found = []
    for number, agent in enumerate(candidates):
        about = " ".join(str(agent.get(k) or "") for k in ("label", "project", "branch", "first_task", "last_reply", "kind")).lower()
        if all(w in about for w in words):
            found.append(agent)
        elif number < MOST_SEARCHED and (file := await asyncio.to_thread(_transcript, brain, agent)) and await _said(file, words):
            found.append(agent)
    return found


async def closed(brain: Brain, words: str | None, project: str | None = None) -> list[Record]:
    """Newest first: those taken off the list, and those that ended and are still on it."""
    ended = [{**a, "closed_at": a["state_since"], "closed_because": a["last_error"] or "ended"} for a in brain.store.all("agent")
             if not agents.is_live(a) and a["can_resume"] and not a.get("organizer")]
    everything = sorted([*ended, *brain.store.all("closed")], key=lambda a: -a["closed_at"])
    candidates = [a for a in everything if project in (None, a["project"])]
    if not words:
        return candidates
    try:
        return await asyncio.wait_for(_search(brain, candidates, words.lower().split()[:8]), 10)
    except TimeoutError:
        raise Refused("unavailable", "searching took too long; use other words or name the project") from None


async def as_text(brain: Brain, words: str | None, project: str | None) -> str:
    found = await closed(brain, words, project)
    lines = [f"{a['id'][:8]} @{a['label']} [{a['kind']}] {a['project']}{' · ' + a['branch'] if a['branch'] else ''} · {one_line(a['closed_because'], 80)} {age(a['closed_at'])} ago"
             + (f"\n    task: {one_line(a['first_task'], 160)}" if a.get("first_task") else "") + (f"\n    last said: {one_line(a['last_reply'], 200)}" if a["last_reply"] else "")
             for a in found[:15]]
    more = f"\n({len(found) - 15} more; use query)" if len(found) > 15 else ""
    return "\n".join(lines) + more if lines else "No past session matches."


def find(brain: Brain, name: object) -> Record:
    wanted = str(name or "").strip().lstrip("@").lower()
    everything = sorted([a for a in brain.store.all("agent") if not agents.is_live(a)] + brain.store.all("closed"), key=lambda a: -(a.get("closed_at") or a["state_since"]))
    found = next((a for a in everything if len(wanted) >= 8 and a["id"].startswith(wanted)), None) \
        or next((a for a in everything if a["label"] == wanted and wanted not in agents.ORGANIZERS_NAMES), None)
    if found is None:
        raise Refused("not_found", f"no past session {wanted[:40]}")
    return found


def reopen(brain: Brain, name: object) -> Record:
    past = find(brain, name)
    home = past["worktree_from"] or past["cwd"]
    if not Path(home).is_dir():
        raise Refused("not_found", f"its folder {home} is gone")
    if brain.store.get("closed", past["id"]):
        record = {k: v for k, v in past.items() if k not in ("first_task", "closed_at", "closed_because")}
        brain.store.put("agent", {**record, "activity": None, "reason": None, "waits_for": None})
        brain.store.remove("closed", past["id"], "reopened")
    return agents.request_resume(brain, brain.store.get("agent", past["id"]) or past)


# A group's messages

def of_group(brain: Brain, group: Record, limit: int = 100) -> list[Record]:
    """What was posted to the group, and what its members wrote to each other, one entry for each text."""
    members = set(group["members"])
    entries: dict[str, Record] = {}
    for message in sorted(brain.store.all("message"), key=lambda m: m["number"]):
        between = message["sender"].get("id") in members and message["target"] in members
        if message["group"] != group["id"] and not between:
            continue
        entry = entries.setdefault(message["post_id"] or message["id"], {
            "id": message["post_id"] or message["id"], "at": message["created_at"], "sender": message["sender"], "text": message["text"],
            "to_group": bool(message["post_id"]), "targets": []})
        entry["targets"].append({"agent": message["target"], "label": message["target_label"], "message": message["id"], "state": message["state"]})
    return list(entries.values())[-limit:]


def group_text(brain: Brain, group: Record) -> str:
    entries = of_group(brain, group, 40)
    lines = [f"{age(e['at'])} ago, {'@' if e['sender']['kind'] == 'agent' else ''}{e['sender']['label']} to "
             + (f"#{group['name']}" if e["to_group"] else ", ".join("@" + t["label"] for t in e["targets"])) + f": {one_line(e['text'], 600)}" for e in entries]
    while len(lines) > 1 and sum(map(len, lines)) > 12_000:
        lines.pop(0)
    return "\n".join([f"Messages in #{group['name']}, newest last:", *lines]) if lines else f"No messages in #{group['name']} yet."


def checked_words(args: Record) -> str | None:
    return text_of(args, "query", 200, required=False)
