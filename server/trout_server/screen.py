"""Reading an agent's terminal: is its prompt there, whose text is in it, is a dialog open?

Claude Code, Codex and agy all draw their prompt between two ruled lines and dim what they put in
it themselves (hints, suggestions). So text in the box that isn't dim was typed or pasted.
Checked on Claude Code 2.1.358, codex-cli 0.180.0 and agy 1.6.5.
"""

import hashlib
import re
from dataclasses import dataclass

from . import legacy_names

MARKERS = {"claude": "❯", "codex": "›", "agy": ">"}
_SGR = re.compile(r"\x1b\[([0-9;:]*)m")
_OTHER_ESCAPES = re.compile(r"\x1b(?:\][^\x07\x1b]*(?:\x07|\x1b\\)|\[[0-9;:?]*[A-Za-z]|[()][A-Z0-9])")
_RULE = re.compile(r"^\s*[─━]{10,}")
# Claude, when a long draft doesn't fit: only its end is drawn, under this edge and without the marker.
_CUT_RULE = re.compile(r"^\s*[─━]+ ↑ (\d+) more [─━]{10,}")
_NUMBERED_CHOICE = re.compile(r"^\s*[❯›>]\s*\d{1,2}\.\s", re.MULTILINE)
_DIALOG_FOOTER = re.compile(r"enter to (?:confirm|select)|enter (?:continue|select|confirm)|press enter to continue|esc to cancel", re.IGNORECASE)
# "esc to cancel" is missing here: agy also shows it below a normal prompt while it works.
_CHOICE_BELOW = re.compile(_NUMBERED_CHOICE.pattern + r"|enter to (?:confirm|select)|press enter to continue", re.IGNORECASE | re.MULTILINE)
# agy opens /mcp, /config and the like below its prompt, which stays drawn. Keys go to the panel.
_PANEL_BELOW = re.compile(r"^\s*Keyboard: .*Navigate.*esc", re.MULTILINE)
_TOOLS_PANEL = re.compile(r"^MCP Servers$", re.MULTILINE)
_TOOLS_SETTLED = re.compile(rf"^\s*>?\s*[✓✗?-] +{legacy_names.AGY_PLUGIN}_{legacy_names.AGY_PLUGIN}\b", re.MULTILINE)
# While commands run, agy lists them below its prompt, with a ruled line of its own.
_RUNNING_COMMAND = re.compile(r"^\s*\S \[\d\d:\d\d:\d\d\] ")
_BUSY = re.compile(r"esc to (?:interrupt|cancel)", re.IGNORECASE)
_ABOUT = (("trust", re.compile(r"do you trust|trust (?:this|the) (?:folder|files|workspace|director|repositor)|quick safety check", re.IGNORECASE)),
          ("sign_in", re.compile(r"sign in with|select login method|log in with|login method", re.IGNORECASE)))
# Claude and Codex, on a line of its own above the prompt. No hook tells of it.
_COMPACTING = re.compile(r"^\s*\S Compacting (?:conversation|context)\b", re.MULTILINE)
_TRUST_CHOICE = re.compile(r"^(?:❯\s*)?(?:\d\.\s*)?(?:Yes, I trust this (?:folder|repository)|No, exit)$")
_STAND_IN = re.compile(r"^\[Pasted (?:text #\d+(?: \+(?P<lines>\d+) lines?)?|Content (?P<chars>\d+) chars)\]$")


@dataclass(frozen=True)
class Look:
    """One look at an agent's screen."""
    prompt: str | None  # what somebody put in the prompt; None when no prompt is drawn
    dialog: bool
    busy: bool
    scrolled: bool  # a person is reading back in tmux's copy mode: keys would go there
    about: str | None = None  # what an open dialog wants, where that is known: "trust" or "sign_in"
    is_compacting: bool = False
    rows_above: int = 0  # lines of a long draft that don't fit: `prompt` is then only its end
    width: int = 0

    @property
    def is_free(self) -> bool:
        return self.prompt == "" and not self.dialog and not self.scrolled


def _typed_and_plain(line: str) -> tuple[str, str]:
    """The line without dimmed text, and the whole line."""
    line = _OTHER_ESCAPES.sub(lambda m: m.group() if _SGR.fullmatch(m.group()) else "", line)
    typed, plain, dim, at = [], [], False, 0
    for match in [*_SGR.finditer(line), None]:
        text = line[at:match.start() if match else len(line)]
        plain.append(text)
        typed.append(re.sub(r"[^\n]", " ", text) if dim else text)
        if match:
            dim, at = _dim_after(match.group(1), dim), match.end()
    return "".join(typed), "".join(plain)


def _dim_after(codes: str, dim: bool) -> bool:
    parts = codes.split(";") if codes else ["0"]
    index = 0
    while index < len(parts):
        code = parts[index]
        if code in ("38", "48"):  # a colour: its numbers are not attributes
            index += 5 if parts[index + 1:index + 2] == ["2"] else 3
            continue
        if code == "2":
            dim = True
        elif code in ("", "0", "22"):
            dim = False
        index += 1
    return dim


def read(captured: str, kind: str, scrolled: bool = False) -> Look:
    # The dim state runs on across lines, as tmux writes it.
    typed_all, plain_all = _typed_and_plain(captured)
    typed, plain = typed_all.split("\n"), plain_all.split("\n")
    text = "\n".join(plain)
    prompt, above = _prompt(typed, plain, MARKERS[kind])
    if kind == "agy" and _PANEL_BELOW.search(text):
        return Look(None, True, False, scrolled)
    dialog = prompt is None and bool(_NUMBERED_CHOICE.search(text) or _DIALOG_FOOTER.search(text))
    about = next((what for what, words in _ABOUT if words.search(text)), None) if dialog else None
    compacting = prompt is not None and bool(_COMPACTING.search("\n".join([line for line in plain if line.strip()][-15:])))
    return Look(prompt, dialog, compacting or bool(_BUSY.search(text)), scrolled, about, compacting, above, max(map(len, plain)))


def _prompt(typed: list[str], plain: list[str], marker: str) -> tuple[str | None, int]:
    """The draft, and how many of its lines are hidden above it."""
    rules = [i for i, line in enumerate(plain) if _RULE.match(line) or _CUT_RULE.match(line)]
    while len(rules) > 2 and (below := [line for line in plain[rules[-2] + 1:rules[-1]] if line.strip()]) and all(_RUNNING_COMMAND.match(line) for line in below):
        rules.pop()
    if len(rules) < 2:
        return None, 0
    top, bottom = rules[-2], rules[-1]
    cut = _CUT_RULE.match(plain[top])
    if bottom - top < 2 or not (cut or plain[top + 1].lstrip().startswith(marker)):
        return None, 0
    # agy rules off sent messages and its dialogs too: with choices below, this box is an old message.
    if _CHOICE_BELOW.search("\n".join(plain[bottom + 1:])):
        return None, 0
    first = typed[top + 1] if cut else typed[top + 1].replace(marker, " ", 1)
    draft = "\n".join([first, *typed[top + 2:bottom]]).replace("\u00a0", " ").strip()
    return draft, int(cut.group(1)) if cut else 0


def tools_panel(captured: str) -> str | None:
    """agy's list of MCP servers: "settled" once Sandtrout's is there or has failed, "open" before, None when it isn't shown."""
    text = _typed_and_plain(captured)[1]
    text = "\n".join(line.rstrip() for line in text.split("\n"))
    if not _TOOLS_PANEL.search(text) or not _PANEL_BELOW.search(text):
        return None
    return "settled" if _TOOLS_SETTLED.search(text) else "open"


def key_towards_trust(captured: str) -> str | None:
    """The next key towards yes in Claude's question whether it can trust a folder. None when its choices can't be
    read for certain."""
    lines = [line.strip() for line in _typed_and_plain(captured)[1].split("\n")]
    choices = [line for line in lines if _TRUST_CHOICE.match(line)]
    yes = [i for i, line in enumerate(choices) if "Yes, I trust" in line]
    chosen = [i for i, line in enumerate(choices) if line.startswith(MARKERS["claude"])]
    if len(choices) != 2 or len(yes) != 1 or len(chosen) != 1:
        return None
    return "Enter" if yes == chosen else "Down" if yes > chosen else "Up"


def squash(text: str) -> str:
    """Letters only, without the spaces and line breaks a terminal adds when it wraps."""
    return re.sub(r"\s+", "", text)


def holds(prompt: str | None, text: str) -> bool:
    """Whether the prompt holds `text`, all of it and nothing else."""
    if not prompt:
        return False
    stand_in = _STAND_IN.match(prompt)
    if stand_in is None:
        return squash(prompt) == squash(text)
    if stand_in["chars"] is not None:
        return int(stand_in["chars"]) == len(text)
    if stand_in["lines"] is None and len(text) < 200:
        return False  # short lines are shown as they are, so this is another paste
    breaks = text.count("\n")
    # Claude counts line breaks, agy counts lines.
    return int(stand_in["lines"] or 0) in (breaks, breaks + 1)


def shows(look: Look, text: str) -> bool:
    """Whether the prompt on this screen holds `text`. Of a long draft only the end can be read: then that
    end must match, and the hidden lines must be about as many as the rest of the text needs."""
    if not look.rows_above:
        return holds(look.prompt, text)
    end, whole = squash(look.prompt or ""), squash(text)
    if not end or not whole.endswith(end):
        return False
    hidden = len(whole) - len(end)
    fewest, most = hidden // max(look.width, 1), hidden // max(look.width // 2, 1) + text.count("\n") + 1
    return fewest <= look.rows_above <= most


@dataclass(frozen=True)
class Question:
    """agy's own permission question, and the keys that answer it."""
    text: str
    allow: str
    deny: str
    is_cut: bool


_ASKS = "Requesting permission for:"
_OPTION = re.compile(r"^\s*[>❯]?\s*(\d)\.\s+(.*)$")
_MOST_LINES = 25


def question(captured: str) -> Question | None:
    """None unless all of it is there: the request, a plain yes, and a no, as the last things on the screen."""
    lines = [line.rstrip() for line in _typed_and_plain(captured)[1].split("\n")]
    start = max((i for i, line in enumerate(lines) if line.strip() == _ASKS), default=None)
    if start is None:
        return None
    # The command may itself hold numbered lines, so the options are looked for from the end.
    last = max((i for i, line in enumerate(lines) if _OPTION.match(line)), default=start)
    first = last
    while first > start + 1 and (not _OPTION.match(lines[first]) or _OPTION.match(lines[first])[1] != "1"):  # type: ignore[index]
        first -= 1
    options = [found.groups() for line in lines[first:last + 1] if (found := _OPTION.match(line))]
    allow = [key for key, text in options if text.startswith("Yes") and "always" not in text]
    deny = [key for key, text in options if text.startswith("No")]
    body = [line.strip() for line in lines[start + 1:first] if line.strip()]
    if len(allow) != 1 or len(deny) != 1 or len(body) < 2 or [k for k, _ in options] != [str(n + 1) for n in range(len(options))]:
        return None
    # A command that prints this very heading could hide what stands before it.
    is_cut = sum(_ASKS in line for line in lines) > 1 or len(body) > _MOST_LINES or any(line.endswith(("…", "...")) for line in body)
    return Question("\n".join(body[:-1]), allow[0], deny[0], is_cut)


@dataclass(frozen=True)
class Menu:
    """A question with numbered choices, of which a number picks one."""
    text: str
    options: tuple[tuple[int, str, str], ...]  # number, words, and the smaller lines below them

    @property
    def id(self) -> str:
        """The same for the same question, wherever its marker stands."""
        return hashlib.sha256(repr((self.text, self.options)).encode()).hexdigest()[:16]


_CHOICE = re.compile(r"^\s*([❯›]\s*)?(\d)\.\s+(\S.*)$")
_TICK_BOX = re.compile(r"^\[.?\]")
_FREE_WORDS = re.compile(r"^Type something", re.IGNORECASE)
_TABS = re.compile(r"^Ask\s{2,}")


def menu(captured: str) -> Menu | None:
    """The question at the end of Claude's or Codex's screen. None when it isn't read for certain, or when a number
    alone doesn't answer it: boxes to tick, or words to type."""
    lines = [line.strip() for line in _typed_and_plain(captured)[1].split("\n")]
    rule = max((i for i, line in enumerate(lines) if _RULE.match(line)), default=None)
    if rule is None:
        return None
    below = lines[rule + 1:]
    found = [(i, match) for i, line in enumerate(below) if (match := _CHOICE.match(line))]
    # The question may hold a numbered list of its own, so the choices are looked for from the end.
    first = max((n for n, (_, match) in enumerate(found) if match[2] == "1"), default=None)
    if first is None:
        return None
    choices = found[first:]
    footer = next((i for i, line in enumerate(below) if i > choices[-1][0] and re.search(r"esc to cancel|to navigate", line, re.IGNORECASE)), len(below))
    if [m[2] for _, m in choices] != [str(n + 1) for n in range(len(choices))] or sum(bool(m[1]) for _, m in choices) != 1:
        return None
    if any(_TICK_BOX.match(m[3]) for _, m in choices):
        return None
    ends = [i for i, _ in choices[1:]] + [footer]
    options = tuple((int(m[2]), m[3], " ".join(line for line in below[i + 1:end] if line)) for (i, m), end in zip(choices, ends) if not _FREE_WORDS.match(m[3]))
    text = [line for line in below[:choices[0][0]] if line and not _TABS.match(line)]
    return Menu("\n".join(text), options) if options and 0 < len(text) <= _MOST_LINES else None


def clean(text: str) -> str:
    """Text safe to paste: no escape could end the paste early and turn the rest into keys."""
    text = text.replace("\r\n", "\n").replace("\r", "\n").replace("\t", "    ")
    # A long drawn line would look like the edge of the prompt box, and the text would never be seen in it.
    text = re.sub(r"[─━]{10,}", "---", text)
    return "".join(c for c in text if c == "\n" or (c.isprintable() or ord(c) > 0x9f)).strip()
