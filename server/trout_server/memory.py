"""What the organizer remembers beyond its conversation: facts per project, the user's preferences, lessons.

Bounded, so it stays cheap to read in full. The rules and limits are the Mac app's.
"""

import json
import os
import re
import time
import uuid
from pathlib import Path

from .brain import Brain, one_line
from .errors import Refused
from .store import Record

SECTIONS = ("project", "preference", "lesson")
TOPICS = ("stack", "test", "build", "run", "convention", "note")
SINGLE = TOPICS[:4]  # a new test command replaces the old one
MOST_IN_PROJECT, MOST_IN_SECTION, MOST_PROJECTS = 15, 30, 40
MOST_TEXT = 300

_SECRETS = [(what, re.compile(pattern, re.IGNORECASE)) for what, pattern in (
    ("an API key", r"\b(sk|pk|rk)[-_][A-Za-z0-9_-]{16}"),
    ("a GitHub token", r"\b(gh[pousr]_[A-Za-z0-9]{20}|github_pat_[A-Za-z0-9_]{20})"),
    ("an AWS access key", r"\bAKIA[0-9A-Z]{16}\b"),
    ("a Slack token", r"\bxox[abposr]-[A-Za-z0-9-]{10}"),
    ("a Google API key", r"\bAIza[0-9A-Za-z_-]{35}"),
    ("a private key", r"-----BEGIN [A-Z ]*PRIVATE KEY"),
    ("a JSON web token", r"[A-Za-z0-9_-]{8}\.eyJ[A-Za-z0-9_-]{8}[A-Za-z0-9_-]*\.[A-Za-z0-9_-]{8}"),
    ("a bearer token", r"\bbearer\s+[A-Za-z0-9._~+/=-]{20}"),
    ("a password in a URL", r"://[^\s/:@]+:[^\s/@]{3}[^\s/@]*@"),
    ("a password or token", r"\b(password|passwd|secret|api[_-]?key|token)\s*[:=]\s*\S{6}"))]


def secret_in(text: str) -> str | None:
    return next((what for what, pattern in _SECRETS if pattern.search(text)), None)


def _same(a: str, b: str) -> bool:
    return [c for c in a.lower() if c.isalnum()] == [c for c in b.lower() if c.isalnum()]


def facts(brain: Brain, section: str, project: str | None = None) -> list[Record]:
    """Newest first."""
    found = [f for f in brain.store.all("fact") if f["section"] == section and f["project"] == project]
    return sorted(found, key=lambda f: f["at"], reverse=True)


def projects(brain: Brain) -> list[str]:
    return sorted({f["project"] for f in brain.store.all("fact") if f["project"]})


def project_key(brain: Brain, folder: str) -> str | None:
    """The remembered project a folder belongs to: the longest known path that contains it."""
    return max((p for p in projects(brain) if folder == p or folder.startswith(p.rstrip("/") + "/")), key=len, default=None)


def add(brain: Brain, section: str, text: str, project: str | None, topic: str | None, at: float, dropped: list[str] | None = None) -> bool:
    """Keeps one copy of each fact. False when a newer one of its kind is there already, as an import can find.
    `dropped` gets the texts that had to go because there is no room."""
    def drop(old: Record) -> None:
        brain.store.remove("fact", old["id"], "full")
        if dropped is not None:
            dropped.append(old["text"])
    text = one_line(text, MOST_TEXT)
    present = facts(brain, section, project)
    rivals = [f for f in present if _same(f["text"], text) or topic in SINGLE and f["topic"] == topic]
    if any(f["at"] >= at for f in rivals):
        return False
    with brain.store.change():
        for rival in rivals:
            brain.store.remove("fact", rival["id"], "replaced")
        brain.store.put("fact", {"id": str(uuid.uuid4()), "section": section, "project": project, "topic": topic, "text": text, "at": at})
        for old in facts(brain, section, project)[MOST_IN_PROJECT if project else MOST_IN_SECTION:]:
            drop(old)
        known = projects(brain)
        if len(known) > MOST_PROJECTS:
            for old in facts(brain, "project", min(known, key=lambda p: facts(brain, "project", p)[0]["at"])):
                drop(old)
    return True


def _folder(raw: object) -> str:
    if not isinstance(raw, str) or not raw.strip():
        raise Refused("bad_request", "a project fact needs project (its folder)")
    path = os.path.normpath(os.path.expanduser(raw.strip()))
    if not os.path.isabs(path):
        raise Refused("bad_request", "project is a folder: an absolute path or ~/…")
    return path


def remember(brain: Brain, args: Record) -> str:
    section, text, topic = args.get("section"), args.get("text"), args.get("topic")
    if section not in SECTIONS:
        raise Refused("bad_request", "section is project, preference or lesson")
    if not isinstance(text, str) or not text.strip():
        raise Refused("bad_request", "text is empty")
    project = _folder(args.get("project")) if section == "project" else None
    if project:
        project = project_key(brain, project) or project
    if args.get("forget") is True:
        gone = [f for f in facts(brain, section, project) if text.strip().lower() in f["text"].lower()]
        with brain.store.change():
            for fact in gone:
                brain.store.remove("fact", fact["id"], "forgotten")
        return f"forgot {len(gone)}" if gone else "nothing matched"
    if secret_in(text):
        raise Refused("bad_request", "that looks like a secret; never store secrets")
    add(brain, section, text, project, (topic if topic in TOPICS else "note") if project else None, time.time())
    return "remembered" + (f" for {project}" if project else "")


# Recalling

def _read(folder: Path, name: str) -> str:
    try:
        with (folder / name).open(encoding="utf-8", errors="replace") as file:
            return file.read(200_000)
    except OSError:
        return ""


def detected(folder: Path) -> list[str]:
    """The commands a project's files give away, as the app's action buttons find them."""
    def has(*names: str) -> bool:
        return any((folder / name).exists() for name in names)
    try:
        scripts = json.loads(_read(folder, "package.json") or "{}").get("scripts")
    except (ValueError, AttributeError):
        scripts = None
    if isinstance(scripts, dict):
        runner = "pnpm" if has("pnpm-lock.yaml") else "bun" if has("bun.lockb", "bun.lock") else "yarn" if has("yarn.lock") else "npm run"
        return [f"{name}: {runner} {name}" for name in ("test", "build", "lint", "typecheck") if name in scripts]
    for file, commands in (("Cargo.toml", ["build: cargo build", "test: cargo test", "lint: cargo clippy"]),
                           ("Package.swift", ["build: swift build", "test: swift test"]),
                           ("go.mod", ["build: go build ./...", "test: go test ./..."]),
                           ("pyproject.toml", ["test: pytest"]), ("pytest.ini", ["test: pytest"])):
        if has(file):
            return commands
    return [f"{name}: make {name}" for name in re.findall(r"^([a-zA-Z][\w-]*)\s*:(?!=)", _read(folder, "Makefile"), re.M)[:4]]


def about(brain: Brain, folder: str) -> str | None:
    key = project_key(brain, folder)
    known = sorted(facts(brain, "project", key), key=lambda f: TOPICS.index(f["topic"])) if key else []
    lines = [f"  - {f['topic']}: {f['text']}" for f in known]
    if not {"test", "build"} <= {f["topic"] for f in known} and (found := detected(Path(folder))):
        lines.append(f"  - detected {', '.join(found)}")
    return f"What you know about {key or folder} (put what the maker needs in its brief):\n" + "\n".join(lines) if lines else None


def recall(brain: Brain, args: Record) -> str:
    parts = [f"{title}:\n" + "\n".join(f"  - {f['text']}" for f in found)
             for title, section in (("User preferences", "preference"), ("Lessons", "lesson")) if (found := facts(brain, section))]
    if args.get("project"):
        folder = _folder(args["project"])
        parts.append(about(brain, folder) or f"Nothing known about {folder} yet.")
    elif projects(brain):
        parts.append("Projects: " + ", ".join(projects(brain)))
    return "\n".join(parts) or "Nothing remembered yet. Use remember when you learn something durable."
