"""Who is at the other end of a socket."""

import hashlib
import hmac
import os
import secrets
import socket
import struct
import uuid
from pathlib import Path

from . import legacy_names
from .agents import is_live
from .brain import Brain
from .errors import Refused
from .store import Record

COMMAND_LINE = "cli"


def _hash(token: str) -> str:
    return hashlib.sha256(token.encode()).hexdigest()


def add_client(brain: Brain, name: str) -> str:
    """A new window's token. Only its hash is kept, so this is the one time it can be shown."""
    token = secrets.token_urlsafe(32)
    brain.store.add_client(str(uuid.uuid4()), name, _hash(token))
    return token


def ensure_command_line(brain: Brain) -> None:
    """The command line on the server is a window too, with its token in a file of this user."""
    names = [c["name"] for c in brain.store.clients()]
    if COMMAND_LINE in names and brain.paths.client_token.exists():
        return
    if COMMAND_LINE in names:
        brain.store.remove_client(COMMAND_LINE)
    brain.paths.client_token.unlink(missing_ok=True)
    handle = os.open(brain.paths.client_token, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600)
    with os.fdopen(handle, "w") as file:
        file.write(add_client(brain, COMMAND_LINE))


def client(brain: Brain, token: object) -> Record:
    found = brain.store.client_by_hash(_hash(token)) if isinstance(token, str) and token else None
    if found is None:
        raise Refused("unauthorized", "this window's token isn't valid")
    brain.store.client_seen(found[0])
    return {"kind": "client", "id": found[0], "label": found[1]}


def agent(brain: Brain, agent_id: object, token: object) -> Record:
    record = brain.store.get("agent", agent_id) if isinstance(agent_id, str) else None
    if record is None or not isinstance(token, str) or not hmac.compare_digest(token.encode(), brain.token(record).encode()):
        raise Refused("unauthorized", "this maker's token isn't valid")
    if not is_live(record):
        raise Refused("unauthorized", "this maker has ended")
    return record


def peer(connection: socket.socket) -> tuple[int, int]:
    pid, uid, _ = struct.unpack("3i", connection.getsockopt(socket.SOL_SOCKET, socket.SO_PEERCRED, struct.calcsize("3i")))
    return pid, uid


def refuse_agents(brain: Brain, pid: int) -> None:
    """A window opened by an agent could answer that agent's own requests. The kernel names the process,
    and its ancestors and their environment say whether an agent started it. A program that hides both
    gets past this: only a separate Linux account would stop it (docs/server-brain.md, decision 1)."""
    first = True
    for _ in range(64):
        names = _variable_names(pid)
        # Under every name it ever had: an agent that runs now must not pass because the name changed.
        if not names.isdisjoint(legacy_names.AGENT_NAMES) or first and not names.isdisjoint(legacy_names.APP_AGENT_NAMES) and not brain.config.accept_app_agents:
            raise Refused("agent_not_allowed", "makers can't open a window on the brain")
        first, pid = False, _parent(pid)
        if pid <= 1:
            return
    # Nobody's own shell is this deep. An agent could nest that many to get past the look.
    raise Refused("agent_not_allowed", "too many programs started one another to say who opens this window")


def _variable_names(pid: int) -> set[str]:
    try:
        return {entry.split(b"=", 1)[0].decode(errors="replace") for entry in Path(f"/proc/{pid}/environ").read_bytes().split(b"\0")}
    except OSError:
        return set()


def _parent(pid: int) -> int:
    try:
        # The name before it can hold spaces and brackets, so count from its last bracket.
        return int(Path(f"/proc/{pid}/stat").read_text().rsplit(")", 1)[1].split()[1])
    except (OSError, ValueError, IndexError):
        return 0
