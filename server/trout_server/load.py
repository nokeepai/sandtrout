"""What the server has left, and what each agent's processes hold. Measured when asked."""

import asyncio
import os
import shutil
import time
from pathlib import Path

from . import agents
from .brain import Brain
from .ports import PROC, agent_of
from .store import Record

FRESH = 5.0
GB = 1024 ** 3


def _processor() -> tuple[int, int]:
    """Busy and total ticks since the server started."""
    ticks = [int(n) for n in (PROC / "stat").read_text().split("\n", 1)[0].split()[1:9]]
    return sum(ticks) - ticks[3] - ticks[4], sum(ticks)


def _memory() -> tuple[int, int]:
    rows = dict(line.split(":", 1) for line in (PROC / "meminfo").read_text().splitlines())
    total, free = (int(rows[name].split()[0]) * 1024 for name in ("MemTotal", "MemAvailable"))
    return total - free, total


def _by_agent() -> dict[str, int]:
    """Bytes that only these processes hold: what they share would be counted once for each."""
    page, held = os.sysconf("SC_PAGE_SIZE"), dict[str, int]()
    for process in PROC.iterdir():
        if process.name.isdigit():
            try:
                owner = agent_of(process)
                if owner:
                    resident, shared = (process / "statm").read_text().split()[1:3]
                    held[owner] = held.get(owner, 0) + (int(resident) - int(shared)) * page
            except OSError:
                continue
    return held


async def _measure() -> Record:
    busy, total = _processor()
    held, _ = await asyncio.gather(asyncio.to_thread(_by_agent), asyncio.sleep(0.5))
    busy_later, total_later = _processor()
    used, memory = _memory()
    disk = shutil.disk_usage(Path.home())
    return {"at": time.time(), "processor_percent": round(100 * (busy_later - busy) / max(1, total_later - total)), "processors": os.cpu_count(),
            "memory_used": used, "memory_total": memory, "disk_used": disk.used, "disk_total": disk.used + disk.free, "agents": held}


async def read(brain: Brain, me: Record | None) -> Record:
    if brain.load is None or time.time() - brain.load["at"] > FRESH:
        brain.load = await _measure()
    seen = brain.load
    live = {a["id"]: a for a in brain.store.all("agent") if agents.is_live(a)}
    mine = [i for i in seen["agents"] if i in live and (me is None or me.get("organizer") or live[i]["project"] == me["project"])]
    shown = [{"agent": i, "label": live[i]["label"], "memory": seen["agents"][i]} for i in sorted(mine, key=lambda i: -seen["agents"][i])]
    rest = max(0, seen["memory_used"] - sum(a["memory"] for a in shown))
    load = {**seen, "agents": shown, "everything_else": rest}
    lines = [f"Processor {load['processor_percent']}% of {load['processors']} cores",
             f"Memory {load['memory_used'] / GB:.1f} of {load['memory_total'] / GB:.1f} GB", f"Disk {load['disk_used'] / GB:.0f} of {load['disk_total'] / GB:.0f} GB",
             *(f"@{a['label']} {a['memory'] / GB:.1f} GB" for a in shown), f"Everything else {rest / GB:.1f} GB", f"Measured {time.time() - seen['at']:.0f}s ago"]
    return {"text": "\n".join(lines), "load": load}
