"""A stand-in for agy 1.6.6: its prompt, its permission question as really seen on its screen, and the brain's plugin."""

import json
import os
import select
import subprocess
import sys
import termios
import time
import tty

PLUGIN = os.path.join(sys.argv[sys.argv.index("--add-dir") + 1], ".agents/plugins/tako-brain")  # rebrand:keep: its name stays
SETTINGS = json.loads(sys.argv[sys.argv.index("--settings") + 1])
HOOKS = json.load(open(os.path.join(PLUGIN, "hooks.json")))["tako-brain"]  # rebrand:keep: its name stays
LOG = os.path.join(os.environ["FAKE_LOG"], os.environ["TAKO_BRAIN_LABEL"] + ".jsonl")
RULE = "─" * 60


def record(**fields):
    with open(LOG, "a") as file:
        file.write(json.dumps({"at": time.time(), **fields}) + "\n")


def fire(event, **fields):
    entry = HOOKS[event][0]
    command = (entry["hooks"][0] if "hooks" in entry else entry)["command"]
    payload = json.dumps({"hookEventName": event, "conversationId": "c1", "rootConversationId": "c1", **fields})
    subprocess.run(["sh", "-c", command], input=payload, capture_output=True, text=True)


def draw(text):
    sys.stdout.write("\x1b[2J\x1b[H" + text.replace("\n", "\r\n"))
    sys.stdout.flush()


def draw_prompt(typed=""):
    shown = typed.replace("\n", "\n  ")
    draw(f"fake agy\n{RULE}\n> {shown}\n{RULE}\n? for shortcuts")


LOADED = []


def tools_panel(typed):
    """As really seen: below the prompt, which stays. Only here, or with the first turn, does agy start its MCP servers."""
    draw(f"fake agy\n{RULE}\n>\n{RULE}\nMCP Servers\n\nPlugins\n>  ✗ browser  error\n   … tako-brain_tako-brain  initializing...\n\nKeyboard: ↑/↓ Navigate  enter Actions  esc Exit")  # rebrand:keep: its name stays
    time.sleep(1)
    LOADED.append(True)
    draw(f"fake agy\n{RULE}\n>\n{RULE}\nMCP Servers\n\nPlugins\n>  ✗ browser  error\n   ✓ tako-brain_tako-brain  Tools: list_agents\n\nKeyboard: ↑/↓ Navigate  enter Actions  esc Exit")  # rebrand:keep: its name stays
    record(panel=True)
    while (key := os.read(0, 1)) != b"\x1b":
        record(typed_into_panel=key.decode())


def ask(command):
    """The key that was pressed on the question."""
    shown = command.replace(";;", "\n   ")
    draw(f"● Ran\n\nCommand\n{RULE}\n\nRequesting permission for:\n   {shown}\n\nRun this command?\n> 1. Yes, run command\n"
         "  2. Yes, and always allow in this conversation for commands that start with 'x'\n"
         "  3. Yes, and always allow for commands that start with 'x' (Persist to settings.json)\n  4. No, cancel\n\n"
         "  ↑/↓ Navigate · tab Amend · ctrl+g edit/expand command\n\nesc to cancel")
    while (key := os.read(0, 1).decode()) not in "1234":
        pass
    return key


def call(name, arguments):
    if not LOADED:
        return record(tool=name, said="no such tool in this session", allowed=[])
    server = json.load(open(os.path.join(PLUGIN, "mcp_config.json")))["mcpServers"]["tako-brain"]  # rebrand:keep: its name stays
    asked = [{"id": 1, "method": "initialize", "params": {"protocolVersion": "2025-06-18"}}, {"id": 2, "method": "tools/call", "params": {"name": name, "arguments": arguments}}]
    lines = "".join(json.dumps({"jsonrpc": "2.0", **line}) + "\n" for line in asked)
    done = subprocess.run([server["command"], *server["args"]], input=lines, capture_output=True, text=True).stdout
    record(tool=name, said=json.loads(done.splitlines()[-1])["result"]["content"][0]["text"], allowed=SETTINGS["permissions"]["allow"])


def turn(prompt):
    record(prompt=prompt)
    fire("PreInvocation", lastUserInput=prompt)
    draw("working\nesc to cancel")
    word, _, rest = prompt.split(": ", 1)[-1].partition(" ")
    if word == "run":
        for command in rest.split(" && "):
            tool = {"id": "t1", "name": "run_command", "args": {"CommandLine": command}}
            fire("PreToolUse", toolCall=tool)
            key = ask(command)
            record(command=command, key=key)
            if key == "4":
                return draw_prompt()  # really so: a no ends the turn without a hook
            draw("working\nesc to cancel")
            fire("PostToolUse", toolCall=tool)
    elif word == "call":
        name, _, arguments = rest.partition(" ")
        call(name, json.loads(arguments))
    LOADED.append(True)
    fire("Stop", terminationReason="DONE", transcriptPath=None)
    return draw_prompt()


def main():
    before, typed, pasting = termios.tcgetattr(0), "", False
    tty.setraw(0)
    sys.stdout.write("\x1b[?2004h")
    fire("SessionStart")
    draw_prompt()
    try:
        while True:
            while not select.select([0], [], [], 0.7)[0]:
                draw_prompt(typed)  # it redraws also when it rests
            data = os.read(0, 65536).decode(errors="ignore")
            if not data:
                break
            while data:
                if data.startswith(("\x1b[200~", "\x1b[201~")):
                    pasting, data = data.startswith("\x1b[200~"), data[6:]
                elif data[0] == "\r" and not pasting:
                    prompt, typed, data = typed, "", data[1:]
                    if prompt == "/mcp":
                        tools_panel(typed)
                    elif prompt:
                        turn(prompt)
                else:
                    typed, data = "" if data[0] == "\x15" else typed + data[0].replace("\r", "\n"), data[1:]
            draw_prompt(typed)
    finally:
        termios.tcsetattr(0, termios.TCSADRAIN, before)


main()
