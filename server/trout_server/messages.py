"""Messages: who may write to whom, and what each message's state means.

queued -> sending -> delivered -> read. Or cancelled, refused, uncertain. While `sending`, `step`
says how far it got: "typing" (perhaps in the prompt, Return not pressed) or "submitting" (Return
is next, or was pressed). delivery.py moves them; nothing here touches a terminal.
"""

import time

from . import screen
from .agents import is_live
from .brain import Brain, MAX_MESSAGE
from .errors import Refused
from .store import Record

OPEN = ("queued", "sending")
AWAITING_READ = ("sending", "delivered", "uncertain")
TAKO: Record = {"kind": "tako", "id": None, "label": "Sandtrout"}


def create(brain: Brain, sender: Record, target: Record, text: str, when: str = "idle", group: Record | None = None,
           post_id: str | None = None, from_lead: bool = False, origin: str | None = None) -> Record:
    text = screen.clean(text)
    if not text:
        raise Refused("bad_request", "the message is empty")
    if len(text) > MAX_MESSAGE:
        raise Refused("too_long", f"the message has {len(text)} characters; at most {MAX_MESSAGE} are allowed. Write a file and send its path")
    if when not in ("idle", "now"):
        raise Refused("bad_request", 'when must be "idle" or "now"')
    number, now = brain.store.next_number("messages"), time.time()
    message = {"id": f"m{number}", "number": number, "sender": sender, "target": target["id"], "target_label": target["label"], "text": text,
               "typed": _as_typed(sender, group, text, origin), "group": group["id"] if group else None, "post_id": post_id, "when": when,
               "from_lead": from_lead, "state": "queued", "step": None, "overtaken": False, "reason": None, "created_at": now, "state_at": now,
               "carries": [],
               "conversation": target["conversation"]}
    if not is_live(target):
        message |= {"state": "refused", "reason": f"@{target['label']} has ended"}
    return brain.store.put("message", message)


def _as_typed(sender: Record, group: Record | None, text: str, origin: str | None = None) -> str:
    """An agent's words always say whose they are, which also keeps them from being read as a /command.
    `origin`: where a writer from another group belongs, as the reader can't look that up."""
    if sender["kind"] == "client":
        return text
    to_group = f" to #{group['name']}" if group else ""
    from_where = f" (a maker, not the user; {origin})" if origin else ""
    return f"Message from {'@' + sender['label'] if sender['kind'] == 'agent' else 'Sandtrout'}{from_where}{to_group}: {text}"


def move(brain: Brain, message: Record, state: str, reason: str | None = None, step: str | None = None) -> Record:
    changed = {"state": state, "reason": reason, "step": step, "overtaken": False}
    if state != message["state"]:
        changed["state_at"] = time.time()
    return brain.store.update("message", message["id"], **changed)


def of_target(brain: Brain, agent_id: str, *states: str) -> list[Record]:
    found = [m for m in brain.store.all("message") if m["target"] == agent_id and m["state"] in states]
    return sorted(found, key=lambda m: m["number"])


def cancel(brain: Brain, message: Record) -> Record:
    if message["state"] != "queued":
        raise Refused("too_late", f"{message['id']} is {message['state']}, so it can't be taken back", state=message["state"])
    return move(brain, message, "cancelled")


def read_by(brain: Brain, agent: Record, prompt: str, at: float) -> list[Record]:
    """The agent's prompt hook reported `prompt`: the messages in it have been read. Each is cut out once
    found, so one prompt never counts for two messages with the same text. A message that lay unsent in
    the prompt when something else was sent is marked: it may have gone along, changed."""
    rest, seen = screen.squash(prompt), []
    for message in of_target(brain, agent["id"], *AWAITING_READ):
        if message["state"] == "sending" and message["step"] is None:
            continue
        needle = screen.squash(message["typed"])
        start = rest.find(needle)
        if start >= 0:
            rest = rest[:start] + "\n" + rest[start + len(needle):]
            seen.append(move(brain, message, "read"))
        elif message["step"] == "typing" and at > message["state_at"]:
            brain.store.update("message", message["id"], overtaken=True)
    return seen


def read_midway(brain: Brain, agent: Record, last_prompt: str, at: float) -> None:
    """agy takes a message into a running turn without a prompt hook. Its next hook names the words, so they were read."""
    words = screen.squash(last_prompt)
    for message in of_target(brain, agent["id"], "delivered", "uncertain"):
        if message["state_at"] < at and screen.squash(message["typed"]) in words:
            move(brain, message, "read")


def target_gone(brain: Brain, agent: Record) -> None:
    for message in of_target(brain, agent["id"], *OPEN):
        if message["step"] == "submitting":
            move(brain, message, "uncertain", "the maker ended just as it was sent")
        elif agent["keep"]:
            move(brain, message, "queued", "waits until the maker is back")
        else:
            move(brain, message, "refused", f"@{agent['label']} ended before it arrived")
