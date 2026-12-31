"""The brain's own tmux server. Every call names its socket, so it can't touch another one."""

import asyncio
import os
import shutil
from dataclasses import dataclass
from pathlib import Path

_CONFIG = """\
set -sg escape-time 0
set -sg exit-empty off
set -g status off
set -g mouse on
set -g focus-events on
set -g history-limit 20000
set -g default-terminal "tmux-256color"
set -g remain-on-exit on
"""
_FIELDS = "#{session_name}|#{pane_dead}|#{pane_dead_status}|#{window_activity}|#{pane_pid}|#{pane_dead_signal}"


class TmuxError(Exception):
    """tmux could not be asked, which says nothing about the agents."""


@dataclass(frozen=True)
class Pane:
    dead: bool
    exit_code: int | None
    activity: float
    pid: int
    signal: int | None = None  # what killed it; tmux then gives no exit code


@dataclass(frozen=True)
class Tmux:
    socket: str
    config: Path
    in_scope: bool = False  # started by systemd: tmux must outlive the service

    async def run(self, *args: str, stdin: str | None = None) -> str:
        code, out, err = await self._call(("tmux", *self._where(), *args), stdin)
        if code != 0:
            raise TmuxError(err.strip() or f"tmux {args[0]} failed")
        return out

    def _where(self) -> tuple[str, ...]:
        return "-u", "-L", self.socket, "-f", str(self.config)

    async def _call(self, command: tuple[str, ...], stdin: str | None) -> tuple[int, str, str]:
        process = await asyncio.create_subprocess_exec(
            *command, env=clean_environment(), stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.PIPE,
            stdin=asyncio.subprocess.PIPE if stdin is not None else asyncio.subprocess.DEVNULL)
        try:
            out, err = await asyncio.wait_for(process.communicate(stdin.encode() if stdin is not None else None), 10)
        except TimeoutError:
            process.kill()
            await process.wait()
            raise TmuxError("tmux gave no answer in ten seconds") from None
        return process.returncode or 0, out.decode(errors="replace"), err.decode(errors="replace")

    async def start_server(self) -> None:
        self.config.write_text(_CONFIG)
        command = ("tmux", *self._where(), "start-server")
        if self.in_scope and shutil.which("systemd-run"):
            # In a scope of its own, stopping or upgrading the service leaves the agents alone.
            command = ("systemd-run", "--user", "--scope", "--quiet", "--collect", *command)
        code, _, err = await self._call(command, None)
        if code != 0:
            raise TmuxError(err.strip() or "tmux didn't start")

    async def panes(self) -> dict[str, Pane]:
        try:
            out = await self.run("list-panes", "-a", "-F", _FIELDS)
        except TmuxError as error:
            # No server is a clear answer: nothing runs. Anything else is no answer.
            if "no server running" in str(error) or "No such file" in str(error) or "no sessions" in str(error):
                return {}
            raise
        return dict(_pane(line) for line in out.splitlines() if line.count("|") == 5)

    async def new_session(self, name: str, cwd: str, launcher: Path) -> None:
        await self.start_server()
        await self.run("new-session", "-d", "-s", name, "-x", "160", "-y", "50", "-c", cwd, "sh", str(launcher))

    async def capture(self, name: str, history: int = 0, styled: bool = True) -> str:
        args = ["capture-pane", "-p", "-t", f"={name}:", *(["-e"] if styled else []), *(["-S", f"-{history}"] if history else [])]
        return await self.run(*args)

    async def is_scrolled(self, name: str) -> bool:
        return (await self.run("display-message", "-p", "-t", f"={name}:", "#{pane_in_mode}")).strip() not in ("", "0")

    async def paste(self, name: str, text: str) -> None:
        buffer = f"sandtrout-{name}"
        await self.run("load-buffer", "-b", buffer, "-", stdin=text)
        await self.run("paste-buffer", "-p", "-d", "-b", buffer, "-t", f"={name}:")

    async def keys(self, name: str, *keys: str) -> None:
        await self.run("send-keys", "-t", f"={name}:", *keys)

    async def kill(self, name: str) -> None:
        try:
            await self.run("kill-session", "-t", f"={name}")
        except TmuxError as error:
            if not any(gone in str(error) for gone in ("can't find", "no current target", "no server running", "No such file")):
                raise


def _pane(line: str) -> tuple[str, Pane]:
    name, dead, status, activity, pid, signal = line.split("|")
    is_dead = dead == "1"
    return name, Pane(is_dead, int(status) if is_dead and status.isdigit() else None, float(activity or 0), int(pid or 0),
                      int(signal) if is_dead and signal.isdigit() else None)


def clean_environment() -> dict[str, str]:
    """What tmux and so every agent starts with. Built from a short list: the caller may itself be an
    agent of the app, and its session id and token must not leak into another agent."""
    home = os.path.expanduser("~")
    kept = {name: os.environ[name] for name in ("USER", "LOGNAME", "XDG_RUNTIME_DIR", "DBUS_SESSION_BUS_ADDRESS", "TMUX_TMPDIR", "TZ")
            if name in os.environ}
    return {**kept, "HOME": home, "LANG": os.environ.get("LANG") or "C.UTF-8", "SHELL": "/bin/bash", "TERM": "xterm-256color",
            "PATH": f"{home}/.local/bin:{home}/.local/node/bin:/usr/local/bin:/usr/bin:/bin"}
