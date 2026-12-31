"""What every part of the brain shares, and the small helpers they all use."""

import asyncio
import hashlib
import hmac
import json
import logging
import os
import re
import secrets
import time
from collections import Counter
from collections.abc import Callable, Coroutine
from dataclasses import dataclass, field
from typing import Any

from . import legacy_names, names
from .errors import Refused
from .paths import Paths
from .store import Record, Store
from .tmux import Tmux

log = logging.getLogger(names.PROGRAM)

MAX_MESSAGE = 8000
ENDED = ("exited",)


@dataclass
class Config:
    """config.json in the brain's folder. Everything has a default; the file need not exist."""
    tmux_socket: str = legacy_names.TMUX_SOCKET
    programs: dict[str, list[str]] = field(default_factory=dict)
    environment: dict[str, dict[str, str]] = field(default_factory=dict)
    # Lets a window be opened from inside one of the Mac app's agents. Only for tests.
    accept_app_agents: bool = False
    # One agent may be the organizer (Naib) and gets the plan, memory, standup and watches.
    organizer: bool = False
    # Agents may ask the owner for more than a group, and the app carries out what only the Mac can.
    actions: bool = False


@dataclass
class Brain:
    store: Store
    paths: Paths
    tmux: Tmux
    config: Config
    secret: bytes
    # Hooks now waiting for an answer, and when each request was last seen waiting.
    waiting: dict[str, set[asyncio.Future[Record]]] = field(default_factory=dict)
    last_waited: dict[str, float] = field(default_factory=dict)
    # When the text of a message that was never sent was first seen gone from the prompt.
    emptied: dict[str, float] = field(default_factory=dict)
    # When to look again at an agent whose message couldn't go in.
    retry_at: dict[str, float] = field(default_factory=dict)
    delivering: set[str] = field(default_factory=set)
    launching: set[str] = field(default_factory=set)
    # Since when an agent's screen shows a prompt and no work.
    calm_since: dict[str, float] = field(default_factory=dict)
    closing: set[str] = field(default_factory=set)
    # The listening sockets and running agents when ports were last matched to agents.
    ports_seen: set[str] = field(default_factory=set)
    # Commands under way that reach outside, by caller and request_id.
    acting: dict[tuple[str, str], asyncio.Task[Record]] = field(default_factory=dict)
    # One change of the scheduler's tasks at a time.
    scheduling: asyncio.Lock = field(default_factory=asyncio.Lock)
    # Agents whose question is being answered with a key: what their screen shows is about to change.
    pressing: set[str] = field(default_factory=set)
    # Plan tasks whose agent is being started, and whether news for the organizer is being put together.
    starting: set[str] = field(default_factory=set)
    looking: set[str] = field(default_factory=set)  # finished helpers whose prompt is being looked at before they stop
    drafts: dict[str, float] = field(default_factory=dict)  # those with a draft in it, and until when that counts
    telling: bool = False
    # The last measurement of the server, and when the command that waits for an agent was last there.
    load: Record | None = None
    attended: dict[str, float] = field(default_factory=dict)
    # Projects whose old board file was looked at, and who was lately asked to release which file.
    boards_read: set[str] = field(default_factory=set)
    asked_holders: dict[tuple[str, str, str], float] = field(default_factory=dict)
    # Open wait_for calls by agent, and when a program's own record of its usage was last read.
    waits: Counter[str] = field(default_factory=Counter)
    usage_read: dict[str, float] = field(default_factory=dict)
    # The windows now connected, the newest offer last, and the way to the agents' browser each gave. Secret, so only here.
    offers: dict[object, Record | None] = field(default_factory=dict)
    tasks: set[asyncio.Task[None]] = field(default_factory=set)
    started_at: float = field(default_factory=time.time)

    def background(self, work: Coroutine[Any, Any, None]) -> None:
        task = asyncio.get_running_loop().create_task(_guarded(work))
        self.tasks.add(task)
        task.add_done_callback(self.tasks.discard)

    def token(self, agent: Record) -> str:
        """Derived, so the brain stores it nowhere. (Codex keeps its shell's environment, and so this, in its own
        folder, which only the owner can read.) A new generation (each launch) makes the old one worthless."""
        return hmac.new(self.secret, f"agent:{agent['id']}:{agent['generation']}".encode(), hashlib.sha256).hexdigest()

    def checked_id(self, request_id: object) -> str:
        if not isinstance(request_id, str) or not 8 <= len(request_id) <= 100:
            raise Refused("bad_request", "a changing command needs a request_id of 8 to 100 characters")
        return request_id

    def commit(self, caller: str, request_id: str | None, call: object, change: Callable[[], Record]) -> Record:
        """Runs a command once. The change and its answer are saved together, so a repeat after a lost
        reply, or after a crash, gets the same answer."""
        request_id = self.checked_id(request_id)
        with self.store.change():
            earlier = self.store.answered(caller, request_id, call)
            if earlier is not None:
                return earlier
            answer = change()
            self.store.remember_answer(caller, request_id, call, answer)
        return answer


async def _guarded(work: Coroutine[Any, Any, None]) -> None:
    try:
        await work
    except asyncio.CancelledError:
        raise
    except Exception:
        log.exception("a background step failed")


def read_config(paths: Paths) -> Record:
    try:
        values = json.loads(paths.config.read_text())
    except (OSError, ValueError) as error:
        raise SystemExit(f"{names.spoken()}: {paths.config} can't be read: {error}") from None
    if not isinstance(values, dict):
        raise SystemExit(f"{names.spoken()}: {paths.config} must hold one JSON object")
    return values


def load_config(paths: Paths) -> Config:
    if not paths.config.exists():
        return Config()
    values = read_config(paths)
    unknown = set(values) - set(Config.__dataclass_fields__)
    if unknown:
        raise SystemExit(f"{names.spoken()}: config.json has settings this version doesn't know: {', '.join(sorted(unknown))}")
    return Config(**values)


def load_secret(paths: Paths) -> bytes:
    try:
        handle = os.open(paths.secret, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600)
    except FileExistsError:
        secret = paths.secret.read_bytes()
        if len(secret) < 32:
            raise SystemExit(f"{names.spoken()}: {paths.secret} is damaged") from None
        return secret
    with os.fdopen(handle, "wb") as file:
        file.write(secrets.token_bytes(32))
        file.flush()
        os.fsync(file.fileno())
    return paths.secret.read_bytes()


def slug(name: str, what: str = "name") -> str:
    """@labels and #names: lower case, digits and dashes."""
    cleaned = re.sub(r"[^a-z0-9]+", "-", name.lower()).strip("-")[:40].strip("-")
    if not cleaned:
        raise Refused("bad_request", f"that {what} has no letters or digits in it")
    return cleaned


def free_name(wanted: str, taken: set[str]) -> str:
    number, name = 2, wanted
    while name in taken:
        name = f"{wanted}-{number}"
        number += 1
    return name


def text_of(params: Record, key: str, limit: int, required: bool = True) -> str | None:
    value = params.get(key)
    if value is None and not required:
        return None
    if not isinstance(value, str) or not value.strip():
        raise Refused("bad_request", f"{key} is missing")
    if len(value) > limit:
        raise Refused("too_long", f"{key} has {len(value)} characters; at most {limit} are allowed")
    return value


def one_line(text: str, limit: int = 200) -> str:
    line = " ".join(text.split())
    return line if len(line) <= limit else line[:limit - 1] + "…"


def age(then: float | None, now: float | None = None) -> str:
    if then is None:
        return "never"
    seconds = max(0, int((now or time.time()) - then))
    for size, unit in ((86_400, "d"), (3600, "h"), (60, "m")):
        if seconds >= size:
            return f"{seconds // size}{unit}"
    return f"{seconds}s"
