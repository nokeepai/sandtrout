"""`trout-server setup`: what one button in the app runs after install.sh. Safe to run again; it says what is still missing."""

import getpass
import json
import os
import re
import shutil
import subprocess
import sys

from . import legacy_names, names
from .brain import Config, load_config, read_config
from .paths import Paths, prepare, usual_home
from .tmux import clean_environment

SWITCHES = ("organizer", "actions")
_SIGN_IN = {"claude": "claude auth login", "codex": "codex login --device-auth", "agy": "agy, which asks for it"}
# Codex calls the option that our hooks and tools go in by deprecated, so a new version may stop hearing us.
CODEX_TRIED = ("0.180.0",)


def _said(*command: str) -> tuple[bool, str]:
    try:
        done = subprocess.run(command, capture_output=True, text=True, timeout=60)
    except (OSError, subprocess.TimeoutExpired) as error:
        return False, str(error)
    return done.returncode == 0, (done.stdout or done.stderr).strip()


def _others_scheduler() -> str | None:
    """The administrator's unit for this user, from scripts/dedicated/schedule/install.sh. Two workers would fight over one queue."""
    unit = f"{legacy_names.SCHEDULER}@{getpass.getuser()}.service"
    return unit if _said("systemctl", "is-active", unit)[0] or _said("systemctl", "is-enabled", unit)[0] else None


def _scheduler_check() -> tuple[str, bool, str]:
    if other := _others_scheduler():
        return "one scheduler for this user", False, f"sudo systemctl disable --now {other}, then {names.PROGRAM} setup --on actions (its tasks stay)"
    return "scheduled tasks run", _said("systemctl", "--user", "is-active", names.SCHEDULER)[0], f"systemctl --user enable --now {names.SCHEDULER}"


def _leftover_scheduler() -> list[tuple[str, bool, str]]:
    """Tasks that go on although Sandtrout can't list or pause them any more."""
    runs = _said("systemctl", "--user", "is-active", names.SCHEDULER)[0]
    return [("no scheduled tasks run while actions are off", False, f"systemctl --user disable --now {names.SCHEDULER}")] if runs else []


def _agent_checks(config: Config) -> list[tuple[str, bool, str]]:
    from .schedules import signed_in
    found = []
    for name, sign_in in _SIGN_IN.items():
        is_there = bool(shutil.which(name))
        found.append((f"{name} is installed", is_there, "scripts/dedicated/tools/bootstrap.sh"))
        if is_there:
            found.append((f"{name} is signed in", signed_in(config, name), f"on this server, run: {sign_in}"))
    if shutil.which("codex"):
        version = (_said("codex", "--version")[1].split() or ["unknown"])[-1]
        found.append(("codex is a version tried with Sandtrout", version in CODEX_TRIED, f"{version} isn't; tried: {', '.join(CODEX_TRIED)}. It may work all the same"))
    return found


def _github_checks(config: Config) -> list[tuple[str, bool, str]]:
    """As an agent of the service would find it, not as whoever runs this does. gh's own words aren't shown: they are about a token."""
    variables = {**clean_environment(), **config.environment.get("all", {})}
    program = shutil.which("gh", path=variables["PATH"])
    if program is None:
        return [("makers find gh, for GitHub", False, "install GitHub's gh in ~/.local/bin or /usr/bin, then run: gh auth login")]
    try:
        is_in = subprocess.run([program, "auth", "status", "--hostname", "github.com"], env=variables, stdin=subprocess.DEVNULL,
                               stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=60).returncode == 0
    except (OSError, subprocess.TimeoutExpired):
        is_in = False
    return [("makers find gh, for GitHub", True, ""),
            ("makers are signed in to GitHub", is_in, "they can't push without it. Once, on this server, run: gh auth login")]


def checks(paths: Paths) -> list[dict[str, object]]:
    lingers = _said("loginctl", "show-user", str(os.getuid()), "-p", "Linger")[1]
    config = load_config(paths)
    named = config.environment.get("all", {}).get("GIT_AUTHOR_EMAIL")
    found = [("tmux", bool(shutil.which("tmux")), "apt-get install tmux"),
             ("service answers", _answers(paths), f"systemctl --user enable --now {names.PROGRAM}"),
             ("starts with the server", _said("systemctl", "--user", "is-enabled", names.PROGRAM)[0], f"systemctl --user enable {names.PROGRAM}"),
             ("runs when nobody is logged in", "yes" in lingers, f"{names.PROGRAM} setup, or loginctl enable-linger"),
             ("git knows who commits", bool(named or _said("git", "config", "--global", "user.email")[1]), f"{names.PROGRAM} setup --git-name NAME --git-email EMAIL"),
             *([_scheduler_check()] if config.actions else _leftover_scheduler()),
             *_agent_checks(config), *_github_checks(config)]
    return [{"what": what, "ok": is_fine, "fix": None if is_fine else fix} for what, is_fine, fix in found]


def _answers(paths: Paths) -> bool:
    import socket
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as link:
        try:
            link.connect(str(paths.client_socket))
        except OSError:
            return False
    return True


def show(paths: Paths, as_json: bool) -> None:
    found = checks(paths)
    if as_json:
        print(json.dumps(found))
        return
    for check in found:
        print(f"{'ok  ' if check['ok'] else 'no  '} {check['what']}" + ("" if check["ok"] else f": {check['fix']}"))


def _write_config(paths: Paths, git_name: str | None, git_email: str | None, on: list[str], off: list[str]) -> dict[str, object]:
    """Adds to config.json and leaves the rest of it as it is."""
    values = read_config(paths) if paths.config.exists() else {}
    everyone = values.setdefault("environment", {}).setdefault("all", {})
    for field, value in (("NAME", git_name), ("EMAIL", git_email)):
        if value:
            everyone |= {f"GIT_AUTHOR_{field}": value, f"GIT_COMMITTER_{field}": value}
    values |= {name: True for name in on} | {name: False for name in off}
    fresh = paths.config.with_suffix(".new")
    fresh.touch(mode=0o600)
    fresh.write_text(json.dumps(values, indent=1) + "\n")
    fresh.replace(paths.config)
    return values


def run(paths: Paths, git_name: str | None, git_email: str | None, on: list[str], off: list[str], as_json: bool) -> None:
    if git_name is not None and not re.fullmatch(r"[^\n<>]{1,100}", git_name) or git_email is not None and not re.fullmatch(r"[^\s<>@]+@[^\s<>@]+", git_email):
        raise SystemExit(f"{names.spoken()}: that is no name or email address git would take")
    prepare(paths.home)
    is_usual = paths.home.resolve() == usual_home().resolve()
    has_actions = _write_config(paths, git_name, git_email, on, off).get("actions")
    # A restart also starts it when it was off, and lets it read its settings. The agents keep running.
    steps = [("systemctl", "--user", "enable", names.PROGRAM), ("systemctl", "--user", "restart", names.PROGRAM), ("loginctl", "enable-linger")]
    if has_actions and not _others_scheduler():
        # Not restarted: that would cut off a task that runs.
        steps.append(("systemctl", "--user", "enable", "--now", names.SCHEDULER))
    if "actions" in off:
        steps.append(("systemctl", "--user", "disable", "--now", names.SCHEDULER))
        if (other := _others_scheduler()) and is_usual:
            print(f"Scheduled tasks go on: they run in {other}. To stop them: sudo systemctl disable --now {other}", file=sys.stderr)
    if not is_usual:
        print(f"{paths.home} isn't where the service keeps its data ({usual_home()}), so only its settings are written and the service is left alone.", file=sys.stderr)
    for step in steps if is_usual else ():
        worked, said = _said(*step)
        if not worked and not as_json:
            print(f"no   {' '.join(step)}: {said[:200]}")
    show(paths, as_json)
