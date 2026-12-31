#!/usr/bin/env python3
"""Tako becomes Sandtrout: renames words, identifiers, files and folders in this checkout.

    scripts/rebrand.py            rename everything (needs a clean checkout; commits nothing)
    scripts/rebrand.py --check    list every old name that is left and has no reason to be; exit 1 if any
    scripts/rebrand.py --words    list the places where "agent" and "group" become "maker" and "ring"

It gives the same result each time, and running it twice changes nothing more. What must keep an old
name is in scripts/rebrand-keep.txt, or marked in the code with `rebrand:keep`.
"""
import fnmatch
import io
import re
import shutil
import subprocess
import sys
import tokenize
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
KEEP = ROOT / "scripts/rebrand-keep.txt"
Span = tuple[int, int]

# In this order: the long names first. `sumi` and `tako` only where a word begins, as "resuming" and
# "assuming" hold one of them too.
NAMES = [(re.compile(old), new) for old, new in [
    (r"tako-brain", "trout-server"), (r"tako_brain", "trout_server"),
    (r"tako-schedule", "trout-schedule"), (r"tako_schedule", "trout_schedule"),
    (r"Tako", "Sandtrout"), (r"(?<![a-z])tako", "sandtrout"), (r"TAKO", "SANDTROUT"),
    (r"Sumi(?!ng)", "Naib"), (r"(?<![a-z])sumi", "naib"), (r"SUMI", "NAIB"),
]]
WRONG = re.compile(r"\b[Aa]n (?:maker|ring)s?\b")
OLD = re.compile(r"tako|(?<![a-z])sumi|Sumi(?!ng)|SUMI|hyperterm", re.IGNORECASE)
RESUMING = re.compile(r"(?i)(?<=[a-z])sumi(?=ng|ption)")

# Where a plain rename would be wrong: the old text, once in that file, and what takes its place.
EDITS = [
    # Its raw value goes over the wire, also from the `ht` of agents that run now.
    ("Sources/Shared/ControlProtocol.swift", "    case sumi          //", '    case naib = "sumi" //'),
    ("Sources/Tako/Cloud/AutomationThread.swift", '"Agent-reported measurement"', '"Maker-reported measurement"'),
    ("Sources/Tako/Model/SessionStore+SumiBrain.swift", '"group " + describe', '"ring " + describe'),
    # `ht sumi` is in the habits and scripts of those who used it.
    ("Sources/ht/main.swift", 'case "sumi":', 'case "naib", "sumi":'),
]

# "agent" and "group" as people and models read them. Never next to a quote, in a code span, in a path
# or in a longer name, and not where the word means something else.
WORDS = [("agent", "maker"), ("group", "ring")]
NOT_OURS = re.compile(r"(?i)\b(?:user|ssh|launch|sub)[- ]?agents?\b|\bagent sdk\b|"
                      r"\b(?:process|capture|tab|user|unix|settings|by|age) groups?\b|\bgroups? (?:by|of (?:\d|two|three|people|settings))\b")
WORD = re.compile(r"(?:(?<!\w)(?P<article>[Aa]n )|(?<![\w./@#$<\\\"'`{-]))(?P<word>[Aa]gent|[Gg]roup)(?P<end>s?)(?![\w/\"`<>=({-]|\.\w|: ?[\[{\"]|\) ?\{)")
COMMAND = re.compile(r"(?<![\w./\"$-])ht(?= (?:ls|list|send|read|new|keys?|approve|always|deny|status|layout|focus|close|restart|rename|whoami|doctor|quit|link|sumi|help|browser|heavy)\b|`)")
# Swift that is shell for another machine, where "agent" is a function or a file.
SHELL = ["Sources/*/Cloud/Box*.swift", "Sources/*/Cloud/Move*.swift", "Sources/*/Cloud/GoldenBox.swift", "Sources/*/IPC/RemoteAgentConfig.swift",
         "Sources/*/Launch/AgentIntegration.swift"]
# Right before a text that is compared and not shown.
COMPARED = re.compile(r'(?:\bcase (?:"[^"]*", *)*|[=!]= )"$')
# What such a script says to people, all on one line.
SAID = re.compile(r'\b(?:fail|step|stays|echo|say_list \w+) "[^"\n]*|\bsys\.exit\("[^"\n]*')


def git(*arguments: str) -> str:
    return subprocess.run(["git", "-C", str(ROOT), *arguments], check=True, capture_output=True, text=True).stdout


def renamed(text: str) -> str:
    for old, new in NAMES:
        text = old.sub(new, text)
    return text


# --- What stays ---

def rules() -> list[tuple[re.Pattern[str], list[str], str]]:
    found = []
    for number, line in enumerate(KEEP.read_text().splitlines(), 1):
        if not line or line.startswith("#"):
            continue
        parts = line.split("  ::  ")
        if len(parts) != 3:
            raise SystemExit(f"rebrand: {KEEP.name}:{number} needs an expression, files and a reason")
        found.append((re.compile(parts[0], re.MULTILINE | (re.DOTALL if parts[0] == ".*" else 0)), parts[1].split(), line))
    return found


def is_for(globs: list[str], path: str) -> bool:
    """A rule names a file by its old path and also holds after the rename."""
    for glob in (g.lstrip("?") for g in globs):
        for form in (glob, renamed(glob)):
            if form == "*" or path == form or path.startswith(form.rstrip("/") + "/") or fnmatch.fnmatch(path, form):
                return True
    return False


def marked(text: str) -> list[Span]:
    """Lines and blocks with the marker in them."""
    spans, start, at = [], None, 0
    for line in text.splitlines(keepends=True):
        if "rebrand:keep-start" in line and start is None:
            start = at
        elif "rebrand:keep-end" in line and start is not None:
            spans.append((start, at + len(line)))
            start = None
        elif "rebrand:keep" in line:
            spans.append((at, at + len(line)))
        at += len(line)
    if start is not None:
        raise ValueError("rebrand:keep-start without its end")
    return spans


def kept(path: str, text: str, keep: list) -> list[Span]:
    spans = marked(text)
    for expression, globs, _ in keep:
        if is_for(globs, path):
            spans += [match.span() for match in expression.finditer(text) if match.end() > match.start()]
    merged: list[Span] = []
    for start, end in sorted(spans):
        if merged and start <= merged[-1][1]:
            merged[-1] = (merged[-1][0], max(end, merged[-1][1]))
        else:
            merged.append((start, end))
    return merged


def moved(path: str, keep: list) -> str:
    """A file's new path. The list holds for names as for texts, but not a rule for a whole file."""
    stay = [m.span() for expression, globs, _ in keep if expression.pattern != ".*" and is_for(globs, path) for m in expression.finditer(path)]
    for old, new in NAMES:
        parts, at = [], 0
        for match in old.finditer(path):
            if outside(stay, *match.span()):
                parts += [path[at:match.start()], new]
                at = match.end()
        if parts:
            # One name in a path of ours at a time: spans move with what was put in before them.
            path = "".join([*parts, path[at:]])
            stay = [m.span() for expression, globs, _ in keep if expression.pattern != ".*" and is_for(globs, path) for m in expression.finditer(path)]
    return path


def outside(spans: list[Span], start: int, end: int) -> bool:
    return not any(a < end and start < b for a, b in spans)


# --- What people and models read ---

def swift_literals(text: str) -> list[list[Span]]:
    """Every string literal as its pieces of text, without the code in its interpolations."""
    found: list[list[Span]] = []

    def code(at: int, closes: str) -> int:
        depth = 0
        while at < len(text):
            if text.startswith("//", at):
                at = text.find("\n", at) if "\n" in text[at:] else len(text)
            elif text.startswith("/*", at):
                at = text.find("*/", at) + 2 if "*/" in text[at:] else len(text)
            elif opening := re.compile(r'(#*)("""|")').match(text, at):
                at = literal(opening.end(), opening[1], opening[2])
            elif closes and text[at] == closes and depth == 0:
                return at + 1
            else:
                depth += {"(": 1, ")": -1}.get(text[at], 0) if closes else 0
                at += 1
        return at

    def literal(at: int, hashes: str, quote: str) -> int:
        start, pieces = at, []
        found.append(pieces)
        while at < len(text):
            if text.startswith(quote + hashes, at):
                pieces.append((start, at))
                return at + len(quote + hashes)
            if text.startswith("\\" + hashes + "(", at):
                pieces.append((start, at))
                start = at = code(at + 2 + len(hashes), ")")
            elif text.startswith("\\" + hashes, at):
                at += len(hashes) + 2
            elif text[at] == "\n" and quote == '"':
                return at  # not a literal after all
            else:
                at += 1
        return at

    code(0, "")
    return found


def swift_strings(text: str) -> list[Span]:
    return [piece for pieces in swift_literals(text) for piece in pieces]


def python_strings(text: str) -> list[Span]:
    lines = [0]
    for line in text.splitlines(keepends=True):
        lines.append(lines[-1] + len(line))
    try:
        tokens = list(tokenize.generate_tokens(io.StringIO(text).readline))
    except (tokenize.TokenError, SyntaxError):
        return []
    found, before = [], tokenize.NEWLINE
    for token in tokens:
        if token.type in (tokenize.NL, tokenize.COMMENT):
            continue
        start, end = (lines[row - 1] + column for row, column in (token.start, token.end))
        if token.type == getattr(tokenize, "FSTRING_MIDDLE", -1):
            found.append((start, end))
        # A string where a statement begins is a docstring, which only we read.
        elif token.type == tokenize.STRING and before not in (tokenize.NEWLINE, tokenize.INDENT, tokenize.DEDENT):
            opening = re.match(r"""[A-Za-z]*("{3}|'{3}|"|')""", token.string)
            found.append((start + opening.end(), end - len(opening[1])))
        before = token.type
    return found


def is_prose(text: str) -> bool:
    """Words with a space between them, or one capitalised word, as a button has."""
    return bool(re.search(r"[A-Za-z\ufffc][a-z',.;:!?…]* +[A-Za-z@\"“‘#(0-9\ufffc]|^\d+ [a-z]", text)) or bool(re.fullmatch(r"\s*[AG]\w+[…:]?\s*", text))


def readable(path: str, text: str) -> list[Span]:
    if path.endswith(".swift") and path.startswith(("Sources/", "Tests/")):
        # A piece counts as words when its whole literal does: "\\(count) agents" is a sentence too.
        shell, found = any(fnmatch.fnmatch(path, glob) for glob in SHELL), []
        for pieces in swift_literals(text):
            whole = "\ufffc".join(text[a:b] for a, b in pieces)
            if shell and "\n" in whole:
                found += [(a + m.start(), a + m.end()) for a, b in pieces for m in SAID.finditer(text[a:b])]
            elif pieces and COMPARED.search(text, text.rfind("\n", 0, pieces[0][0]) + 1, pieces[0][0]) and path.startswith("Sources/"):
                continue  # a value the code asks for, such as "Agent", a tool of Claude Code
            elif is_prose(whole):
                found += pieces
        return found
    if path.startswith("server/") and (path.endswith(".py") or "/bin/" in path):
        return [(a, b) for a, b in python_strings(text) if is_prose(text[a:b]) or re.search(r"\b(?:agent|group)s?\b", text[a:b]) and " " in text[a:b]]
    if path.endswith(".md") and not path.startswith("Packages/"):
        spans, at = [], 0
        for fence in re.finditer(r"```.*?```|`[^`\n]*`", text, re.DOTALL):
            spans.append((at, fence.start()))
            at = fence.end()
        return spans + [(at, len(text))]
    return []


def words(text: str) -> list[tuple[int, int, str]]:
    """Each place where one of our two words is meant, and what it becomes."""
    taken, found = [m.span() for m in NOT_OURS.finditer(text)], []
    for match in WORD.finditer(text):
        if not outside(taken, *match.span()):
            continue
        old = match["word"]
        new = dict(WORDS)[old.lower()]
        article = (match["article"] or "").replace("n ", " ") if old.lower() == "agent" else match["article"] or ""
        found.append((*match.span(), article + (new.capitalize() if old[0].isupper() else new) + match["end"]))
    return found


# --- A file ---

def changes(path: str, text: str, keep: list) -> list[tuple[int, int, str]]:
    stay, found = kept(path, text, keep), []
    for start, end in readable(path, text):
        part = text[start:end]
        found += [(start + a, start + b, new) for a, b, new in words(part) if outside(stay, start + a, start + b)]
        found += [(start + m.start(), start + m.end(), "trout") for m in COMMAND.finditer(part) if outside(stay, start + m.start(), start + m.end())]
    if path.endswith(".md"):
        found += [(m.start() + 1, m.start() + 3, "trout") for m in re.finditer(r"`ht(?=[ `])", text) if outside(stay, *m.span())]
    for old, new in NAMES:
        for match in old.finditer(text):
            if outside(stay, *match.span()) and not any(a < match.end() and match.start() < b for a, b, _ in found):
                found.append((*match.span(), new))
    return sorted(found)


def rewritten(path: str, text: str, keep: list) -> str:
    for file, old, new in EDITS:
        if path in (file, renamed(file)) and old in text:
            text = text.replace(old, new, 1)
    parts, at = [], 0
    for start, end, new in changes(path, text, keep):
        parts += [text[at:start], new]
        at = end
    return "".join([*parts, text[at:]])


def files() -> list[str]:
    """What the script looks at: not itself and its list, which are about the old names."""
    own = {"scripts/rebrand.py", "scripts/names-elsewhere.txt", "scripts/rebrand-keep.txt", "scripts/check-names.sh"}
    return [path for path in git("ls-files", "-z").split("\0")
            if path and path not in own and (ROOT / path).is_file() and not (ROOT / path).is_symlink()]


def read(path: str) -> str | None:
    data = (ROOT / path).read_bytes()
    if b"\0" in data:
        return None
    try:
        return data.decode()
    except UnicodeDecodeError:
        return None


# --- The three things it does ---

def rename() -> None:
    if git("status", "--porcelain", "--untracked-files=no"):
        raise SystemExit("rebrand: there are changes that aren't committed; commit them first")
    keep, texts, moves = rules(), 0, 0
    for path in files():
        text = read(path)
        if text is not None:
            new = rewritten(path, text, keep)
            if new != text:
                (ROOT / path).write_bytes(new.encode())
                texts += 1
        if (target := moved(path, keep)) != path:
            (ROOT / target).parent.mkdir(parents=True, exist_ok=True)
            if (ROOT / target).exists():
                raise SystemExit(f"rebrand: {target} is there already")
            git("mv", path, target)
            moves += 1
    git("add", "-u")
    for top in ("Sources", "Tests", "server", "docs", "Resources"):
        for folder in sorted((ROOT / top).rglob("*"), reverse=True):
            if folder.is_dir() and not folder.is_symlink() and OLD.search(folder.name) and not any(p.is_file() and p.parent.name != "__pycache__" for p in folder.rglob("*")):
                shutil.rmtree(folder)  # nothing in it but what Python made
    print(f"rebrand: {texts} files changed, {moves} renamed. Now: scripts/check-names.sh, then build.")


def old_words(path: str, text: str) -> list[int]:
    """Where a text for people or models still says agent or group. Casts a wider net than `words`, so a
    place the rename doesn't understand shows up here; one that is right belongs in the list with its reason."""
    if path.startswith("Sources/") and path.endswith(".swift"):
        literals = swift_literals(text)
    elif path.startswith(("server/trout_server/", "server/tako_brain/")) and path.endswith(".py"):
        literals = [[span] for span in python_strings(text)]
    else:
        return []
    found = []
    for pieces in literals:
        if not any(" " in text[a:b] for a, b in pieces):
            continue
        for start, end in pieces:
            for match in re.finditer(r"(?<![\w#/.$-])(?:[Aa]gent|[Gg]roup)s?\b(?![/(=]|\.\w)", text[start:end]):
                line = text[text.rfind("\n", 0, start + match.start()) + 1:start + match.start()]
                if not line.lstrip().startswith("#") and outside([m.span() for m in NOT_OURS.finditer(text[start:end])], *match.span()):
                    found.append(start + match.start())
    return found


def left() -> list[str]:
    keep, found = rules(), []
    for path in files():
        if moved(path, keep) != path:
            found.append(f"{path}: the file's own name")
        text = read(path)
        if text is None:
            continue
        stay = kept(path, text, keep)
        for match in OLD.finditer(text):
            if outside(stay, *match.span()) and not RESUMING.match(text, match.start()) and match[0] != "SumI":
                line = text.count("\n", 0, match.start()) + 1
                begin = text.rfind("\n", 0, match.start()) + 1
                found.append(f"{path}:{line}: {text[begin:].splitlines()[0].strip()[:150]}")
        for at in old_words(path, text):
            if outside(stay, at, at + 1):
                begin = max(text.rfind("\n", 0, at) + 1, at - 60)
                found.append(f"{path}:{text.count(chr(10), 0, at) + 1}: still says agent or group: {text[begin:at + 45].splitlines()[0].strip()}")
        for match in WRONG.finditer(text):
            found.append(f"{path}:{text.count(chr(10), 0, match.start()) + 1}: \"{match[0]}\" has the wrong article")
    return list(dict.fromkeys(found))


ELSEWHERE = ROOT / "scripts/names-elsewhere.txt"


def elsewhere() -> list[str]:
    """Names that boxes, hosts and servers hold already. They are written out in a file no rename touches, because
    tests are renamed together with the code and then agree with a wrong name."""
    found, both = [], set()
    for number, line in enumerate(ELSEWHERE.read_text().splitlines(), 1):
        if not line or line.startswith("#"):
            continue
        name, where = line.split("  ::  ")[:2]
        if where == "both":
            both.add(name)
            continue
        target = next((ROOT / form for form in (where, moved(where, rules())) if (ROOT / form).is_file()), None)
        if target is None or name not in target.read_text():
            found.append(f"{ELSEWHERE.name}:{number}: {name} is held elsewhere, but {where} doesn't say it any more")
    # The same name in its old and its new form: one side was renamed and the other wasn't.
    old, new = {}, {}
    for path in files():
        text = read(path) if path.startswith(("Sources/", "server/", "scripts/")) and not path.endswith(".md") else None
        if text is None or Path(path).name in ("LegacyNames.swift", "OutsideNames.swift", "legacy_names.py", "legacy-names.sh"):
            continue
        marks = marked(text)
        for match in re.finditer(r"(?<![A-Za-z])(tako|sandtrout|TAKO|SANDTROUT)([-_./][A-Za-z][\w-]*)", text):
            line = text[text.rfind("\n", 0, match.start()) + 1:match.start()].lstrip()
            if not line.startswith(("//", "#")) and outside(marks, *match.span()):
                side = old if match[1].lower() == "tako" else new
                side.setdefault(match[2].rstrip("-_"), f"{path}:{text.count(chr(10), 0, match.start()) + 1}")
    for stem in sorted((old.keys() & new.keys()) - both):
        found.append(f"tako{stem} in {old[stem]}, but sandtrout{stem} in {new[stem]}")
    return found


def idle_rules() -> list[str]:
    """Rules that match nothing any more: they would hide a mistake one day."""
    texts = {path: text for path in files() if (text := read(path)) is not None}
    return [line for expression, globs, line in rules() if not globs[0].startswith("?")
            and not any(is_for(globs, path) and expression.search(text) for path, text in texts.items())]


def main() -> int:
    if sys.argv[1:] == ["--check"]:
        found, idle = left() + elsewhere(), idle_rules()
        print("\n".join(found + [f"rebrand-keep.txt, matches nothing: {line}" for line in idle]))
        print(f"{len(found)} old names left, {len(idle)} idle rules" if found or idle else "names: ok")
        return 1 if found or idle else 0
    if sys.argv[1:] == ["--words"]:
        keep = rules()
        for path in files():
            text = read(path)
            for start, end, new in changes(path, text, keep) if text else []:
                if re.search(r"maker|ring|trout$", new, re.IGNORECASE) and not re.search(r"Sandtrout|sandtrout", new):
                    begin, stop = text.rfind("\n", 0, start) + 1, text.find("\n", end)
                    print(f"{path}:{text.count(chr(10), 0, start) + 1}\t{new}\t{text[begin:stop].strip()[:200]}")
        return 0
    if sys.argv[1:]:
        raise SystemExit(__doc__)
    rename()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
