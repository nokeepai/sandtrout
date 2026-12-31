"""What an agent's folder holds: its changes since it branched off, and what isn't committed. Read when asked."""

import asyncio
import os
from collections.abc import Callable
from dataclasses import dataclass

from .errors import Refused
from .store import Record

PATIENCE = 2.0


@dataclass(frozen=True)
class Work:
    added: int
    removed: int
    changed: frozenset[str]
    uncommitted: int

    def text(self) -> str:
        parts = [f"+{self.added} −{self.removed} · {len(self.changed)} file{'' if len(self.changed) == 1 else 's'}"] if self.changed else []
        return " · ".join([*parts, *([f"{self.uncommitted} uncommitted"] if self.uncommitted else [])])


async def _git(folder: str, *args: str, fine: tuple[int, ...] = (0,)) -> str | None:
    # Without optional locks, a reading never gets in the way of the agent's own git.
    process = await asyncio.create_subprocess_exec("git", "-C", folder, *args, stdin=asyncio.subprocess.DEVNULL, stdout=asyncio.subprocess.PIPE,
                                                   stderr=asyncio.subprocess.DEVNULL, env={**os.environ, "GIT_OPTIONAL_LOCKS": "0"})
    try:
        out, _ = await process.communicate()
    except asyncio.CancelledError:
        process.kill()
        await process.wait()
        raise
    return out.decode(errors="replace") if process.returncode in fine else None


async def _base(agent: Record) -> str:
    """Where a worktree left its project; anywhere else only what isn't committed counts."""
    if agent["cwd"].startswith(agent["project"] + "/.claude/worktrees/"):
        main = await _git(agent["project"], "rev-parse", "HEAD")
        return (await _git(agent["cwd"], "merge-base", "HEAD", main.strip()) or "HEAD").strip() if main else "HEAD"
    return "HEAD"


async def _read(agent: Record) -> Work | None:
    status = await _git(agent["cwd"], "status", "--porcelain=v1", "-z", "--no-renames", "-uall")
    if status is None:
        return None
    entries = [e for e in status.split("\0") if e]
    numbers = await _git(agent["cwd"], "diff", "--numstat", "--no-renames", "-z", await _base(agent)) or ""
    rows = [row.split("\t", 2) for row in numbers.split("\0") if row.count("\t") >= 2]
    changed = frozenset([r[2] for r in rows] + [e[3:] for e in entries if e.startswith("??")])
    return Work(sum(int(r[0]) for r in rows if r[0].isdigit()), sum(int(r[1]) for r in rows if r[1].isdigit()), changed, len(entries))


async def _in_time(agent: Record) -> Work | None:
    try:
        return await asyncio.wait_for(_read(agent), PATIENCE)
    except (TimeoutError, OSError):
        return None


async def read(agents: list[Record]) -> dict[str, Work | None]:
    """By agent id; None where git gave no answer in time or the folder has none. Each folder is read once."""
    by_folder = {a["cwd"]: a for a in agents}
    found = dict(zip(by_folder, await asyncio.gather(*(_in_time(a) for a in by_folder.values()))))
    return {a["id"]: found[a["cwd"]] for a in agents}


# One agent's changes, for another agent to read

MOST_COMMITS, MOST_FILES, MOST_PATCH, MOST_NEW = 30, 100, 12_000, 50
REPORT_PATIENCE = 12.0


async def _left_at(agent: Record) -> str | None:
    """The commit its branch left the project's main line at. None when it works on that line itself."""
    folder = (await _git(agent["cwd"], "rev-parse", "--show-toplevel") or "").strip()
    main = agent["project"] if folder and folder != agent["project"] else None
    tip = await _git(main, "rev-parse", "HEAD") if main else await _git(agent["cwd"], "rev-parse", "--verify", "-q", "origin/HEAD")
    base = await _git(agent["cwd"], "merge-base", "HEAD", tip.strip()) if tip else None
    return base.strip() if base else None


async def _patches(folder: str, base: str, tracked: list[str], new: list[str]) -> list[tuple[str, str]]:
    found = []
    for path in tracked:
        found.append((path, await _git(folder, "--literal-pathspecs", "diff", "--no-color", "--no-ext-diff", "--no-textconv", "--no-renames", base, "--", path) or ""))
    for path in new:
        found.append((path, await _git(folder, "diff", "--no-color", "--no-ext-diff", "--no-textconv", "--no-index", "--", "/dev/null", path, fine=(0, 1)) or ""))
    return found


def patch_text(files: list[tuple[str, str]], limit: int = MOST_PATCH) -> str:
    """Whole files up to the limit, then the names of the rest: a patch cut in a line reads as a change that isn't there."""
    shown: list[str] = []
    left: list[str] = []
    room = limit
    for path, patch in files:
        if len(patch) <= room:
            shown.append(patch)
            room -= len(patch)
        elif not shown and not left:
            shown.append(patch[:limit].rsplit("\n", 1)[0] + f"\n… the rest of {path} is left out ({len(patch)} characters in all)")
            room = 0
        else:
            left.append(path)
    names = ", ".join(left[:20]) + (f" and {len(left) - 20} more" if len(left) > 20 else "")
    return "\n".join([*shown, *([f"… left out, over {limit} characters: {names}. Pass paths to see them."] if left else [])])


async def _numbers(folder: str, base: str) -> list[tuple[str, int, int]]:
    rows = await _git(folder, "diff", "--numstat", "--no-renames", "-z", base) or ""
    return [(path, int(a) if a.isdigit() else 0, int(r) if r.isdigit() else 0) for a, r, path in (row.split("\t", 2) for row in rows.split("\0") if row.count("\t") >= 2)]


async def _changes(agent: Record, uncommitted: bool, patch: bool, wanted: Callable[[str], bool]) -> Record | None:
    head = await _git(agent["cwd"], "rev-parse", "--short", "HEAD")
    folder = (await _git(agent["cwd"], "rev-parse", "--show-toplevel") or "").strip()
    if not head or not folder:
        return None
    left = await _left_at(agent)
    base = "HEAD" if uncommitted or not left else left
    commits = (await _git(folder, "log", "--format=%h %s", f"-{MOST_COMMITS + 1}", f"{left}..HEAD") or "").splitlines() if left and not uncommitted else []
    tracked = [row for row in await _numbers(folder, base) if wanted(row[0])]
    new = [p for p in (await _git(folder, "ls-files", "--others", "--exclude-standard", "-z") or "").split("\0") if p and wanted(p)]
    status = await _git(folder, "status", "--porcelain=v1", "-z", "--no-renames", "-uall")
    ahead = (await _git(folder, "rev-list", "--count", "HEAD", "--not", "--remotes") or "").strip()
    files = [{"path": p, "added": a, "removed": r, "is_new": False} for p, a, r in tracked] + [{"path": p, "added": None, "removed": None, "is_new": True} for p in new]
    return {"folder": folder, "branch": (await _git(folder, "symbolic-ref", "--short", "-q", "HEAD") or "").strip() or None, "head": head.strip(),
            "base": base[:9] if base != "HEAD" else None, "commits": [c[:200] for c in commits[:MOST_COMMITS]], "more_commits": len(commits) > MOST_COMMITS,
            "files": files[:MOST_FILES], "file_count": len(files), "added": sum(r[1] for r in tracked), "removed": sum(r[2] for r in tracked),
            "uncommitted": None if status is None else sum(bool(e) for e in status.split("\0")), "unpushed": int(ahead) if ahead.isdigit() else None,
            "patch": patch_text(await _patches(folder, base, [r[0] for r in tracked[:MOST_FILES]], new[:MOST_NEW])) if patch else None}


async def changes(agent: Record, uncommitted: bool, patch: bool, wanted: Callable[[str], bool]) -> Record | None:
    """None when its folder is no git repository with commits."""
    try:
        return await asyncio.wait_for(_changes(agent, uncommitted, patch, wanted), REPORT_PATIENCE)
    except (TimeoutError, OSError):
        raise Refused("unavailable", f"git didn't answer in time in {agent['cwd']}; try again, with paths or without patch") from None


def as_text(agent: Record, found: Record | None) -> str:
    if found is None:
        return f"{agent['cwd']} isn't a git repository with commits, so there are no changes to show."
    lines = [f"Workspace {found['folder']} · {found['branch'] or 'no branch'} at {found['head']}" + (f" · base {found['base']}" if found["base"] else "")]
    if found["commits"]:
        lines += [f"Commits since {found['base']}:", *(f"  {c}" for c in found["commits"]), *(["  … and older ones"] if found["more_commits"] else [])]
    what, count, new = "Changes since its base, uncommitted included" if found["base"] else "Uncommitted changes", found["file_count"], sum(f["is_new"] for f in found["files"])
    if not count:
        return "\n".join([*lines, f"{what}: none."])
    lines.append(f"{what}: {count} file{'' if count == 1 else 's'}, +{found['added']} −{found['removed']}" + (f", {new} new and not in git yet" if new else ""))
    lines += [f"  {f['path']} (new)" if f["is_new"] else f"  {f['path']} +{f['added']} −{f['removed']}" for f in found["files"]]
    lines += [f"  … and {count - len(found['files'])} more files; pass paths to see them"] if count > len(found["files"]) else []
    return "\n".join([*lines, *(["", found["patch"]] if found["patch"] else [])])
