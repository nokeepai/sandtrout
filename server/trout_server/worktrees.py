"""A folder and a branch of an agent's own, so two agents never edit the same files.

They sit where Claude Code keeps its worktrees, inside the project, so trust in the project covers them.
One is deleted only when the owner closes its agent and nothing in it would be lost.
"""

import asyncio
import filecmp
from pathlib import Path

from .store import Record

FOLDER = ".claude/worktrees"


def _top(folder: Path) -> Path | None:
    # A worktree has a .git file. An empty .git folder is no repository: Codex's sandbox leaves such ones behind.
    return next((f for f in (folder, *folder.parents) if (f / ".git").is_file() or (f / ".git/HEAD").exists()), None)


def planned(record: Record) -> Record:
    """The record of a new agent, pointed at the worktree it will get. Without a repository it stays in the folder it was given."""
    cwd = Path(record["cwd"])
    top = _top(cwd)
    if top is None:
        return record
    name = f"{record['label']}-{record['id'][:8]}"
    worktree = Path(record["project"]) / FOLDER / name
    return {**record, "cwd": str(worktree / cwd.relative_to(top)), "branch": f"tako/{name}", "worktree": str(worktree), "worktree_from": str(top)}


async def _git(folder: str, *args: str) -> tuple[int, str]:
    process = await asyncio.create_subprocess_exec("git", "-C", folder, *args, stdin=asyncio.subprocess.DEVNULL,
                                                   stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.STDOUT)
    out, _ = await process.communicate()
    return process.returncode or 0, out.decode(errors="replace").strip()


async def _hide(worktree: str, source: str) -> None:
    """Keeps `git add -A` in the project from taking the worktree in as a nested repository."""
    code, _ = await _git(source, "check-ignore", "-q", worktree)
    if code != 1:
        return
    _, common = await _git(source, "rev-parse", "--path-format=absolute", "--git-common-dir")
    exclude = Path(common) / "info/exclude"
    exclude.parent.mkdir(exist_ok=True)
    with exclude.open("a") as file:
        file.write(f"\n/{FOLDER}/\n")


async def ensure(agent: Record) -> None:
    """Makes the planned worktree. Safe to repeat after a crash at any point; raises OSError when git refuses."""
    if not agent["worktree"] or Path(agent["cwd"]).is_dir():
        return
    source, branch, worktree = agent["worktree_from"], agent["branch"], agent["worktree"]
    await _git(source, "worktree", "prune")
    exists, _ = await _git(source, "rev-parse", "-q", "--verify", f"refs/heads/{branch}")
    code, said = await _git(source, "worktree", "add", *([worktree, branch] if exists == 0 else ["-b", branch, worktree, agent.get("worktree_base") or "HEAD"]))
    if code != 0:
        raise OSError(f"no worktree for it: {said[-300:]}")
    if not Path(agent["cwd"]).is_dir():
        raise OSError("the folder you work in isn't committed, so a worktree doesn't have it")
    await _hide(worktree, source)


async def _unpushed(folder: str, ref: str) -> int | None:
    code, said = await _git(folder, "rev-list", "--count", ref, "--not", "--remotes")
    return int(said) if code == 0 and said.isdigit() else None


def _only_here(worktree: Path, source: Path, name: str) -> bool:
    """An ignored file, like .env, that the project itself doesn't have in the same form. Ignored folders are build output."""
    try:
        return not name.endswith("/") and not filecmp.cmp(worktree / name, source / name, shallow=False)
    except OSError:
        return True


async def _why_keep(agent: Record) -> str | None:
    worktree = agent["worktree"]
    code, status = await _git(worktree, "status", "--porcelain=v1", "-z", "--no-renames", "--ignored")
    commits = await _unpushed(worktree, "HEAD")
    if code != 0 or commits is None:
        return "git can't say what is in it"
    entries = [e for e in status.split("\0") if e]
    changed = [e for e in entries if not e.startswith("!!")]
    if changed:
        return f"{len(changed)} changed file{'' if len(changed) == 1 else 's'} not committed"
    if commits:
        return f"{commits} commit{'' if commits == 1 else 's'} not pushed"
    lost = [e[3:] for e in entries if e.startswith("!!") and _only_here(Path(worktree), Path(agent["worktree_from"]), e[3:])]
    return f"{lost[0]} is ignored by git and only there" if lost else None


async def put_away(agent: Record) -> str | None:
    """Removes the worktree, and its branch, if everything in them is pushed. Otherwise says why it stays."""
    source, worktree, branch = agent["worktree_from"], agent["worktree"], f"refs/heads/{agent['branch']}"
    if Path(worktree).is_dir():
        why = await _why_keep(agent)
        if why:
            return why
        code, said = await _git(source, "worktree", "remove", worktree)  # not forced, so git checks once more
        if code != 0:
            return f"git kept it: {said[-200:]}"
    # The agent may have switched away from its branch, so that one is asked about separately.
    if await _unpushed(source, branch) == 0:
        await _git(source, "branch", "-D", agent["branch"])
    return None
