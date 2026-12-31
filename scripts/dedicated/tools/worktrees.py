"""What closed agents left on this guest: their worktrees, and which of them can go.

  python3 -I worktrees.py                     lists them for every project in ~/work
  python3 -I worktrees.py NAME                only ~/work/NAME
  python3 -I worktrees.py --remove            removes the ones listed as "can go"
  python3 -I worktrees.py --days 3            counts one as unused after 3 days, not 7

Closing an agent in Tako keeps its folder, so that no work is lost. Nothing else removes it. A folder
can go only when all of this is true: Tako made it, its agent was closed, no process or terminal is in
it, nothing changed for a week, git finds no uncommitted, untracked or unusual ignored file, and every
commit is on GitHub. Its branch always stays. Copies of .env files go with it. No answer from git or the system counts as "keep".
Exit: 0 fine, 1 something couldn't be removed, 2 wrong usage.
"""

import argparse
import fcntl
import os
from pathlib import Path
import re
import subprocess
import sys
import time

FOLDERS = (".claude/worktrees", ".tako/worktrees")
# Ignored things that a build or an install makes again, and what Tako itself brings along.
REMADE = {"node_modules", ".venv", "venv", ".tox", "target", "Pods", ".next", ".nuxt", ".gradle", ".build", "DerivedData",
          "__pycache__", ".pytest_cache", ".mypy_cache", ".ruff_cache", ".turbo", ".cache", "dist", ".tako", ".DS_Store"}


def printable(text):
    return "".join(c if c.isprintable() else "?" for c in text)[:200]


def run(command, limit=60):
    """What the command prints, or None if it fails or takes too long."""
    env = {k: v for k, v in os.environ.items() if not k.startswith("GIT_")}
    # Asks nothing, reaches no network, and refreshes no index behind a running agent's back.
    env.update(GIT_OPTIONAL_LOCKS="0", GIT_TERMINAL_PROMPT="0", GIT_ALLOW_PROTOCOL="none", LC_ALL="C.UTF-8")
    try:
        done = subprocess.run(command, env=env, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                              stderr=subprocess.DEVNULL, timeout=limit)
    except (OSError, subprocess.TimeoutExpired):
        return None
    return done.stdout.decode("utf-8", "surrogateescape") if done.returncode == 0 else None


def git(folder, *args):
    return run(["git", "-c", "core.fsmonitor=false", "-c", "core.hooksPath=/dev/null", "-C", str(folder), *args])


def listed(repo):
    """The worktrees git knows that lie where Tako makes them, or None if git can't tell."""
    out = git(repo, "worktree", "list", "--porcelain", "-z")
    if out is None:
        return None
    homes = [repo / folder for folder in FOLDERS]
    found = []
    for block in out.split("\0\0"):
        fields = dict(line.partition(" ")[::2] for line in block.split("\0") if line)
        path = Path(fields.get("worktree", "/"))
        if path.parent in homes:
            found.append((path, fields))
    return found


def busy_folders():
    """Where this user's processes and tmux panes are, or None if that can't be read."""
    folders = set()
    seen = 0
    for entry in Path("/proc").iterdir():
        if not entry.name.isdecimal():
            continue
        try:
            if entry.stat().st_uid != os.getuid():
                continue
            folders.add(os.readlink(entry / "cwd").removesuffix(" (deleted)"))
            seen += 1
        except OSError:
            continue
    return folders if seen else None


def is_open(path, home):
    """Tako deletes an agent's launcher when the agent is closed. Until then it may come back."""
    ident = re.search(r"-([0-9a-f]{8})$", path.name)
    # Named by an older Tako or by hand: nobody can say whose it is.
    if ident is None or (home / f".tako/sessions/tako-{ident[1]}.sh").exists():
        return True
    return run(["tmux", "has-session", "-t", f"=tako-{ident[1]}"], limit=10) is not None


def last_change(path, git_dir):
    """The newest of what an agent touches, without reading the whole tree."""
    times = []
    for item in (path, Path(git_dir) / "HEAD", Path(git_dir) / "index", Path(git_dir) / "logs/HEAD"):
        try:
            times.append(item.stat().st_mtime)
        except OSError:
            continue
    return max(times, default=None)


def why_keep(path, fields, busy, home, days, now):
    """The reason to keep this worktree, or None when nothing would be lost."""
    if not path.is_dir():
        return "its folder is gone already (git worktree prune clears the record)"
    if is_open(path, home):
        return "its agent is still open in Tako"
    if busy is None:
        return "can't tell which folders are in use"
    if any(folder == str(path) or folder.startswith(f"{path}/") for folder in busy):
        return "a program is running in it"
    if "locked" in fields:
        return "it is locked"
    if "branch" not in fields:
        return "it is on no branch"
    git_dir = (git(path, "rev-parse", "--absolute-git-dir") or "").strip()
    changed = last_change(path, git_dir) if git_dir else None
    if changed is None:
        return "git can't read it"
    if now - changed < days * 86400:
        return f"used {int((now - changed) // 86400)} days ago"
    status = git(path, "status", "--porcelain", "-z", "--ignored=matching", "--untracked-files=all", "--ignore-submodules=none", "--no-renames")
    if status is None:
        return "git can't read it"
    entries = [line for line in status.split("\0") if line]
    if work := [e for e in entries if not e.startswith("!! ")]:
        return f"{len(work)} uncommitted files"
    names = [e[3:].rstrip("/") for e in entries]
    if odd := [n for n in names if not REMADE & set(n.split("/")) and not Path(n).name.startswith(".env")]:
        return f"{len(odd)} ignored files that may be work"
    ahead = git(path, "rev-list", "--count", "HEAD", "--not", "--remotes")
    if ahead is None:
        return "git can't tell which commits are pushed"
    if int(ahead):
        return f"{int(ahead)} commits aren't on GitHub"
    return None


def size_mb(path):
    out = run(["du", "-smx", str(path)], limit=120)
    return int(out.split()[0]) if out else None


def projects(home, name):
    if name:
        return [home / "work" / name]
    return sorted(p for p in (home / "work").glob("*") if (p / ".git").is_dir())


def main(argv=None):
    parser = argparse.ArgumentParser(prog="worktrees.py", description="Lists the worktrees closed agents left on this guest.")
    parser.add_argument("name", nargs="?", help="folder in ~/work (default: all)")
    parser.add_argument("--remove", action="store_true", help='remove the ones listed as "can go"')
    parser.add_argument("--days", type=int, default=7, help="days without a change (default 7)")
    args = parser.parse_args(argv)
    if args.days < 1 or (args.name and not re.fullmatch(r"[A-Za-z0-9_][A-Za-z0-9._-]*", args.name)):
        parser.error("NAME is a folder in ~/work, and --days is 1 or more")
    home = Path.home().resolve()
    now, failed, freed, going = time.time(), 0, 0, 0
    for repo in projects(home, args.name):
        found = listed(repo) if repo.is_dir() else None
        if found is None:
            print(f"{printable(repo.name)}: git can't read it")
            failed += 1
            continue
        print(f"{printable(repo.name)}: {len(found)} agent worktrees")
        for path, fields in sorted(found, key=lambda item: item[0]):
            reason = why_keep(path, fields, busy_folders(), home, args.days, now)
            if reason:
                print(f"  keep    {printable(path.name)}: {reason}")
                continue
            size = size_mb(path)
            going += 1
            freed += size or 0
            shown = f"{printable(path.name)}: {'unknown size' if size is None else f'{size} MB'}"
            if not args.remove:
                print(f"  can go  {shown}")
            elif remove(repo, path, fields, home, args.days):
                print(f"  removed {shown}, its branch stays")
            else:
                failed += 1
                print(f"  FAILED  {shown}, left as it was")
    print(f"{going} {'to remove' if not args.remove else 'chosen'}, {freed} MB." + ("" if args.remove or not going else " Run again with --remove."))
    return 1 if failed else 0


def remove(repo, path, fields, home, days):
    # The lock Tako's setup holds while it adds a worktree. du took a while: look again under it.
    lock = Path(os.environ.get("TAKO_SHM_DIR") or "/dev/shm") / "tako-worktree.lock"
    with lock.open("a") as held:
        try:
            fcntl.flock(held, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except OSError:
            return False
        if why_keep(path, fields, busy_folders(), home, days, time.time()):
            return False
        # Never --force: git has the last word on what is still work.
        return git(repo, "worktree", "remove", str(path)) is not None


if __name__ == "__main__":
    sys.exit(main())
