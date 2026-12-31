"""Makes one installed version the current one: its unit files, commands and links. install.sh calls it.

  switch.py VERSION_FOLDER            between versions of one name: writes the files, restarts nothing
  switch.py VERSION_FOLDER --cross    also across the change of name, which needs a moment without the service

Across the change of name it stops the service, writes, starts it and looks whether it runs. Whatever
fails, the files go back to what they were and the version before is started again. What it found first is
kept in a file until the end, so that a run cut short is undone by the next one. Agents go on all the
while: they are in tmux. The data folders are never touched, except for a copy of the database.

Each single step leaves files with which exactly one version starts after a reboot.
"""

import argparse
import contextlib
import fcntl
import json
import os
import signal
import socket
import sqlite3
import subprocess
import sys
import time
from collections.abc import Callable, Iterator
from dataclasses import dataclass
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from trout_server import legacy_names, names  # noqa: E402

PATIENCE = 60.0
Entry = dict[str, object]
WANTS = "default.target.wants"


class Trouble(Exception):
    """Said to the user as it is."""


@dataclass(frozen=True)
class Place:
    home: Path
    units: Path
    state: Path

    def base(self, is_new: bool) -> Path:
        return self.home / ".local/share" / (names.PROGRAM if is_new else legacy_names.PROGRAM)

    def command(self, name: str) -> Path: return self.home / ".local/bin" / name

    def unit(self, name: str) -> Path: return self.units / f"{name}.service"

    def wanted(self, name: str) -> Path: return self.units / WANTS / f"{name}.service"

    @property
    def notes(self) -> Path: return self.home / ".local/share" / f"{names.PROGRAM}-switch.json"

    @property
    def schedule(self) -> Path: return self.home / legacy_names.SCHEDULE_FOLDER


PAIRS = ((legacy_names.PROGRAM, names.PROGRAM), (legacy_names.SCHEDULER, names.SCHEDULER))
ALL = tuple(name for pair in PAIRS for name in pair)


def here() -> Place:
    home = Path.home()
    config = Path(os.environ.get("XDG_CONFIG_HOME") or home / ".config")
    state = Path(os.environ.get("XDG_STATE_HOME") or home / ".local/state")
    return Place(home, config / "systemd/user", state / legacy_names.STATE_FOLDER)


# Files, each put in place by one rename

def _read(path: Path) -> Entry | None:
    if path.is_symlink():
        return {"link": os.readlink(path)}
    return {"text": path.read_text(), "mode": path.stat().st_mode & 0o777} if path.exists() else None


def _put(path: Path, entry: Entry | None) -> None:
    if entry == _read(path):
        return
    if entry is None:
        path.unlink(missing_ok=True)
        return
    path.parent.mkdir(parents=True, exist_ok=True)
    fresh = path.with_name(f".{path.name}.switch")
    fresh.unlink(missing_ok=True)
    if "link" in entry:
        fresh.symlink_to(str(entry["link"]))
    else:
        fresh.write_text(str(entry["text"]))
        fresh.chmod(int(str(entry["mode"])))
    fresh.replace(path)


def _watched(place: Place) -> list[Path]:
    """Every file a switch may change."""
    return [*(place.base(is_new) / "current" for is_new in (True, False)),
            *(make(name) for name in ALL for make in (place.unit, place.wanted, place.command))]


def is_new_name(version: Path) -> bool:
    return (version / "systemd" / f"{names.PROGRAM}.service").exists()


def under_old_name(place: Place) -> bool:
    """The unit with the old name is a file of its own: an older version is the one that runs here."""
    unit = place.unit(legacy_names.PROGRAM)
    return unit.exists() and not unit.is_symlink()


def crosses(place: Place, version: Path) -> bool:
    if is_new_name(version):
        return under_old_name(place)
    return place.unit(names.PROGRAM).exists() or not under_old_name(place)


Step = tuple[str, Callable[[], None]]


def steps(place: Place, version: Path) -> list[Step]:
    """In an order in which each step alone leaves one version that starts after a reboot."""
    is_new = is_new_name(version)
    current = place.base(is_new) / "current"
    found: list[Step] = [("point to the version", lambda: _put(current, {"link": f"versions/{version.name}"}))]
    for old, new in PAIRS:
        ours, other = (new, old) if is_new else (old, new)
        file = version / "systemd" / f"{ours}.service"
        is_program = new == names.PROGRAM
        if not file.exists():  # versions before it had no scheduler
            continue
        unit: Entry = {"text": file.read_text(), "mode": 0o644}
        program = current / "bin" / ours if is_program else current / "schedule" / legacy_names.SCHEDULE_FILE
        found.append((f"write {ours}.service", lambda ours=ours, unit=unit: _put(place.unit(ours), unit)))  # type: ignore[misc]
        if is_new:
            # The old name goes on working for systemctl. From here on it means the new unit, also at a start of the server.
            found.append((f"make {old}.service its other name", lambda old=old, new=new: _put(place.unit(old), {"link": f"{new}.service"})))  # type: ignore[misc]
        found.append((f"start {ours} with the server", lambda ours=ours, other=other: _hand_on(place, other, ours)))  # type: ignore[misc]
        if not is_new:
            found.append((f"remove {other}.service", lambda other=other: _put(place.unit(other), None)))  # type: ignore[misc]
        # Both, always: saved tasks, older apps and the user's own scripts call them.
        for name in (old, new):
            found.append((f"the command {name}", lambda name=name, program=program: _put(place.command(name), {"link": str(program)})))  # type: ignore[misc]
    return found


def _hand_on(place: Place, other: str, ours: str) -> None:
    """Whether it starts with the server passes from one name to the other, in one rename: never both, never none."""
    theirs, mine = place.wanted(other), place.wanted(ours)
    if theirs.is_symlink():
        theirs.replace(mine)
    if mine.is_symlink():
        _put(mine, {"link": f"../{ours}.service"})


# systemd and what runs

def _systemctl(*words: str) -> tuple[bool, str]:
    try:
        done = subprocess.run(["systemctl", "--user", *words], capture_output=True, text=True, timeout=90)
    except (OSError, subprocess.TimeoutExpired) as error:
        return False, str(error)
    return done.returncode == 0, (done.stdout or done.stderr).strip()


def _must(*words: str) -> None:
    worked, said = _systemctl(*words)
    if not worked:
        raise Trouble(f"systemctl --user {' '.join(words)} failed: {said[:300]}")


def _running(place: Place) -> list[str]:
    """Which of the two run, by the place in PAIRS. An alias answers for the unit it leads to."""
    return [new for old, new in PAIRS if any(_systemctl("is-active", f"{name}.service")[0] for name in (new, old) if place.unit(name).exists())]


def _stop(place: Place) -> None:
    for name in reversed(ALL):  # the scheduler first, so that no task starts meanwhile
        if place.unit(name).exists() and _systemctl("is-active", f"{name}.service")[0]:
            _must("stop", f"{name}.service")


def _start(place: Place, running: list[str]) -> None:
    _must("daemon-reload")
    for old, new in PAIRS:
        if new in running:
            _must("start", f"{new if place.unit(new).exists() else old}.service")


@contextlib.contextmanager
def _nobody_else(place: Place) -> Iterator[None]:
    """Holds the locks of both programs, which each keeps while it runs. Whoever isn't systemd's shows here."""
    held = []
    try:
        for file, what in ((place.state / "lock", "the service"), (place.schedule / "worker.lock", "the scheduler")):
            if not file.exists():
                continue
            handle = file.open("a")
            held.append(handle)
            try:
                fcntl.flock(handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError:
                raise Trouble(f"{what} still runs, started by something else than systemd. Stop it and try again") from None
        yield
    finally:
        for handle in held:
            handle.close()


def _ask(file: Path, question: str) -> list[tuple[object, ...]]:
    if not file.exists():
        return []
    with contextlib.closing(sqlite3.connect(f"file:{file}?mode=ro", uri=True, timeout=5)) as database:
        return database.execute(question).fetchall()


def running_task(place: Place) -> str | None:
    found = _ask(place.schedule / "queue.db", "SELECT name FROM runs WHERE state='running'")
    return str(found[0][0]) if found else None


def _agents(place: Place) -> dict[str, tuple[str, str]]:
    """The tmux name and state of each agent, by id."""
    found = [json.loads(str(row[0])) for row in _ask(place.state / "brain.db", "SELECT data FROM records WHERE kind='agent'")]
    return {a["id"]: (a["tmux"], a["state"]) for a in found}


def _terminals(place: Place) -> set[str]:
    settings = place.state / "config.json"
    socket_name = json.loads(settings.read_text()).get("tmux_socket") if settings.exists() else None
    try:
        done = subprocess.run(["tmux", "-L", socket_name or legacy_names.TMUX_SOCKET, "list-sessions", "-F", "#{session_name}"], capture_output=True, text=True, timeout=20)
    except (OSError, subprocess.TimeoutExpired):
        return set()
    return set(done.stdout.split())


def _lost(place: Place, before: dict[str, tuple[str, str]]) -> list[str]:
    """Agents that ran, whose terminal is still there, and that the service has given up all the same."""
    now, terminals = _agents(place), _terminals(place)
    return [agent for agent, (tmux, state) in before.items() if state != "exited" and tmux in terminals and now.get(agent, (tmux, "exited"))[1] == "exited"]


def _copy_database(place: Place) -> None:
    source = place.state / "brain.db"
    if not source.exists():
        return
    target = place.state / "backups" / f"{time.strftime('%Y%m%d-%H%M%S')}-switch.db"
    target.parent.mkdir(mode=0o700, exist_ok=True)
    os.close(os.open(target, os.O_CREAT | os.O_WRONLY, 0o600))
    with contextlib.closing(sqlite3.connect(source)) as original, contextlib.closing(sqlite3.connect(target)) as copy:
        original.backup(copy)


def _wait_until_it_answers(place: Place) -> None:
    until = time.monotonic() + PATIENCE
    while time.monotonic() < until:
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as link:
            try:
                link.connect(str(place.state / "client.sock"))
                return
            except OSError:
                time.sleep(0.2)
    raise Trouble("the service was started but doesn't answer")


# The switch

def _note(place: Place) -> dict[str, object]:
    """How everything is now. It is written before the first change, and read again if this run is cut short."""
    found: dict[str, object] = {"files": {str(path): _read(path) for path in _watched(place)}, "running": _running(place)}
    place.notes.parent.mkdir(parents=True, exist_ok=True)
    fresh = place.notes.with_suffix(".new")
    fresh.write_text(json.dumps(found, indent=1))
    with fresh.open() as file:
        os.fsync(file.fileno())
    fresh.replace(place.notes)
    return found


def _is_entry(entry: object) -> bool:
    if entry is None:
        return True
    if not isinstance(entry, dict):
        return False
    return set(entry) == {"link"} and isinstance(entry["link"], str) and entry["link"] != "" \
        or set(entry) == {"text", "mode"} and isinstance(entry["text"], str) and type(entry["mode"]) is int


def _earlier_notes(place: Place) -> dict[str, object]:
    """What a run that was cut short had noted. All of it is checked before anything is stopped for it."""
    try:
        notes = json.loads(place.notes.read_text())
        files, running = notes["files"], notes["running"]
        is_whole = set(files) == {str(path) for path in _watched(place)} and all(_is_entry(entry) for entry in files.values()) \
            and isinstance(running, list) and all(name in (names.PROGRAM, names.SCHEDULER) for name in running)
    except (OSError, ValueError, KeyError, TypeError, AttributeError):
        is_whole = False
    if not is_whole:
        raise Trouble(f"an earlier switch was cut short, and its notes in {place.notes} are damaged. Nothing was stopped or changed now. "
                      "Look at that file before you try again; don't just delete it, as it says what ran before")
    return notes


def _undo(place: Place, notes: dict[str, object]) -> None:
    files = notes["files"]
    assert isinstance(files, dict)
    _stop(place)
    # Only what a switch changes, whatever else the notes name.
    for path in reversed(_watched(place)):
        _put(path, files[str(path)])
    running = notes["running"]
    assert isinstance(running, list)
    _start(place, running)
    if names.PROGRAM in running:
        _wait_until_it_answers(place)
    place.notes.unlink(missing_ok=True)


def cross(place: Place, version: Path, after: Callable[[str], None] = lambda step: None) -> None:
    """`after` is called with the name of each finished step; the tests let it fail there."""
    if not _systemctl("show-environment")[0]:
        raise Trouble("systemd doesn't answer for this user. Log in again as this user and try once more")
    if place.notes.exists():
        earlier = _earlier_notes(place)
        print("An earlier switch was cut short. Putting back what it changed first.", flush=True)
        _undo(place, earlier)
    if task := running_task(place):
        raise Trouble(f"the scheduled task {task} runs now, and this would cut it off. Try again when it has ended")
    plan = steps(place, version)
    notes = _note(place)
    try:
        after("note")
        before = _agents(place)
        _stop(place)
        after("stop")
        with _nobody_else(place):
            _copy_database(place)
            after("copy the database")
            for name, step in plan:
                step()
                after(name)
        running = notes["running"]
        assert isinstance(running, list)
        _start(place, running)
        after("start")
        if names.PROGRAM in running:
            _wait_until_it_answers(place)
            if lost := _lost(place, before):
                raise Trouble(f"{len(lost)} makers still run, but the service no longer finds them")
        after("look")
    except BaseException as error:
        try:
            _undo(place, notes)
        except Exception as second:
            raise Trouble(f"{error or type(error).__name__}. Going back failed too: {second}. Run the same command again; it goes on from {place.notes}") from error
        raise Trouble(f"{error or type(error).__name__}. Everything is as it was before, and the version before runs again") from error
    place.notes.unlink()


def _interrupted(number: int, _: object) -> None:
    raise Trouble(f"stopped by {signal.Signals(number).name}")


def main(arguments: list[str]) -> int:
    parser = argparse.ArgumentParser(prog="switch.py")
    parser.add_argument("version", type=Path)
    parser.add_argument("--cross", action="store_true")
    parser.add_argument("--would-cross", action="store_true", help="only say it, as the exit code")
    args = parser.parse_args(arguments)
    place, version = here(), args.version.absolute()
    if args.would_cross:
        return 0 if crosses(place, version) or place.notes.exists() else 1
    for number in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
        signal.signal(number, _interrupted)
    try:
        if args.cross:
            cross(place, version)
        else:
            for _, step in steps(place, version):
                step()
            if not _systemctl("daemon-reload")[0]:
                print("note: systemd doesn't answer for this user, so log in again before you start the service")
    except Trouble as trouble:
        print(f"{names.PROGRAM}: {trouble}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
