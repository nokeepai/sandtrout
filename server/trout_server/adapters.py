"""How each CLI is started so that it reports to the brain. Everything is passed on the command
line or in files of the brain's own: no global setting of Claude, Codex or agy is changed."""

import hashlib
import json
import shlex
import sys
from pathlib import Path
from typing import Any

from . import agentside, legacy_names, names

Record = dict[str, Any]

AGENT_SIDE = Path(__file__).with_name("agentside.py")
BROWSER_SIDE = Path(__file__).with_name("browserside.py")
_CLAUDE_EVENTS = ("SessionStart", "UserPromptSubmit", "PreToolUse", "PostToolUse", "PostToolUseFailure",
                  "Notification", "Stop", "StopFailure", "SessionEnd", "SubagentStart", "SubagentStop", "TaskCreated", "TaskCompleted")
_CODEX_EVENTS = (("SessionStart", "session_start", 10), ("UserPromptSubmit", "user_prompt_submit", 10),
                 ("PreToolUse", "pre_tool_use", 10), ("PostToolUse", "post_tool_use", 10),
                 ("PermissionRequest", "permission_request", 600), ("Stop", "stop", 10), ("Interrupt", "interrupt", 3))
_AGENT_VARIABLES = ("TAKO_BRAIN_AGENT", "TAKO_BRAIN_TOKEN", "TAKO_BRAIN_HOME", "TAKO_BRAIN_ORGANIZER", "TAKO_BRAIN_ACTIONS")


def agent_command(*args: str) -> str:
    # -I and -S: nothing in the agent's folder or environment can change what this program loads.
    return shlex.join([sys.executable, "-I", "-S", str(AGENT_SIDE), *args])


def _claude_files(agent: Record, folder: Path, has_actions: bool, looks: list[str]) -> tuple[Path, Path]:
    def hook(command: str, timeout: int) -> Record:
        return {"type": "command", "command": command, "timeout": timeout}
    hooks: Record = {event: [{"hooks": [hook(agent_command("hook", "claude"), 10)]}] for event in _CLAUDE_EVENTS}
    hooks["PermissionRequest"] = [{"matcher": "*", "hooks": [hook(agent_command("permission", "claude"), 600)]}]
    # None of these gives an agent more than the owner allowed: the brain checks the group and its limit itself.
    allow = [f"mcp__{names.TOOLS}__{tool['name']}" for tool in agentside.tools(bool(agent.get("organizer")), has_actions)]
    allow += [f"mcp__browser__{name}" for name in looks]
    server = {"type": "stdio", "command": sys.executable, "args": ["-I", "-S", str(AGENT_SIDE), "mcp"]}
    browser = {"type": "stdio", "command": sys.executable, "args": ["-I", "-S", str(BROWSER_SIDE)], "timeout": 240_000}
    settings, servers = folder / "claude-settings.json", folder / "claude-mcp.json"
    # It tells the brain what was used, and then prints the user's own line.
    line = {"type": "command", "command": agent_command("statusline"), "padding": 0}
    settings.write_text(json.dumps({"hooks": hooks, "permissions": {"allow": allow}, "statusLine": line}, indent=1))
    servers.write_text(json.dumps({"mcpServers": {names.TOOLS: server, "browser": browser}}, indent=1))
    return settings, servers


def _claude(agent: Record, folder: Path, has_actions: bool, looks: list[str]) -> list[str]:
    settings, servers = _claude_files(agent, folder, has_actions, looks)
    talk = ["--resume" if agent["can_resume"] else "--session-id", agent["conversation"]]
    options = ["--name", agent["label"], "--settings", str(settings), f"--mcp-config={servers}", "--no-chrome"]
    if agent.get("model"):
        options += ["--model", agent["model"]]
    if agent.get("effort"):
        options += ["--effort", agent["effort"]]
    if agent.get("mode"):
        options += ["--permission-mode", agent["mode"]]
    return ["claude", *talk, *options, *agent["args"]]


def _toml(value: str) -> str:
    return json.dumps(value, ensure_ascii=True)


def codex_hook_hash(event: str, command: str, timeout: int) -> str:
    """Codex runs a hook only when its exact definition is trusted; the brain vouches for its own."""
    definition = {"event_name": event, "hooks": [{"async": False, "command": command, "timeout": timeout, "type": "command"}]}
    return "sha256:" + hashlib.sha256(json.dumps(definition, sort_keys=True, separators=(",", ":"), ensure_ascii=False).encode()).hexdigest()


def _codex_browser(looks: list[str]) -> list[str]:
    return [f"mcp_servers.browser.command={_toml(sys.executable)}", f"mcp_servers.browser.args={json.dumps(['-I', '-S', str(BROWSER_SIDE)])}",
            "mcp_servers.browser.tool_timeout_sec=240", f"mcp_servers.browser.env_vars={json.dumps(list(_AGENT_VARIABLES))}",
            *(f'mcp_servers.browser.tools.{name}.approval_mode="approve"' for name in looks)]


def _codex(agent: Record, folder: Path, has_actions: bool, looks: list[str]) -> list[str]:
    settings: list[str] = []
    trust: list[str] = []
    for event, key, timeout in _CODEX_EVENTS:
        command = agent_command("permission" if event == "PermissionRequest" else "hook", "codex")
        settings.append(f"hooks.{event}=[{{hooks=[{{type=\"command\",command={_toml(command)},timeout={timeout}}}]}}]")
        trust.append(f"{_toml(f'/<session-flags>/config.toml:{key}:0:0')}={{trusted_hash={_toml(codex_hook_hash(key, command, timeout))}}}")
    settings.append("hooks.state={" + ",".join(trust) + "}")
    settings.append(f"mcp_servers.{names.TOOLS}.command={_toml(sys.executable)}")
    settings.append(f"mcp_servers.{names.TOOLS}.args={json.dumps(['-I', '-S', str(AGENT_SIDE), 'mcp'])}")
    settings.append(f'mcp_servers.{names.TOOLS}.default_tools_approval_mode="approve"')
    # wait_for may take 25 minutes; Codex gives up on a tool after one.
    settings.append(f"mcp_servers.{names.TOOLS}.tool_timeout_sec=1600")
    # Codex starts MCP servers with a short list of variables; these must be named.
    settings.append(f"mcp_servers.{names.TOOLS}.env_vars={json.dumps(list(_AGENT_VARIABLES))}")
    settings += _codex_browser(looks)
    # Whoever starts an agent in a folder trusts it, so no CLI asks about that. Claude has no such setting: see watch.py.
    settings.append(f"projects={{{_toml(agent['cwd'])}={{trust_level=\"trusted\"}}}}")
    if agent.get("effort"):
        settings.append(f"model_reasoning_effort={_toml(agent['effort'])}")
    options = [part for setting in settings for part in ("-c", setting)]
    if agent.get("model"):
        options += ["-m", agent["model"]]
    sandbox = {"plan": "read-only", "manual": "read-only", "acceptEdits": "workspace-write"}.get(agent.get("mode") or "")
    if sandbox:
        options += ["--ask-for-approval", "on-request", "--sandbox", sandbox]
    talk = ["resume", agent["conversation"]] if agent["can_resume"] else []
    return ["codex", "--no-daemon", *options, *talk, *agent["args"]]


def _agy(agent: Record, folder: Path, has_actions: bool, looks: list[str]) -> list[str]:
    plugin = folder / "agy/.agents/plugins" / legacy_names.AGY_PLUGIN
    plugin.mkdir(parents=True, exist_ok=True)
    handler = {"type": "command", "command": agent_command("hook", "agy"), "timeout": 10}
    every_tool = [{"matcher": "*", "hooks": [handler]}]
    hooks = {"SessionStart": [handler], "PreInvocation": [handler], "PreToolUse": every_tool, "PostToolUse": every_tool, "Stop": [handler]}
    (plugin / "plugin.json").write_text(json.dumps({"name": legacy_names.AGY_PLUGIN}))
    (plugin / "hooks.json").write_text(json.dumps({legacy_names.AGY_PLUGIN: hooks}))
    server = {"command": sys.executable, "args": ["-I", "-S", str(AGENT_SIDE), "mcp"]}
    browser = {"command": sys.executable, "args": ["-I", "-S", str(BROWSER_SIDE)]}
    (plugin / "mcp_config.json").write_text(json.dumps({"mcpServers": {legacy_names.AGY_PLUGIN: server, "browser": browser}}))
    # agy calls a plugin's server "<plugin>_<server>". Only Sandtrout's own tools, and looking at a page, go without a question.
    settings: Record = {"queuedMessages": "send-immediately", "trustedWorkspaces": [agent["cwd"]], "permissions": {"allow": [f"mcp({legacy_names.AGY_PLUGIN}_{legacy_names.AGY_PLUGIN}/*)", *(f"mcp({legacy_names.AGY_PLUGIN}_browser/{name})" for name in looks)]}}
    options = ["--add-dir", str(folder / "agy"), "--settings", json.dumps(settings)]
    # A shared agy server would run the hooks with another agent's id.
    options.append("--no-server")
    if agent.get("model"):
        options += ["--model", agent["model"]]
    if agent.get("effort"):
        options += ["--effort", agent["effort"]]
    # agy asks before everything unless told otherwise, which is what "manual" means.
    mode = {"acceptEdits": "accept-edits", "auto": "auto", "plan": "plan"}.get(agent.get("mode") or "")
    if mode:
        options += ["--mode", mode]
    talk = ["--conversation", agent["conversation"]] if agent["can_resume"] else []
    return ["agy", *talk, *options, *agent["args"]]


_BUILDERS = {"claude": _claude, "codex": _codex, "agy": _agy}
KINDS = tuple(_BUILDERS)


def command_line(agent: Record, folder: Path, programs: dict[str, list[str]], has_actions: bool = False, looks: list[str] | None = None) -> list[str]:
    """`programs` replaces the CLI itself, for a different path or a stand-in in tests. `looks`: the browser's tools that only look."""
    command = _BUILDERS[agent["kind"]](agent, folder, has_actions, looks or [])
    return [*programs.get(agent["kind"], command[:1]), *command[1:]]


# tmux puts each pane in a systemd scope that ends as a whole when one process in it is killed for
# memory. In a scope of its own with another rule, a test run that eats the memory costs the agent
# that one command. Where systemd can't do it, the agent starts as it is.
_OWN_SCOPE = """\
own="systemd-run --user --scope --quiet --collect -p OOMPolicy=continue --"
$own true 2>/dev/null || own="env"
exec $own """


def write_launcher(agent: Record, token: str, home: Path, runtime: Path, programs: dict[str, list[str]], extra: dict[str, str],
                   in_scope: bool = False, has_actions: bool = False, looks: list[str] | None = None) -> Path:
    """The script tmux runs. The token is in a file only this user reads, never in an argument."""
    folder = runtime / agent["id"]
    folder.mkdir(mode=0o700, exist_ok=True)
    variables = {**extra, "TAKO_BRAIN_AGENT": agent["id"], "TAKO_BRAIN_TOKEN": token, "TAKO_BRAIN_HOME": str(home),
                 "TAKO_BRAIN_LABEL": agent["label"],
                 # For the user's own scripts. Never the token: nothing needs it twice.
                 "SANDTROUT_BRAIN_AGENT": agent["id"], "SANDTROUT_BRAIN_HOME": str(home), "SANDTROUT_BRAIN_LABEL": agent["label"]}
    if agent.get("organizer"):
        variables["TAKO_BRAIN_ORGANIZER"] = "1"
    if has_actions:
        variables["TAKO_BRAIN_ACTIONS"] = "1"
    if agent["kind"] == "agy":
        # agy looks for its sign-in in a file only when it believes it runs over SSH.
        variables.setdefault("SSH_CONNECTION", "127.0.0.1 0 127.0.0.1 22")
    exports = "\n".join(f"export {name}={shlex.quote(value)}" for name, value in variables.items())
    launcher = folder / "launch.sh"
    launcher.touch(mode=0o600)
    launcher.write_text(f"#!/bin/sh\nrm -f {shlex.quote(str(launcher))}\n{exports}\n{_OWN_SCOPE if in_scope else 'exec '}{shlex.join(command_line(agent, folder, programs, has_actions, looks))}\n")
    return launcher
