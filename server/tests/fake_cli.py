"""A stand-in for Claude Code: the same prompt box, bracketed paste, hooks and session arguments, no model.

It writes every prompt it is really given to $FAKE_LOG, which is what the tests compare with what the
brain believes. What it does with a prompt depends on its first word.
"""

import json
import os
import select
import subprocess
import sys
import termios
import time
import tty


def argument(name):
    return sys.argv[sys.argv.index(name) + 1] if name in sys.argv else None


SETTINGS = json.load(open(argument("--settings")))
SESSION = argument("--session-id") or argument("--resume")
LABEL = os.environ["TAKO_BRAIN_LABEL"]
LOG = os.path.join(os.environ["FAKE_LOG"], LABEL + ".jsonl")
SIDE = SETTINGS["hooks"]["Stop"][0]["hooks"][0]["command"].rsplit(" hook ", 1)[0]
RULE = "─" * 60


def record(**fields):
    with open(LOG, "a") as file:
        file.write(json.dumps({"at": time.time(), **fields}) + "\n")


def fire(event, **fields):
    command = SETTINGS["hooks"][event][0]["hooks"][0]["command"]
    payload = json.dumps({"hook_event_name": event, "session_id": SESSION, **fields})
    return subprocess.run(["sh", "-c", command], input=payload, capture_output=True, text=True).stdout


def trust_question():
    """As Claude Code: before anything else, with No chosen."""
    if os.path.basename(os.getcwd()) not in ("organizer", "stranger") or os.path.exists(os.path.join(os.environ["FAKE_LOG"], "trusted")):
        return
    chosen, what = 0, "folder" if os.path.basename(os.getcwd()) == "organizer" else "repository"
    while True:
        rows = "\r\n".join(f" {'❯' if n == chosen else ' '} {words}" for n, words in enumerate(("No, exit", f"Yes, I trust this {what}")))
        sys.stdout.write(f"\x1b[2J\x1b[H{RULE}\r\n Trust this {what}?\r\n {os.getcwd()}\r\n Files here can run code without asking. Learn more\r\n{rows}\r\n enter to confirm · esc to cancel")
        sys.stdout.flush()
        key = os.read(0, 64)
        record(trust_key=key.decode(errors="ignore"), chosen=chosen)
        if key in (b"\x1b[B", b"\x1bOB", b"\x1b[A", b"\x1bOA"):
            chosen = 1 - chosen
        elif key == b"\r":
            if chosen == 0:
                sys.exit(1)
            return open(os.path.join(os.environ["FAKE_LOG"], "trusted"), "w").close()


class Screen:
    def __init__(self):
        self.asks_trust = LABEL.startswith("trust")
        self.wake_at, self.above = None, ""
        self.text, self.status, self.menu, self.pasting, self.pending = "", "", None, False, b""

    def draw(self):
        out = ["\x1b[2J\x1b[H", f"fake claude · {self.status}\r\n"]
        if self.menu:
            out += [f"{RULE}\r\nDo you want to proceed?\r\n ❯ 1. Yes\r\n   2. No\r\n"]
        else:
            body = self.text.replace("\n", "\r\n  ") or "\x1b[2mTry \"fix the tests\"\x1b[0m"
            if self.text.count("\n") > 8 or len(self.text) > 800:
                body = f"[Pasted text #1 +{self.text.count(chr(10))} lines]" if "\n" in self.text else "[Pasted text #1]"
            out += [f"{self.above}\r\n{RULE}\r\n❯\u00a0{body}\r\n{RULE}\r\n  ? for shortcuts{' · esc to interrupt' if self.status == 'working' else ''}"]
        sys.stdout.write("".join(out))
        sys.stdout.flush()

    def keys(self, seconds):
        """What was submitted within `seconds`, or None."""
        until = time.time() + seconds
        while (left := until - time.time()) > 0:
            if not select.select([0], [], [], left)[0]:
                return None
            self.pending += os.read(0, 65536)
            done = self.take()
            self.draw()
            if done is not None:
                return done
        return None

    def take(self):
        data, self.pending = self.pending.decode(errors="ignore"), b""
        while data:
            if data.startswith("\x1b[200~"):
                self.pasting, data = True, data[6:]
            elif data.startswith("\x1b[201~"):
                self.pasting, data = False, data[6:]
            elif self.menu:
                self.menu, data = None, ""
                return "menu"
            elif data[0] == "\r" and not self.pasting:
                if self.asks_trust:  # as Codex: the question comes after the prompt, and what was typed waits behind it
                    self.asks_trust, self.menu = False, True
                    return None
                text, self.text = self.text, ""
                self.pending = data[1:].encode()
                if text:
                    return text
                data = data[1:]
            elif data[0] == "\x15":
                self.text, data = "", data[1:]
            elif data[0] == "\x7f":
                self.text, data = self.text[:-1], data[1:]
            elif data[0] == "\x1b":
                data = data[3:]
            else:
                self.text += "\n" if data[0] == "\r" else data[0]
                data = data[1:]
        return None


def tool(name, /, **arguments):
    done = subprocess.run(["sh", "-c", f"{SIDE} tool {name} \"$0\"", json.dumps(arguments)], capture_output=True, text=True)
    record(tool=name, said=done.stdout.strip(), ok=done.returncode == 0)
    return done.stdout.strip()


def turn(screen, prompt):
    record(prompt=prompt)
    if prompt.startswith("compact "):  # as Claude's /compact: no hook tells of it
        screen.above = "✻ Compacting conversation… (1s)"
        screen.status = "working"
        screen.draw()
        time.sleep(float(prompt.split()[1]))
        screen.above = screen.status = ""
        return None
    fire("UserPromptSubmit", prompt=prompt)
    screen.status = "working"
    screen.draw()
    words = prompt.split(": ", 1)[-1].split(") ", 1)[-1 if "(plan task " in prompt else 0].split() if prompt.startswith("Message from") else prompt.split()
    reply = f"done with {' '.join(words)[:80]}"
    if words[0] in ("work", "command"):
        if words[0] == "command":
            fire("PreToolUse", tool_name="Bash", tool_use_id="long", tool_input={"command": "make all"})
        for _ in range(int(float(words[1]) * 5)):
            if added := screen.keys(0.2):  # as Claude: words given in the middle of a turn are read in that turn
                record(prompt=added)
                fire("UserPromptSubmit", prompt=added)
                reply = f"done with {added.split(': ', 1)[-1] if added.startswith('Message from') else added}"
    elif words[0] == "tools":
        for number in range(int(words[1])):
            fire("PreToolUse", tool_name="Bash", tool_use_id=f"t{number}", tool_input={"command": f"step {number}"})
            fire("PostToolUse", tool_name="Bash", tool_use_id=f"t{number}", tool_input={"command": f"step {number}"})
    elif words[0] == "approve":
        call = {"tool_name": "Bash", "tool_use_id": "u1", "tool_input": {"command": " ".join(words[1:])}}
        fire("PreToolUse", **call)
        reply = "decision " + (fire("PermissionRequest", **call).strip() or "none")
        record(decision=reply)
    elif words[0] == "call":
        reply = tool(words[1], **json.loads(prompt.split(words[1], 1)[1]))
    elif words[0] == "dialog":
        screen.menu = True
        screen.draw()
        while screen.keys(1) != "menu":
            pass
        screen.keys(float(words[1]) if len(words) > 1 else 0)  # goes on; what arrives now is lost, as the test wants
    elif words[0] == "huge":
        call = {"tool_name": "Bash", "tool_use_id": "u2", "tool_input": {"command": "echo " + "x" * 150_000 + "; rm -rf build"}}
        record(decision=fire("PermissionRequest", **call).strip() or "none")
    elif words[0] == "say":  # its closing words, given to it
        reply = " ".join(words[1:]).split(" When this task")[0].replace(" // ", "\n")
    elif words[0] == "fail":
        screen.status = ""
        return fire("StopFailure", error=" ".join(words[1:]).split(" When this task")[0])
    elif words[0] == "serve":  # a dev server that outlives the turn and its parent
        code = "import socket,sys,time; s=socket.create_server(('127.0.0.1',0)); print(s.getsockname()[1],flush=True); time.sleep(60)"
        server = subprocess.Popen([sys.executable, "-c", code, f"tako-test-server-{os.environ['TAKO_BRAIN_AGENT']}"], stdout=subprocess.PIPE, text=True, start_new_session=True)
        record(port=int(server.stdout.readline()))
    elif words[0] == "background":  # as Claude: the turn ends, a command goes on, and its end wakes Claude for another turn
        running = [{"id": "bg1", "type": "shell", "status": "running", "description": "the long tests", "command": "sleep"}]
        reply = " ".join(words[2:]) or "started the long tests"
        fire("Stop", last_assistant_message=reply, background_tasks=running)
        screen.status = ""
        screen.wake_at = time.time() + float(words[1])
        return None
    elif words[0] == "unheard":  # its end is never reported, as when a hook is lost
        screen.keys(float(words[1]))
        screen.status = ""
        return None
    elif words[0] == "killed":  # as by the kernel when memory runs out
        os.kill(os.getpid(), 9)
    elif words[0] == "die":
        print("\r\nfatal: out of luck\r\n\r\n")
        sys.exit(3)
    fire("Stop", last_assistant_message=reply)
    screen.status = ""


def main():
    before = termios.tcgetattr(0)
    tty.setraw(0)
    sys.stdout.write("\x1b[?2004h")
    trust_question()
    screen = Screen()
    record(started=True, resumed="--resume" in sys.argv, leaked=[n for n in os.environ if n.startswith(("HT_", "CLAUDE"))])
    if not screen.asks_trust:
        fire("SessionStart")
    screen.draw()
    try:
        while True:
            prompt = screen.keys(1 if screen.wake_at is None else 0.2)
            if not prompt and screen.wake_at and time.time() > screen.wake_at:
                screen.wake_at, prompt = None, "<task-notification><task-id>bg1</task-id></task-notification>"
            if prompt and prompt != "menu":
                turn(screen, prompt)
                screen.draw()
    finally:
        termios.tcsetattr(0, termios.TCSADRAIN, before)


main()
