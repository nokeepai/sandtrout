"""Is a trusted repository on this guest ready to work in? Looks only.

  python3 -I workspace.py NAME        checks ~/work/NAME
  python3 -I workspace.py --dir PATH  checks another folder

Run it on the personal guest, as its own user. It changes nothing, uses no network and runs no code
of the repository: only git, with the programs a repository can name turned off, and `node --version`.
Secrets are counted by file name; their contents, names and remote addresses are never printed.

FIX blocks installing, building or testing. warn is a risk, or a part that won't run. note is for information.
Exit: 0 nothing to fix, 1 something to fix or unreadable, 2 wrong usage, guest or folder.
"""

import argparse
import json
import os
from pathlib import Path
import platform
import re
import shutil
import stat
import subprocess
import sys
import time

FREE_GB = 5  # one large node_modules can be 2 GB
CODE = ["*.mjs", "*.cjs", "*.js", "*.ts", "*.mts", "*.tsx", "*.py", "*.sh", ":!reports", ":!docs"]
MAC_ONLY = r"osascript|xcodebuild|xcrun|pbcopy|codesign|/opt/homebrew|brew install"
SECRET = re.compile(r"\.env(\..+)?|\.secrets|id_(rsa|ecdsa|ed25519)|credentials\.json|.+\.(pem|key|p8|p12)", re.I)
TEMPLATE = re.compile(r"\.(example|sample|template)$", re.I)
MANAGERS = {"package-lock.json": ("npm", "npm ci"), "pnpm-lock.yaml": ("pnpm", "pnpm install --frozen-lockfile"),
            "yarn.lock": ("yarn", "yarn install"), "bun.lock": ("bun", "bun install --frozen-lockfile")}
BROWSER_LIBRARIES = ("libnss3.so", "libgbm.so.1", "libasound.so.2")


def printable(text):
    return "".join(c if c.isprintable() else "?" for c in text)[:160]


def which(name):
    # The PATH Tako gives its commands on a guest (docs/hosting/tools.md), not the caller's.
    home = Path.home()
    return shutil.which(name, path=f"{home}/.local/bin:{home}/.local/node/bin:/usr/local/bin:/usr/bin:/bin")


def run(command, cwd, env, limit=30):
    """What the command prints, or None if it fails or takes too long."""
    try:
        done = subprocess.run(command, cwd=cwd, env=env, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                              stderr=subprocess.DEVNULL, timeout=limit)
    except (OSError, subprocess.TimeoutExpired):
        return None
    return done.stdout.decode("utf-8", "replace") if done.returncode == 0 else None


def git(repo, *args):
    env = {k: v for k, v in os.environ.items() if not k.startswith("GIT_")}
    # No index refresh on disk, no questions, and no transport: a partial clone would fetch by itself.
    env.update(GIT_OPTIONAL_LOCKS="0", GIT_TERMINAL_PROMPT="0", GIT_ALLOW_PROTOCOL="none", LC_ALL="C.UTF-8")
    command = [which("git") or "git"]
    off = {"core.fsmonitor": "false", "core.hooksPath": "/dev/null", "log.showSignature": "false"}
    # `git status` runs the clean filters the config names.
    filters = run([*command, "config", "-z", "--name-only", "--get-regexp", r"^filter\."], repo, env) or ""
    for key in filter(None, filters.split("\0")):
        off[key] = "false" if key.endswith(".required") else ""
    env["GIT_CONFIG_COUNT"] = str(len(off))
    for i, (key, value) in enumerate(off.items()):
        env[f"GIT_CONFIG_KEY_{i}"], env[f"GIT_CONFIG_VALUE_{i}"] = key, value
    return run([*command, *args], repo, env)


def names(output):
    return [n for n in (output or "").split("\0") if n]


def files_with(repo, pattern, paths=CODE):
    return names(git(repo, "grep", "-lzE", "-e", pattern, "--", *paths))


def read_json(path):
    try:
        value = json.loads(path.read_text())
    except (OSError, ValueError):
        return {}
    return value if isinstance(value, dict) else {}


# --- Work that exists only here ------------------------------------------------------------------
def branch(repo):
    name = (git(repo, "symbolic-ref", "-q", "--short", "HEAD") or "").strip()
    if not name:
        yield "warn", "HEAD is detached: new commits would be on no branch"
        return
    ref = git(repo, "for-each-ref", "--format=%(upstream:short)%00%(upstream:track,nobracket)", f"refs/heads/{name}")
    upstream, _, track = (ref or "").strip("\n").partition("\0")
    if not upstream:
        yield "warn", f"branch {name} has no upstream"
    elif track == "gone":
        yield "warn", f"branch {name}: its upstream {upstream} is gone"
    else:
        yield "note" if track else "ok", f"branch {name}, {track or 'level'} with {upstream}, {last_fetch(repo)}"


def last_fetch(repo):
    folder = (git(repo, "rev-parse", "--git-common-dir") or "").strip()
    try:
        days = int((time.time() - (repo / folder / "FETCH_HEAD").stat().st_mtime) // 86400)
    except OSError:
        return "as of the clone"
    return "as of today's fetch" if days < 1 else f"as of a fetch {days} days ago"


def changes(folder):
    """Changed and untracked paths, or None if git can't tell."""
    out = git(folder, "status", "--porcelain", "-z", "--no-renames", "--untracked-files=normal",
              "--ignore-submodules=dirty", "--", ".", ":(exclude).tako", ":(exclude).claude/worktrees")
    return None if out is None else len(names(out))


def worktrees(repo):
    found = []
    for block in (git(repo, "worktree", "list", "--porcelain", "-z") or "").split("\0\0"):
        fields = dict(line.partition(" ")[::2] for line in block.split("\0") if line)
        if "worktree" in fields:
            found.append((Path(fields["worktree"]), fields.get("HEAD", "")))
    return found


def local_work(repo):
    trees = worktrees(repo)
    here = changes(repo)
    if here is None or not trees:
        yield "FIX", "git can't read all of this checkout; don't count it as clean"
    elif here:
        yield "warn", f"{here} uncommitted paths, only on this guest"
    others = [path for path, _ in trees if path != repo]
    counts = [changes(path) for path in others if path.is_dir()]
    if counts:
        dirty = sum(1 for n in counts if n)
        yield "warn" if dirty or None in counts else "note", (
            f"{len(counts)} other worktrees: {dirty} with uncommitted work, {counts.count(None)} unreadable")
    if missing := len(others) - len(counts):
        yield "warn", f"{missing} worktree records point to missing folders; look before `git worktree prune`"
    heads = [head for _, head in trees if head.strip("0")]
    ahead = git(repo, "rev-list", "--count", *heads, "--branches", "--not", "--remotes")
    if ahead is None:
        yield "FIX", "git can't tell which commits are pushed"
    elif int(ahead):
        yield "warn", f"{int(ahead)} commits are on no remote, over all branches and worktrees"
    if stashes := len((git(repo, "stash", "list") or "").splitlines()):
        yield "warn", f"{stashes} stashes, only on this guest"
    if (repo / ".gitmodules").exists():
        yield "warn", "work inside submodules isn't checked"


def git_setup(repo):
    if not all((git(repo, "config", "--get", key) or "").strip() for key in ("user.name", "user.email")):
        yield "warn", "git has no user.name or user.email here, so commits will fail"
    if (git(repo, "rev-parse", "--is-shallow-repository") or "").strip() == "true":
        full = files_with(repo, r"fetch-depth: *0", [".github"])
        yield "FIX" if full else "warn", "shallow clone" + (", and CI needs the full history" if full else "")
    if (repo / ".gitleaks.toml").exists():
        if not which("gitleaks"):
            yield "warn", "gitleaks is missing: commits are refused or unscanned (use a current release; apt's may be too old)"
        folder = repo / (git(repo, "rev-parse", "--git-common-dir") or ".git").strip()
        if not (folder / "hooks/pre-commit").exists() and not git(repo, "config", "--local", "--get", "core.hooksPath"):
            yield "warn", "the pre-commit secret scan isn't installed in this clone (see the project's hooks script)"


# --- Secrets, by name only -----------------------------------------------------------------------
def looks_secret(name):
    base = Path(name).name
    return bool(SECRET.fullmatch(base)) and not TEMPLATE.search(base)


def secrets(repo):
    others = ("ls-files", "-z", "--others", "--exclude-standard")
    listed = [git(repo, "ls-files", "-z"), git(repo, *others), git(repo, *others, "--ignored", "--directory")]
    if None in listed:
        yield "FIX", "git can't list the files, so secrets weren't looked for"
    tracked, loose, ignored = ([n for n in names(out) if looks_secret(n)] for out in listed)
    if tracked:
        yield "warn", f"{len(tracked)} tracked files are named like secrets"
    if loose:
        yield "warn", f"{len(loose)} files named like secrets aren't ignored: `git add` would take them"
    if ignored:
        yield "note", f"{len(ignored)} ignored files or folders named like secrets; every project on this guest can read them"
    exposed = 0
    for name in {*loose, *ignored}:
        try:
            mode = (repo / name).lstat().st_mode
        except OSError:
            continue
        exposed += not stat.S_ISLNK(mode) and bool(mode & 0o077)
    if exposed:
        yield "warn", f"{exposed} of them are open to other accounts (chmod 600, folders 700)"
    if (repo / ".env.example").exists() and not (repo / ".env").exists():
        yield "note", "no .env, only .env.example: use development values, not a copy of production's"
    remotes = names(git(repo, "config", "-z", "--get-regexp", r"^remote\..*\.(push)?url$"))
    if any(re.search(r"https?://[^/\s]+@", value) for value in remotes):
        yield "warn", "a remote's address may hold a credential; use `gh auth login` on the guest instead"


# --- Tools and dependencies ----------------------------------------------------------------------
def numbers(text):
    found = re.fullmatch(r"\s*(?:>=|\^|~)?\s*v?(\d+)(?:\.(\d+))?(?:\.(\d+))?\s*", text or "")
    return tuple(int(n or 0) for n in found.groups()) if found else None


def node(repo, package):
    path = which("node")
    out = run([path, "--version"], "/", {"HOME": str(Path.home()), "PATH": "/usr/bin:/bin"}) if path else None
    have = numbers(out)
    if not have:
        yield "FIX", "Node is missing or doesn't run (bootstrap.sh installs it)"
        return
    engines = package.get("engines")
    wanted = engines.get("node") if isinstance(engines, dict) else None
    least = numbers(wanted) if isinstance(wanted, str) else None
    shown = ".".join(map(str, have))
    if wanted and not least:
        yield "note", f"Node {shown}; can't judge the range in package.json's engines"
    elif least and (have < least or (not wanted.strip().startswith(">") and have[0] != least[0])):
        yield "FIX", f"Node {shown}, but the project needs {wanted}"
    else:
        yield "ok", f"Node {shown}"
    for name in (".node-version", ".nvmrc"):
        try:
            pin = numbers((repo / name).read_text())
        except (OSError, ValueError):
            continue
        if pin and pin[0] != have[0]:
            yield "warn", f"{name} pins Node {pin[0]}, this guest runs {have[0]}: a pass here may differ from CI"
        break


def allowed(values, mine):
    """npm's rule for a package's os and cpu lists, such as ["linux"] or ["!win32"]."""
    if not values:
        return True
    values = [values] if isinstance(values, str) else values
    return f"!{mine}" not in values and (mine in values or all(v.startswith("!") for v in values))


def npm_install(repo, command):
    locked = read_json(repo / "package-lock.json").get("packages") or {}
    installed = read_json(repo / "node_modules/.package-lock.json").get("packages") or {}
    if not locked or not installed:
        yield "FIX", f"can't compare node_modules with the lockfile; run `{command}`"
        return
    cpu = {"x86_64": "x64", "aarch64": "arm64"}.get(platform.machine(), platform.machine())
    foreign = sum(1 for p in installed.values() if not (allowed(p.get("os"), "linux") and allowed(p.get("cpu"), cpu)))
    stale = sum(1 for path, p in locked.items() if path.startswith("node_modules/") and (
        installed[path].get("version") != p.get("version") if path in installed
        else not any(p.get(kind) for kind in ("optional", "devOptional", "peer"))))
    if foreign:
        yield "FIX", f"node_modules was made on another system ({foreign} packages); run `{command}` here"
    elif stale:
        yield "FIX", f"{stale} packages differ from the lockfile; run `{command}`"
    else:
        yield "ok", f"node_modules matches the lockfile ({len(installed)} packages)"


def dependencies(repo):
    lock = next((name for name in MANAGERS if (repo / name).exists()), None)
    if not lock:
        yield "warn", "no lockfile, so installs aren't repeatable"
        return
    manager, command = MANAGERS[lock]
    if not which(manager):
        yield "FIX", f"{manager} is missing"
    if not (repo / "node_modules").is_dir():
        yield "FIX", f"dependencies aren't installed; run `{command}` (network, runs install scripts)"
    elif manager == "npm":
        yield from npm_install(repo, command)
    else:
        yield "note", f"node_modules is there; not compared with {lock}"
    nested = [Path(n).parent for n in names(git(repo, "ls-files", "-z", "--", *(f"*/{m}" for m in MANAGERS)))]
    if bare := [str(p) for p in nested if not (repo / p / "node_modules").is_dir()]:
        yield "note", f"separate installs, only for work on them: {', '.join(sorted(bare)[:4])}"


def programs(repo):
    for name, package in (("ffmpeg", "ffmpeg"), ("openssl", "openssl")):
        users = files_with(repo, f"['\"]{name}['\"]")
        if users and not which(name):
            yield "warn", f"{name} is missing, {len(users)} files run it: tests skip or fail (root: apt-get install {package})"
    if users := files_with(repo, "['\"]initdb['\"]"):
        found = sorted(Path("/usr/lib/postgresql").glob("*/bin/initdb"))
        if not found:
            yield "warn", f"Postgres is missing, {len(users)} files start one: tests skip or fail (root: apt-get install postgresql)"
        elif files_with(repo, "PG_BIN"):
            yield "note", f"for the Postgres tests set PG_BIN={found[-1].parent}"


def browser(repo, package):
    wanted = {**(package.get("dependencies") or {}), **(package.get("devDependencies") or {})}
    if not {"@playwright/test", "playwright"} & set(wanted):
        return
    browsers = read_json(repo / "node_modules/playwright-core/browsers.json").get("browsers") or []
    revision = next((b.get("revision") for b in browsers if b.get("name") == "chromium-headless-shell"), None)
    cache = Path.home() / ".cache/ms-playwright"
    if not revision:
        yield "note", "Playwright's browser can be checked once dependencies are installed"
    elif not (cache / f"chromium_headless_shell-{revision}/INSTALLATION_COMPLETE").exists():
        yield "warn", "Playwright's Chromium is missing, so no browser tests: `npx playwright install chromium`"
    library = Path(f"/usr/lib/{platform.machine()}-linux-gnu")
    if not all((library / name).exists() for name in BROWSER_LIBRARIES):
        yield "warn", "Chromium's system libraries are missing (root: `npx playwright install-deps chromium`)"


def mac(repo, package):
    tracked = names(git(repo, "ls-files", "-z"))
    if any(re.search(r"\.(xcodeproj|xcworkspace)/", name) for name in tracked) or files_with(
            repo, r"^import (AppKit|Cocoa|SwiftUI|UIKit)", ["*.swift"]):
        yield "warn" if package else "FIX", "has an Apple app: that part builds only on a Mac"
    if users := files_with(repo, MAC_ONLY):
        yield "note", f"{len(users)} code files name Mac tools or Homebrew paths, such as {users[0]}"


def disk(repo):
    try:
        free = shutil.disk_usage(repo).free
    except OSError:
        yield "FIX", "Couldn't check disk space on this workspace volume."
        return
    if free < FREE_GB * 1_000_000_000:
        # Rounding up could show a failing workspace as already at the minimum.
        yield "FIX", f"{free // 1_000_000:,} MB free. Make at least {FREE_GB} GB available on this volume."
    else:
        yield "ok", f"{free / 1e9:.1f} GB of disk free"


def check(repo):
    package = read_json(repo / "package.json")
    yield from branch(repo)
    yield from local_work(repo)
    yield from git_setup(repo)
    yield from secrets(repo)
    yield from mac(repo, package)
    yield from disk(repo)
    if package:
        yield from node(repo, package)
        yield from dependencies(repo)
        yield from programs(repo)
        yield from browser(repo, package)
    elif (repo / "package.json").exists():
        yield "FIX", "package.json can't be read"
    else:
        yield "warn", "no package.json: this script can't judge how the project builds"


# --- The guest and the folder --------------------------------------------------------------------
def guest_problem():
    if platform.system() != "Linux":
        return f"this runs on the guest, not on {platform.system()}"
    if os.geteuid() == 0:
        return "run this as the guest's own user, not as root"
    try:
        release = Path("/etc/os-release").read_text()
    except OSError:
        release = ""
    return None if re.search(r'^ID="?ubuntu"?$', release, re.M) else "this is for Ubuntu guests"


def find_repo(name, folder):
    """The folder to check and what is wrong with it, one of them None."""
    if name and not re.fullmatch(r"[A-Za-z0-9_][A-Za-z0-9._-]*", name):
        return None, "NAME is a folder in ~/work; use --dir for another place"
    repo = Path(folder).expanduser() if folder else Path.home() / "work" / name
    if not repo.is_dir():
        return None, "no such folder"
    if not which("git"):
        return None, "git is missing"
    repo = repo.resolve()
    top = git(repo, "rev-parse", "--show-toplevel")
    if top is None:
        return None, "git can't read a checkout there (not a repository, unfinished, or another user's)"
    return (repo, None) if Path(top.rstrip("\n")) == repo else (None, "that is inside a repository; give its top folder")


def main(argv=None):
    parser = argparse.ArgumentParser(prog="workspace.py", description="Check a trusted repository on this guest. Changes nothing.")
    where = parser.add_mutually_exclusive_group(required=True)
    where.add_argument("name", nargs="?", help="folder in ~/work")
    where.add_argument("--dir", help="another folder")
    args = parser.parse_args(argv)
    repo, problem = None, guest_problem()
    if not problem:
        repo, problem = find_repo(args.name, args.dir)
    if problem:
        print(f"error: {problem}", file=sys.stderr)
        return 2
    count = {"FIX": 0, "warn": 0}
    print(printable(f"{repo.name} on {platform.machine()}"))
    for level, text in check(repo):
        count[level] = count.get(level, 0) + 1
        print(f"{level:<5} {printable(text)}")
    print(f"result: {count['FIX']} to fix, {count['warn']} warnings. Nothing was built, run or fetched.")
    return 1 if count["FIX"] else 0


if __name__ == "__main__":
    sys.exit(main())
