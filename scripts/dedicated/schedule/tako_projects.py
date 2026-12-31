"""What a task needs on this guest before it can run: a project under ~/work and the sign-ins.

`setup` only looks. `copy` clones one GitHub repository into a new folder. Neither prints a token,
a remote's address or what Git said, and nothing here goes through a shell with a caller's text.
"""

import contextlib
import os
from pathlib import Path
import re
import shutil
import signal
import stat
import subprocess
import time
import uuid

import tako_climb as gitwork

COPY_SECONDS = 570
CONFIG_BYTES = 65536
PARTIAL = ".tako-copy-"
OWNER, REPO = r"[A-Za-z0-9][A-Za-z0-9_-]{0,99}", r"[A-Za-z0-9._-]{1,100}?"
CLONE_URL = re.compile(rf"https://github\.com/{OWNER}/({REPO})(?:\.git)?")
REMOTE = re.compile(rf"(?:https://(?:[^/@\s]*@)?|ssh://(?:[^/@\s]*@)?|[^/@\s]+@)github\.com[:/]({OWNER})/({REPO})(?:\.git)?/?", re.I)
FOLDER = re.compile(r"[A-Za-z0-9_][A-Za-z0-9._-]{0,99}")


def search_path():
    """The worker's PATH (tako-schedule@.service). An SSH command starts with a shorter one."""
    home = Path.home()
    return f"{home}/.local/bin:{home}/.local/node/bin:/usr/local/bin:/usr/bin:/bin"


def program(name):
    return shutil.which(name, path=search_path())


def environment():
    # The account's own Git settings stay, since they can hold its GitHub sign-in. Nothing may ask.
    kept = {name: os.environ[name] for name in ("HOME", "LANG") if name in os.environ}
    return dict(kept, PATH=search_path(), LC_ALL="C.UTF-8", GIT_TERMINAL_PROMPT="0",
                GIT_ALLOW_PROTOCOL="https")


def git_command():
    git = program("git")
    if not git:
        raise ValueError("Git isn't installed on the VM.")
    command = [git, "-c", f"core.hooksPath={os.devnull}", "-c", "core.askPass="]
    if program("gh"):
        # A gh sign-in counts even where `gh auth setup-git` was never run.
        command += ["-c", "credential.https://github.com.helper=!gh auth git-credential"]
    return command


# --- What is there -------------------------------------------------------------------------------
def github_name(remote):
    """owner/name of a GitHub remote. Anything else in the address, such as a token, is dropped."""
    found = REMOTE.fullmatch(remote.strip())
    return f"{found[1]}/{found[2]}" if found and found[2] not in (".", "..") else None


def remote_of(folder):
    """Where a project came from. Reads its config as data and runs nothing the project names."""
    try:
        config = os.open(folder / ".git/config", os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
        with os.fdopen(config, "rb") as source:
            if not stat.S_ISREG(os.fstat(config).st_mode):
                return None
            data = source.read(CONFIG_BYTES + 1)
        if len(data) > CONFIG_BYTES:
            return None
        # From a given file Git follows no includes.
        done = subprocess.run([program("git") or "git", "config", "--file", "-", "--get", "remote.origin.url"],
                              cwd="/", input=data, env=environment(), capture_output=True, timeout=5)
    except (OSError, subprocess.TimeoutExpired):
        return None
    return github_name(done.stdout.decode("utf-8", "replace")) if done.returncode == 0 else None


def folder_state(folder):
    """git, empty (no commits yet) or plain. A Goal copies the last commit of a whole project."""
    if not os.path.lexists(folder / ".git"):
        return "plain"
    deadline = time.monotonic() + 10
    try:
        top = os.fsdecode(gitwork.git(deadline, "-C", str(folder), "rev-parse", "--show-toplevel"))
        if Path(top.removesuffix("\n")).resolve() != folder:
            return "plain"
    except (OSError, RuntimeError):
        return "unknown"
    try:
        gitwork.git(deadline, "-C", str(folder), "rev-parse", "--verify", "HEAD^{commit}")
    except (OSError, RuntimeError):
        return "empty"
    return "git"


def require_project(folder):
    state = folder_state(folder)
    if state == "plain":
        raise ValueError("A Goal needs a Git project, and this folder isn't one.")
    if state == "empty":
        raise ValueError("A Goal needs a Git project with at least one commit.")


# --- Sign-ins ------------------------------------------------------------------------------------
def codex_state():
    """The same file the worker needs. Whether OpenAI still accepts it only a run can tell."""
    if not program("codex"):
        return "not_installed"
    try:
        info = (Path.home() / ".codex/auth.json").stat()
    except (FileNotFoundError, NotADirectoryError):
        return "signed_out"
    except OSError:
        return "unknown"
    return "ready" if stat.S_ISREG(info.st_mode) else "signed_out"


def github_state():
    """Whether Git would have a sign-in to offer GitHub. The answer holds it, so it goes nowhere."""
    try:
        done = subprocess.run([*git_command(), "credential", "fill"], cwd="/", env=environment(),
                              input=b"protocol=https\nhost=github.com\n\n", stdout=subprocess.DEVNULL,
                              stderr=subprocess.DEVNULL, timeout=10)
    except (OSError, ValueError, subprocess.TimeoutExpired):
        return "unknown"
    if done.returncode == 0:
        return "ready"
    return "signed_out" if program("gh") else "not_installed"


def setup(listing, state):
    home = Path.home().resolve()
    folders = [{"path": path, "github": remote_of(home / path)} for path in listing["folders"]]
    return {"folders": folders, "truncated": listing["truncated"], "folder_state": state,
            "codex": codex_state(), "github": github_state()}


# --- Copying a project ---------------------------------------------------------------------------
def validate_copy(data):
    if not isinstance(data, dict) or set(data) != {"url", "name"}:
        raise ValueError("Provide the project's url and name")
    url, name = data["url"], data["name"]
    found = CLONE_URL.fullmatch(url) if isinstance(url, str) else None
    if not found or found[1] in (".", ".."):
        raise ValueError("Only https://github.com/ projects can be copied.")
    if not isinstance(name, str) or not FOLDER.fullmatch(name):
        raise ValueError("Use a folder name of letters, numbers, dots, dashes and underscores")
    return url, name


def work_folder():
    work = Path.home().resolve() / "work"
    if work.is_symlink():
        raise ValueError("The work folder is a link. Copy the project yourself.")
    work.mkdir(mode=0o700, exist_ok=True)
    return work


def refuse_existing(target):
    if os.path.lexists(target):
        raise ValueError(f"There is already a folder named {target.name} on the VM. Nothing was changed.")


def explain(errors):
    """Git's own words can hold addresses and account names, so only the kind of problem is told."""
    text = errors.decode("utf-8", "replace").lower()
    if any(sign in text for sign in ("could not read username", "authentication failed", "not found", "error: 403")):
        return "GitHub didn't let the VM read this project. Check that GitHub is signed in on the VM and can see it."
    if any(sign in text for sign in ("could not resolve host", "failed to connect", "couldn't connect", "timed out")):
        return "The VM couldn't reach GitHub. Try again in a moment."
    if "no space left" in text or "disk quota" in text:
        return "The VM's disk is full. Free some space, then try again."
    return "Git couldn't copy this project. Nothing was kept."


def clone(url, target):
    command = [*git_command(), "clone", "--quiet", "--no-recurse-submodules", "--template=", "--", url, str(target)]
    with subprocess.Popen(command, cwd=target.parent, env=environment(), stdin=subprocess.DEVNULL,
                          stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, start_new_session=True) as process:
        try:
            errors = process.communicate(timeout=COPY_SECONDS)[1]
        except subprocess.TimeoutExpired:
            with contextlib.suppress(ProcessLookupError):
                os.killpg(process.pid, signal.SIGKILL)
            raise ValueError("The copy took too long and was stopped. Nothing was kept.") from None
    if process.returncode:
        raise ValueError(explain(errors))


def clear_abandoned(work):
    """A copy cut off by a restart. One that still runs is never this old."""
    for folder in work.glob(PARTIAL + "*"):
        with contextlib.suppress(OSError):
            if not folder.is_symlink() and time.time() - folder.stat().st_mtime > 2 * COPY_SECONDS:
                shutil.rmtree(folder, ignore_errors=True)


def publish(partial, target):
    """Claim the name first: a rename alone would replace an empty folder somebody just made."""
    try:
        target.mkdir(mode=0o700)
    except FileExistsError:
        refuse_existing(target)
        raise
    try:
        partial.rename(target)
    except OSError:
        with contextlib.suppress(OSError):
            target.rmdir()
        raise ValueError("The copy couldn't be put in place. Nothing was changed.") from None


def copy(data):
    url, name = validate_copy(data)
    work = work_folder()
    target = work / name
    refuse_existing(target)
    clear_abandoned(work)
    # Hidden until it is whole, so no task can start in half a project.
    partial = work / (PARTIAL + uuid.uuid4().hex)
    try:
        clone(url, partial)
        publish(partial, target)
    finally:
        shutil.rmtree(partial, ignore_errors=True)
    return {"path": f"work/{name}"}
