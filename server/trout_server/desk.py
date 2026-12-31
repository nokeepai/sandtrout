"""What the organizer (Naib) hears: watches, the news gathered for it, and when the user last wrote to it.

News is stored with the change it is about and leaves only once the message that carried it has
arrived, so nothing is lost while the organizer is busy, away or resumed. One message carries
everything gathered, so it wakes once.
"""

import re
import time
import uuid
from pathlib import Path

from . import agents, messages, plan, work
from .brain import Brain, age, one_line
from .errors import Refused
from .store import Record

SOON, URGENT, GATHER = 1.0, 0.3, 60.0
AGE_SHOWN_AFTER = 120.0
MOST_NEWS = 50
LONG_WAIT = 300.0
VISIT_GAP = 1800.0
REPLY, REPLY_BUDGET, REPLY_FLOOR = 1500, 4500, 300
_DESK: Record = {"id": "desk", "goal": None, "last_words": None, "words_before": None, "dropped": 0, "waits_told": {}}


def is_organizer(agent: Record) -> bool:
    return bool(agent.get("organizer"))


def organizer(brain: Brain) -> Record | None:
    return next((a for a in brain.store.all("agent") if is_organizer(a) and agents.is_live(a)), None) if brain.config.organizer else None


def own_folder(brain: Brain) -> Path:
    """Where the organizer works when nobody names a folder: its notes are there, and no project."""
    folder = brain.paths.home / "organizer"
    folder.mkdir(mode=0o700, exist_ok=True)
    return folder


def read(brain: Brain) -> Record:
    return {**_DESK, **(brain.store.get("desk", "desk") or {})}


def write(brain: Brain, **fields: object) -> None:
    brain.store.put("desk", {**read(brain), **fields})


# News

def tell(brain: Brain, kind: str, line: str, label: str | None = None, pace: float = SOON, reply: str | None = None, note: str | None = None) -> None:
    """`reply`: the closing words of a finished turn, cut to size once it is known how many share the message."""
    waiting = sorted((n for n in brain.store.all("news") if n["message"] is None), key=lambda n: n["number"])
    if len(waiting) >= MOST_NEWS:
        # An urgent one goes last.
        oldest = min(waiting, key=lambda n: (n["pace"] == URGENT, n["number"]))
        brain.store.remove("news", oldest["id"], "too many")
        write(brain, dropped=read(brain)["dropped"] + 1)
    number = brain.store.next_number("news")
    brain.store.put("news", {"id": f"n{number}", "number": number, "kind": kind, "line": line, "label": label, "pace": pace, "reply": reply,
                             "note": note, "at": time.time(), "message": None})


def excerpt(text: str, limit: int) -> str:
    """On one line, without Markdown noise and code. Past the limit it keeps the opening and the end, where the conclusion is."""
    lines = (re.sub(r"\*\*|`", "", line).strip("#> \t") for line in re.sub(r"```.*?(```|\Z)", "\n[code]\n", text, flags=re.S).splitlines())
    flat = " ".join(" / ".join(line for line in lines if line).split())
    if len(flat) <= limit:
        return flat
    head = (limit - 3) * 2 // 3
    return f"{flat[:head].rsplit(' ', 1)[0]} … {flat[-(limit - 3 - head):].split(' ', 1)[-1]}"


def _due(brain: Brain, now: float) -> list[Record]:
    waiting = sorted((n for n in brain.store.all("news") if n["message"] is None), key=lambda n: n["number"])
    return waiting if any(now - n["at"] >= n["pace"] for n in waiting) else []


def _settle_told(brain: Brain) -> bool:
    """Forgets news that has arrived. False while a message is still on its way: the rest gathers meanwhile."""
    is_free = True
    for news in brain.store.all("news"):
        if news["message"] is None:
            continue
        message = brain.store.get("message", news["message"])
        if message and message["state"] in ("refused", "uncertain"):
            brain.store.update("news", news["id"], message=None)  # hearing it twice does less harm than never
        elif message and message["state"] in messages.OPEN:
            is_free = False
        else:
            brain.store.remove("news", news["id"], "told")
    return is_free


def tick(brain: Brain) -> None:
    now, me = time.time(), organizer(brain)
    with brain.store.change():
        _long_waits(brain, now)
        is_free = _settle_told(brain)
    if me and is_free and not brain.telling and me["state"] in ("idle", "working", "failed") and (news := _due(brain, now)):
        brain.telling = True
        brain.background(_tell_all(brain, me["id"], news))


async def _tell_all(brain: Brain, organizer_id: str, news: list[Record]) -> None:
    try:
        finished = {n["label"]: brain.store.get("agent", n["label"]) for n in news if n["kind"] == "finished"}
        facts = await work.read(list(filter(None, finished.values())))
        with brain.store.change():
            me = brain.store.get("agent", organizer_id)
            news = [n for n in news if brain.store.get("news", n["id"])]
            if not agents.is_live(me) or not news:
                return
            sent = messages.create(brain, messages.TAKO, me, _compose(brain, news, facts, time.time()), "now")
            for item in news:
                brain.store.update("news", item["id"], message=sent["id"])
            write(brain, dropped=0)
    finally:
        brain.telling = False


def _compose(brain: Brain, news: list[Record], facts: dict[str, work.Work | None], now: float) -> str:
    finishes = sum(n["kind"] == "finished" for n in news)
    share = REPLY if finishes <= 3 else max(REPLY_FLOOR, REPLY_BUDGET // finishes)
    lines, room = [], messages.MAX_MESSAGE - 300
    for item in news:
        line = _line(item, facts, share, now)
        lines.append(line if len(line) <= room // len(news) else line[:room // len(news) - 1] + "…")
    dropped = read(brain)["dropped"]
    older = f" ({dropped} older updates left out; standup shows the current state)" if dropped else ""
    return (lines[0] if len(lines) == 1 else f"{len(lines)} updates: " + " ".join(f"[{i}] {line}" for i, line in enumerate(lines, 1))) + older


def _line(item: Record, facts: dict[str, work.Work | None], share: int, now: float) -> str:
    line = f"({age(item['at'], now)} ago) {item['line']}" if now - item["at"] > AGE_SHOWN_AFTER else item["line"]
    if item["kind"] == "finished":
        line += excerpt(item["reply"], share) if item["reply"] else "its turn ended without a message (read_agent shows its screen)"
        done = facts.get(item["label"])
        line += f" [{done.text()}]" if done and done.text() else "" if done else " [diff not read]"
    return line + (f" (your note: {item['note']})" if item["note"] else "")


# Watches

def watch(brain: Brain, agent: Record, note: str | None, repeat: bool) -> str:
    if is_organizer(agent) or not agents.is_live(agent):
        raise Refused("bad_request", "only another maker that runs can be watched")
    brain.store.put("watch", {"id": agent["id"], "note": note or None, "repeat": repeat, "message": None})
    said = f"you'll get a message when @{agent['label']} finishes {'each turn, until it ends' if repeat else 'its turn'}"
    if agent["state"] == "idle":
        said += f". It isn't working now: idle for {age(agent['state_since'])}. The message comes only after its next turn"
    return said


def wrote(brain: Brain, agent: Record, message: Record) -> None:
    """The organizer hears the answer to what it sent, without asking for a watch."""
    before = brain.store.get("watch", agent["id"])
    brain.store.put("watch", {"note": None, "repeat": False, **(before or {}), "id": agent["id"], "message": message["id"]})


def _follows(brain: Brain, agent: Record) -> bool:
    return brain.store.get("watch", agent["id"]) is not None or \
        any(t["owner"] == agent["id"] and t["status"] == "running" for t in brain.store.all("task"))


def turn_ended(brain: Brain, agent: Record, reply: str | None, error: str | None, is_late: bool, at: float) -> None:
    if is_organizer(agent):
        if reply:  # its side of the conversation with the user, whole
            brain.store.put("reply", {"id": str(uuid.uuid4()), "agent": agent["id"], "text": reply, "at": at})
        return
    plan.turn_ended(brain, agent, reply, error, is_late)
    brain.store.note("turn.ended", {"id": agent["id"], "label": agent["label"], "error": bool(error), "text": one_line(error or reply or "", 200)})
    seen = brain.store.get("watch", agent["id"])
    if seen is None:
        return
    if error:
        tell(brain, "failed", f"@{agent['label']} failed: {one_line(error, 500)}", agent["id"], URGENT, note=seen["note"])
    else:
        tell(brain, "finished", f"@{agent['label']} finished: ", agent["id"], reply=reply or "", note=seen["note"])
    sent = brain.store.get("message", seen["message"]) if seen["message"] else None
    # This may be the end of the turn before the one that answers what the organizer sent.
    if not seen["repeat"] and not (sent and sent["state"] in (*messages.OPEN, "delivered") and not error):
        brain.store.remove("watch", agent["id"], "told")


def ended(brain: Brain, agent: Record, error: str | None) -> None:
    plan.owner_ended(brain, agent)
    seen = brain.store.get("watch", agent["id"])
    if seen is None:
        return
    back = ", as the server restarted; it is coming back" if agent["lost"] else f": {one_line(error, 500)}" if error else ""
    tell(brain, "exited", f"@{agent['label']} exited{back}", agent["id"], note=seen["note"])
    if not agent["lost"]:
        brain.store.remove("watch", agent["id"], "ended")


def _long_waits(brain: Brain, now: float) -> None:
    told, still = read(brain)["waits_told"], {}
    for agent in brain.store.all("agent"):
        if agent["state"] != "needs_you" or is_organizer(agent):
            continue
        since, why = agent["state_since"], one_line(agent["reason"] or "a question in its terminal")
        if told.get(agent["id"]) == since:
            still[agent["id"]] = since
        elif agent["last_heard"] is None and agent["started_by"]:
            still[agent["id"]] = since
            tell(brain, "needs_you", f"@{agent['label']} is waiting before it could start: {why}. "
                 "Only the user can answer it. Don't send it input", agent["id"], URGENT)
        elif now - since >= LONG_WAIT and _follows(brain, agent):
            still[agent["id"]] = since
            tell(brain, "waiting", f"@{agent['label']} has waited {int((now - since) / 60)} min on the user: {why}. "
                 "Remind them, or unblock what depends on it", agent["id"])
    if still != told:
        write(brain, waits_told=still)


# The user

def prompted(brain: Brain, agent: Record, seen: list[Record]) -> None:
    """The user wrote to the organizer, in its terminal or from a window. Words close together are one visit."""
    if not is_organizer(agent) or seen and all(m["sender"]["kind"] != "client" for m in seen):
        return
    desk, now = read(brain), time.time()
    gone = desk["last_words"] and now - desk["last_words"] > VISIT_GAP
    write(brain, last_words=now, words_before=desk["last_words"] if gone else desk["words_before"])


def last_left(brain: Brain, now: float) -> float | None:
    desk = read(brain)
    if desk["last_words"] is None or now - desk["last_words"] > VISIT_GAP:
        return desk["last_words"]
    return desk["words_before"]
