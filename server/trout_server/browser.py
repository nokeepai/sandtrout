"""The agents' browser, which runs on the owner's Mac: who may use it now, and by which way.

A window offers it for as long as it is connected. The passes in an offer are secrets of the Mac.
They live in memory only: never in the store, an event, a log or a file.
"""

import asyncio
import json
import os
import re

from .brain import Brain
from .errors import Refused
from .store import Record

# An agent that just started may not be in the window's offer yet.
PATIENCE = 5.0
MOST_AGENTS, MOST_TOOLS, MOST_INSTRUCTIONS = 1000, 200, 20_000
AWAY = "The browser runs on the owner's Mac, and Sandtrout isn't connected there now. Go on without it, and say what you couldn't check."
OFF = "The owner switched the makers' browser off. Go on without it, and say what you couldn't check."
_NAME = re.compile(r"[A-Za-z0-9_]{1,64}")
# They become HTTP headers.
_SECRET = re.compile(r"[\x21-\x7e]{1,4096}")


def _passes(params: Record) -> dict[str, Record]:
    port, given = params.get("port"), params.get("agents")
    if type(port) is not int or not 1 <= port <= 65_535:
        raise Refused("bad_request", "port is the tunnel's end on this server")
    if not isinstance(given, list) or len(given) > MOST_AGENTS:
        raise Refused("bad_request", f"agents is a list of at most {MOST_AGENTS}")  # rebrand:keep: the names of its fields
    passes = {}
    for one in given:
        parts = [one.get(key) for key in ("agent", "session", "token")] if isinstance(one, dict) else []
        if not parts or not all(isinstance(part, str) and _SECRET.fullmatch(part) for part in parts):
            raise Refused("bad_request", "every agent needs agent, session and token")  # rebrand:keep: the names of its fields
        passes[parts[0]] = {"url": f"http://127.0.0.1:{port}/browser", "headers": {"X-HT-Session": parts[1], "Authorization": f"Bearer {parts[2]}"}}
    return passes


def _described(params: Record) -> Record | None:
    """What the browser can do. None when the window didn't say."""
    if params.get("tools") is None:
        return None
    tools, read_only, instructions = params["tools"], params.get("read_only") or [], params.get("instructions") or ""
    if not isinstance(tools, list) or len(tools) > MOST_TOOLS or not all(isinstance(t, dict) and _is_name(t.get("name")) for t in tools):
        raise Refused("bad_request", f"tools is a list of at most {MOST_TOOLS} tools with a name")
    if not isinstance(read_only, list) or not all(_is_name(name) for name in read_only):
        raise Refused("bad_request", "read_only is a list of tool names")
    if not isinstance(instructions, str) or len(instructions) > MOST_INSTRUCTIONS:
        raise Refused("bad_request", f"instructions is a text of at most {MOST_INSTRUCTIONS} characters")
    return {"tools": tools, "read_only": read_only, "instructions": instructions}


def _is_name(value: object) -> bool:
    return isinstance(value, str) and bool(_NAME.fullmatch(value))


def _keep(brain: Brain, described: Record) -> None:
    """So that an agent that starts while the Mac is away sees its tools. Written only when it changed: running agents look at it."""
    file, body = brain.paths.browser, json.dumps(described)  # plain ASCII: half a character in a text would not go into a file
    if file.exists() and file.read_text(encoding="utf-8") == body:
        return
    new = file.with_suffix(".new")
    with open(os.open(new, os.O_CREAT | os.O_WRONLY | os.O_TRUNC, 0o600), "w", encoding="utf-8") as out:
        out.write(body)
    new.replace(file)


def read_only(brain: Brain) -> list[str]:
    try:
        return json.loads(brain.paths.browser.read_text(encoding="utf-8"))["read_only"]
    except (OSError, ValueError, KeyError):
        return []


# Windows

def connected(brain: Brain, window: object) -> None:
    brain.offers[window] = None


def gone(brain: Brain, window: object) -> None:
    brain.offers.pop(window, None)


def offer(brain: Brain, window: object, params: Record) -> Record:
    """Replaces what this window offered before. A bad offer changes nothing."""
    if params.get("state") not in ("on", "off"):
        raise Refused("bad_request", "state is on or off")
    is_on = params["state"] == "on"
    passes, described = _passes(params) if is_on else {}, _described(params)
    if described:
        _keep(brain, described)
    # It keeps its place: all windows offer again when an agent starts, and that must not move an agent
    # from one Mac's browser to another's in the middle of a page.
    brain.offers[window] = {"is_on": is_on, "passes": passes}
    return {"agents": len(passes)}


# Agents

async def pass_of(brain: Brain, agent_id: str) -> Record:
    deadline = asyncio.get_running_loop().time() + PATIENCE
    while True:
        # The window that connected last comes first: the owner sits there.
        offers = [given for given in reversed(brain.offers.values()) if given]
        found = next((given["passes"][agent_id] for given in offers if agent_id in given["passes"]), None)
        if found:
            return found
        if any(not given["is_on"] for given in offers):
            raise Refused("off", OFF)
        if not brain.offers or asyncio.get_running_loop().time() >= deadline:
            raise Refused("mac_away", AWAY)
        await asyncio.sleep(0.2)
