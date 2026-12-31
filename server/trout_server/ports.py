"""Which ports each agent's own processes listen on, so a window can open the dev server it started."""

import ipaddress
import os
from pathlib import Path

from . import adapters, legacy_names
from .store import Record

PROC = Path("/proc")
MOST = 20


def _address(raw: str) -> str:
    # The kernel prints each 32-bit word in the machine's byte order.
    words = [bytes.fromhex(raw[i:i + 8])[::-1] for i in range(0, len(raw), 8)]
    return str(ipaddress.ip_address(b"".join(words)))


def listening() -> dict[str, Record]:
    """This user's listening sockets, by inode."""
    found: dict[str, Record] = {}
    for table in ("tcp", "tcp6"):
        try:
            rows = (PROC / "net" / table).read_text().splitlines()[1:]
        except OSError:
            continue
        for row in rows:
            fields = row.split()
            if fields[3] == "0A" and int(fields[7]) == os.getuid():
                address, port = fields[1].split(":")
                found[fields[9]] = {"port": int(port, 16), "address": _address(address)}
    return found


def agent_of(process: Path) -> str | None:
    """The agent a process belongs to. What an agent starts inherits its variables, also after its parent is gone."""
    for variable in (process / "environ").read_bytes().split(b"\0"):
        name, _, value = variable.decode(errors="replace").partition("=")
        if name in legacy_names.AGENT_NAMES:
            return value
    return None


def by_agent(sockets: dict[str, Record]) -> dict[str, list[Record]]:
    found: dict[str, dict[tuple[int, str], Record]] = {}
    for process in PROC.iterdir() if sockets else ():
        if not process.name.isdigit():
            continue
        try:
            links = [os.readlink(entry) for entry in os.scandir(process / "fd")]
            mine = [sockets[link[8:-1]] for link in links if link.startswith("socket:[") and link[8:-1] in sockets]
            # The CLI's own sockets are no dev server.
            owner = agent_of(process) if mine and (process / "comm").read_text().strip() not in adapters.KINDS else None
        except OSError:
            continue  # it ended meanwhile, or is another user's
        if owner:
            found.setdefault(owner, {}).update({(s["port"], s["address"]): s for s in mine})
    return {agent: [sockets_[key] for key in sorted(sockets_)][:MOST] for agent, sockets_ in found.items()}
