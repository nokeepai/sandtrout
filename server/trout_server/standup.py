"""Every agent in one call, and what happened while the user was away."""

import re
import time
from collections import Counter
from datetime import datetime

from . import agents, approvals, board, desk, facts, groups, messages, plan, work
from .brain import Brain, age, one_line
from .errors import Refused
from .store import Record

IDLE_WITH_WORK = 1200.0
LONGEST_LOOK_BACK = 7 * 86_400.0
WITHOUT_WORDS = 8 * 3600.0


async def tell(brain: Brain, args: Record) -> str:
    now = time.time()
    since = _start(args["since"], desk.last_left(brain, now), now) if args.get("since") else None
    shown = [a for a in _chosen(brain, args.get("terminals")) if agents.is_live(a) and not desk.is_organizer(a)]
    read = await work.read(shown)
    parts = [_since(brain, since, now)] if since is not None else []
    return "\n\n".join([*parts, _now(brain, sorted(shown, key=lambda a: a["created_at"]), read, now)])


def _chosen(brain: Brain, names: object) -> list[Record]:
    if names is None or names == []:
        return brain.store.all("agent")
    if not isinstance(names, list) or not all(isinstance(n, str) for n in names):
        raise Refused("bad_request", "terminals is a list of labels")
    members = [m for n in names if n.startswith("#") for m in groups.find(brain, n)["members"]]
    chosen = [brain.store.get("agent", m) for m in members] + [agents.find(brain, n) for n in names if not n.startswith("#")]
    return list({a["id"]: a for a in chosen if a}.values())


# Now

def _now(brain: Brain, shown: list[Record], read: dict[str, work.Work | None], now: float) -> str:
    counts = Counter(a["state"] for a in shown)
    lines = [f"{len(shown)} makers: " + ", ".join(f"{n} {state}" for state, n in sorted(counts.items())) if shown else "No makers run."]
    lines += [_agent(brain, a, shown, read, now) for a in shown]
    names = {a["id"]: a for a in brain.store.all("agent")}
    for group in brain.store.all("group"):
        members = [names[m] for m in group["members"] if agents.is_live(names.get(m))]
        lead = names.get(group["lead"] or "")
        lines.append(f"ring #{group['name']}: " + (", ".join(f"@{m['label']} {m['state']}" for m in members) or "nobody runs")
                     + (f" · lead @{lead['label']}" if lead else " · no lead") + (" · paused" if group["paused"] else ""))
    ended = [a for a in names.values() if a["state"] == "exited" and now - a["state_since"] < 86_400]
    if ended:
        lines.append("ended in the last day: " + ", ".join(f"@{a['label']}" + (f" ({one_line(a['last_error'], 60)})" if a["last_error"] else "")
                                                          for a in sorted(ended, key=lambda a: -a["state_since"])[:8]))
    board = plan.for_standup(brain, now)
    return "\n".join([*lines, *([board] if board else [])])


def _agent(brain: Brain, agent: Record, shown: list[Record], read: dict[str, work.Work | None], now: float) -> str:
    state = f"{agent['state']} {age(agent['state_since'], now)}"
    if agent["state"] == "unknown":
        state = f"UNKNOWN, was {agent.get('state_before')} ({agent['unknown_reason']})"
    elif agent["quiet"]:
        state += " (silent and still for minutes)"
    line = [f"@{agent['label']} [{agent['kind']}] {state}", *([agent["branch"]] if agent["branch"] else [])]
    if agent["state"] == "working" and agent["activity"]:
        line.append("doing: " + one_line(agent["activity"], 70))
    done = read[agent["id"]]
    if done and sum(a["cwd"] == agent["cwd"] for a in shown) > 1:
        line.append("shared checkout totals")
    line.append(done.text() if done else "diff not read")
    notes = _notes(brain, agent, now) + _blockers(brain, agent, shown, read, now)
    return " · ".join(filter(None, line)) + ("\n    " + " · ".join(notes) if notes else "")


def _notes(brain: Brain, agent: Record, now: float) -> list[str]:
    asked = max(messages.of_target(brain, agent["id"], "read"), key=lambda m: m["state_at"], default=None)
    notes = [f"asked by {asked['sender']['label']} {age(asked['state_at'], now)} ago: {one_line(asked['text'], 120)}"] if asked else []
    if agent.get("status"):
        notes.append(f"says: {agent['status']}")
    if agent["last_reply"]:
        old = agent["state"] in ("working", "needs_you") and not agent.get("waits_for")
        when = "last report, before the current work" if old else f"last report {age(agent['state_since'], now)} ago" if agent["state"] == "idle" else "last report"
        notes.append(f"{when}: {one_line(agent['last_reply'], 160)}")
    held = board.held_by(brain, agent["id"])
    notes += [fact for fact in (facts.todos_text(agent), facts.tests_text(agent), facts.usage_text(agent)) if fact]
    return notes + ([f"claims {one_line(', '.join(held), 120)}"] if held else [])


def same_files(agent: Record, shown: list[Record], read: dict[str, work.Work | None]) -> list[str]:
    done, same = read[agent["id"]], []
    for other in shown:
        theirs = read[other["id"]]
        if done and theirs and other["project"] == agent["project"] and other["cwd"] != agent["cwd"] and (both := sorted(done.changed & theirs.changed)):
            same.append(f"@{other['label']} ({', '.join(both[:3])}{', …' if len(both) > 3 else ''})")
    return same


def _blockers(brain: Brain, agent: Record, shown: list[Record], read: dict[str, work.Work | None], now: float) -> list[str]:
    waited, done = now - agent["state_since"], read[agent["id"]]
    found = []
    if agent["state"] == "needs_you":
        found.append(f"BLOCKED {age(agent['state_since'], now)}: {one_line(agent['reason'] or 'a question in its terminal')}")
    elif agent["state"] == "failed":
        found.append(f"FAILED: {one_line(agent['last_error'] or 'its turn ended with an error', 120)}")
    elif agent["state"] == "idle" and done and done.uncommitted and waited >= IDLE_WITH_WORK:
        found.append(f"idle with {done.uncommitted} uncommitted files")
    if same := same_files(agent, shown, read):
        found.append("same files as " + ", ".join(same))
    return found + [f"plan {t['id']}: {one_line(t['title'], 50)}" for t in plan.running_on(brain, agent["id"])[:1]]


# Since

def _start(raw: object, last: float | None, now: float) -> float:
    text = str(raw).strip()
    if text.lower() == "last":
        start = last or now - WITHOUT_WORDS
    elif spell := re.fullmatch(r"(\d+(?:\.\d+)?)([smhd])", text.lower()):
        start = now - float(spell[1]) * {"s": 1, "m": 60, "h": 3600, "d": 86_400}[spell[2]]
    else:
        try:
            start = datetime.fromisoformat(text).timestamp()
        except ValueError:
            raise Refused("bad_request", f'since: couldn\'t read "{one_line(text, 40)}"; pass "last", a duration like "8h" or an ISO time') from None
    return max(start, now - LONGEST_LOOK_BACK)


def _names(labels: list[str], most: int = 4) -> str:
    return ", ".join(f"@{label}" for label in labels[:most]) + (f" +{len(labels) - most}" if len(labels) > most else "")


def _since(brain: Brain, start: float, now: float) -> str:
    lines = [*_since_agents(brain, start), *_since_plan(brain, start), *_since_approvals(brain, start), *_since_messages(brain, start)]
    when = datetime.fromtimestamp(start).strftime("%H:%M" if now - start < 86_400 else "%b %d %H:%M")
    return "\n".join([f"Since {when} ({age(start, now)} ago):", *(lines or ["- nothing happened"])])


def _since_agents(brain: Brain, start: float) -> list[str]:
    lines, everyone = [], [a for a in brain.store.all("agent") if not desk.is_organizer(a)]
    if started := [a["label"] for a in everyone if a["created_at"] >= start]:
        lines.append(f"- started {len(started)}: {_names(started)}")
    ends = [e["data"] for e in brain.store.events_of("turn.ended", start)]
    turns = Counter(e["label"] for e in ends if not e["error"]).most_common()
    if turns:
        last = next(e["text"] for e in reversed(ends) if e["label"] == turns[0][0] and not e["error"])
        total = sum(n for _, n in turns)
        lines.append(f"- finished {total} turn{'' if total == 1 else 's'}: " + ", ".join(f"@{label} {n}" for label, n in turns[:4])
                     + (f" +{len(turns) - 4}" if len(turns) > 4 else "") + (f" (@{turns[0][0]} last: {one_line(last, 80)})" if last else ""))
    stops = [f"@{e['label']} {one_line(e['text'], 50)}" for e in ends if e["error"]]
    stops += [f"@{a['label']} exited" + (f": {one_line(a['last_error'], 50)}" if a["last_error"] else "")
              for a in everyone if a["state"] == "exited" and a["state_since"] >= start and a["exit_code"] != 0]
    if stops:
        lines.append(f"- FAILED or exited {len(stops)}: " + "; ".join(stops[-3:]) + (f"; +{len(stops) - 3} earlier" if len(stops) > 3 else ""))
    return lines


def _since_plan(brain: Brain, start: float) -> list[str]:
    parts = []
    for status in ("done", "blocked", "failed"):
        ids = [t["id"] for t in plan.tasks(brain) if t["status"] == status and t["status_at"] >= start]
        if ids:
            parts.append(f"{len(ids)} {status} ({', '.join(ids[:5])}{', …' if len(ids) > 5 else ''})")
    return ["- plan: " + ", ".join(parts)] if parts else []


def _since_approvals(brain: Brain, start: float) -> list[str]:
    recent = [a for a in brain.store.all("approval") if a["created_at"] >= start]
    answered, lapsed = sum(a["state"] in ("allowed", "denied") for a in recent), sum(a["state"] in ("expired", "withdrawn") for a in recent)
    waiting = [a["agent_label"] for a in approvals.pending(brain)]
    if not recent and not waiting:
        return []
    return [f"- approvals: {answered} answered" + (f", {lapsed} left to the CLI's own prompt or withdrawn" if lapsed else "")
            + (f"; WAITING on the user now: {_names(waiting)}" if waiting else "; none waiting")]


def _since_messages(brain: Brain, start: float) -> list[str]:
    counts = Counter({"delivered": "read"}.get(m["state"], m["state"]) for m in brain.store.all("message") if m["state_at"] >= start)
    parts = [f"{counts[state]} {word}" for state, word in (("read", "delivered"), ("refused", "NOT delivered"),
                                                          ("uncertain", "uncertain, check before resending"), ("queued", "still queued")) if counts[state]]
    return ["- messages: " + ", ".join(parts)] if parts else []
