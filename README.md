<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/images/banner-dark.png">
    <img src="docs/images/banner-light.png" alt="Sandtrout. Know which one needs you. Claude Code, Codex and Antigravity, side by side on your Mac" width="100%">
  </picture>
</p>

<h1 align="center">Sandtrout</h1>

<p align="center">
  <b>Run Claude Code, Codex and Antigravity side by side, and see which one needs you.</b><br>
  A free, open source Mac app. Your agents run on your Mac or on your own Linux server.
</p>

<p align="center">
  <a href="docs/media/sandtrout-launch.mp4">Watch the video</a> ·
  <a href="#install">Install</a> ·
  <a href="#how-it-compares">Compare</a> ·
  <a href="docs/features.md">Everything it does</a> ·
  <a href="docs/hosting/README.md">Where agents run</a> ·
  <a href="docs/internals.md">Internals</a> ·
  <a href="https://nokeep.ai/tako">Website</a>
</p>

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: light)" srcset="docs/images/workspace-light.png">
    <img src="docs/images/workspace.png" alt="Three agents in tiles: one is working, one waits for an approval, one is done. Beside them, the Activity tab with a recap, sent messages and a timeline" width="100%">
  </picture>
</p>

<p align="center">
  <a href="docs/media/sandtrout-launch.mp4"><img src="docs/media/sandtrout-launch-poster.jpg" alt="Watch the Sandtrout film: 72 seconds, with sound" width="80%"></a>
  <br><sub><a href="docs/media/sandtrout-launch.mp4">Watch the film.</a> An illustration made with code, not a recording of the app.</sub>
</p>

Starting five coding agents is easy. Keeping track of them is hard: which one is stuck on a question, which one has finished, which two are about to edit the same file.

Sandtrout runs the real `claude`, `codex` and `agy` commands in real terminals, with the logins, settings, skills and MCP servers you already have. Around them it adds what a terminal can't: the state of every agent at a glance, answers in one click, and the changes ready to review. It is a native app, written in Swift, with Ghostty's terminal engine.

## What you get

**See who needs you.** Every agent has a card with its state and what it is doing. When one wants to run something, the exact command is on its card with **Allow** and **Deny**. You can answer there, in the notification, or with `trout approve @api` in a shell.

**Review before you merge.** Read the diff of a whole branch or of a single turn. Comment on lines, put files back to before a turn, then commit, open a pull request and merge.

**Keep them apart.** Each agent can work on its own branch in its own folder, with its own Chromium browser that you can watch and take over.

**Let them work together.** Agents message each other by name. Put some in a *ring* and they share a conversation. Or give the whole job to **Naib**, an agent that starts the others, splits the work and reports back: *"Split the orders feature across two makers and tell me when both are done."*

**Step away.** With Phone Mode on, routine requests are approved for you. Questions and risky requests reach you in the Claude app on your phone. This needs Naib to run on Claude Code on your Mac.

**Keep your Mac quick.** Hidden agents drop to background speed, idle ones can sleep until you message them, and big builds wait their turn.

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: light)" srcset="docs/images/panels-light.png">
    <img src="docs/images/panels.png" alt="Four parts of the app: changed files with a diff, a conversation between agents, a plan with three of its tasks, and who is working or done" width="100%">
  </picture>
  <br><sub>Parts of the app, with sample data.</sub>
</p>

There is more: several Claude and Codex accounts, usage limits on screen, scheduled tasks, a task field in any app with **⌃⌥Space**. See [everything it does](docs/features.md).

> **Words in the app.** Sandtrout calls a coding agent a **maker**, and a group of them a **ring**.

## Install

There is no download yet, so you build it from source. You need:

- a Mac with Apple silicon and macOS 15 or later
- Xcode 16 or later, and [Homebrew](https://brew.sh)
- at least one of [Claude Code](https://claude.com/product/claude-code), [Codex](https://github.com/openai/codex) and [Antigravity](https://antigravity.google) (`agy`), installed and signed in
- Node.js, only if agents should use browsers

```sh
brew install xcodegen zig@0.15
git clone https://github.com/nokeepai/sandtrout && cd sandtrout
scripts/build-ghosttykit.sh   # once: builds the terminal engine
scripts/install.sh            # builds Sandtrout, puts it in Applications and opens it
```

Run this in Terminal. The first build also downloads Chromium, about 130 MB. If a step fails with Xcode 26, see [the build notes](CONTRIBUTING.md#build-the-app).

To update later, run `git pull && scripts/install.sh`. It won't quit Sandtrout while an agent is in the middle of a turn, and it keeps the app it replaced as `Sandtrout.app.previous`.

## Your first minute

1. Type a task into *Ask a new maker…* in the sidebar and press Return. An agent starts on it, on your Mac.
2. When its card says it needs you, read the command and press **Allow** or **Deny**. **⌘J** jumps to the agent that has waited longest.
3. When the card says ***Review +n −m***, press **⌥⌘R** to read the changes, comment, commit or merge.

To try several at once, press **⌃⌘O** to open Naib and give it one job with parts that can run side by side:

> Start three makers in separate worktrees and put them in a ring called refresh. One polishes the layout, one updates the navigation, one checks the API. When the API checks pass, have a fourth write the release notes.

Click the ring to see a terminal for each of them. The *Ring* tab shows what they tell each other, and a message to `#refresh` reaches all of them.

The same from a shell. Choose *Use trout in Your Shell…* in the Sandtrout menu once, then:

```sh
trout new claude --worktree --task "fix the flaky auth test"
trout ls
trout send @api "users.name is now display_name"
trout approve @api
```

The command is `trout`. The older names `ht` and `tako` still work. <!-- rebrand:keep: the command's older names -->

## Where agents can run

Sandtrout works on your Mac right away. Connect a server later if you want agents to go on while your Mac sleeps.

| Where | Good for | Guide |
|---|---|---|
| **This Mac** | Starting out, Xcode, work without a connection | [On your Mac](docs/hosting/mac.md) |
| **A cloud machine** | Long jobs while your Mac sleeps, on a VM you rent | [A cloud server](docs/hosting/cloud-server.md) |
| **Your own server** | Hardware you already have | [Your own server](docs/hosting/own-server.md) |
| **A private network** | A server with no public address, in a VPC or behind a VPN | [A private network](docs/hosting/private-network.md) |

Sandtrout doesn't rent or bill machines. You bring one Ubuntu server, and the app reaches it over SSH. An agent on the server works from a GitHub clone there. With the server service on, push first: unpushed work on your Mac doesn't go along. With it off, unpushed commits and uncommitted changes do go along when you start the agent yourself, up to 25 MB and without a question; files that look like secrets are left out. [Which one to choose](docs/hosting/README.md).

## Privacy and limits

- **No Sandtrout account and no tracking.** There is no server of ours in between. Each agent talks to its own provider, as it does in any terminal.
- **Your Claude Code and Codex settings stay as they are.** Sandtrout adds its hooks and tools each time it starts an agent. Antigravity reads tools only from its own config file, so Sandtrout adds two entries there. [What it changes](docs/internals.md#what-sandtrout-changes-outside-its-own-folder).
- **Agents can't answer each other's permission requests through Sandtrout.** It tells you and your agents apart by what macOS says about the process, not by what it claims. Naib is the exception: it can answer when you hand it a wait, or in Phone Mode.
- **It is not a sandbox.** An agent can do what its own CLI and your user account allow, and Sandtrout doesn't protect against other programs that run as the same macOS user. Browsers on your Mac share one set of logins.
- **It is young.** It changes fast, Codex and Antigravity have had less use than Claude Code, and it runs on macOS only.

The [security model](docs/internals.md#security-model) says what is protected and what isn't. Found a hole? [Report it privately](SECURITY.md).

## How it compares

Other good tools run several agents too. This is what their own pages said on 31 December 2026:

| | **Sandtrout** | [T3 Code](https://github.com/pingdotgg/t3code) | [Conductor](https://www.conductor.build/docs) | [cmux](https://github.com/manaflow-ai/cmux) | [Emdash](https://github.com/generalaction/emdash) | [Claude Code teams](https://code.claude.com/docs/en/agent-teams) |
|---|---|---|---|---|---|---|
| Runs on | macOS | [macOS, Windows, Linux](https://github.com/pingdotgg/t3code/blob/main/README.md) | [macOS](https://www.conductor.build/docs/installation) | macOS | macOS, Windows, Linux | macOS, Windows, Linux |
| Claude Code, Codex and Antigravity | Yes | [Yes](https://github.com/pingdotgg/t3code/blob/main/docs/user/providers-antigravity.md) | [Yes](https://www.conductor.build/docs/reference/harnesses) | [Yes](https://cmux.com/agents/antigravity) | [Yes](https://emdash.com/docs/providers) | Claude Code only |
| How you see the agent | Its own CLI | T3 Code's interface | Conductor's chat, or a [terminal](https://www.conductor.build/docs/reference/big-terminal-mode) (experimental) | Its own CLI | [Either](https://emdash.com/docs/tasks) | Its own CLI |
| Agents message each other by name | Yes | By thread ID | [Follow-ups to other chats](https://www.conductor.build/changelog/0.95.0-agents-that-manage-your-local-workspaces) | [By terminal ID](https://cmux.com/docs/api) | Not documented | Yes (experimental) |
| Diff and pull request in the app | Yes | [Yes](https://github.com/pingdotgg/t3code/blob/main/docs/user/source-control.md) | [Yes](https://www.conductor.build/docs/guides/review-and-merge) | [Diff](https://cmux.com/docs/changelog/0.64.15) | [Yes](https://emdash.com/docs/diff-view) | Through commands |
| Agents on your own server | Yes | [Yes](https://github.com/pingdotgg/t3code/blob/main/docs/user/remote-access.md) | [Not yet](https://www.conductor.build/docs/cloud/faq), its own cloud | [Yes](https://cmux.com/docs/ssh) | [Yes](https://emdash.com/docs/remote-development) | Run the CLI there |
| From your phone | Through the Claude app | [iOS and Android](https://github.com/pingdotgg/t3code/blob/main/README.md) | [iOS](https://www.conductor.build/docs/reference/remote-control) | [iOS](https://cmux.com/docs/ios) | Not documented | [One session](https://code.claude.com/docs/en/remote-control) |
| License | MIT | MIT | Proprietary | [GPL-3.0, server parts BUSL](https://github.com/manaflow-ai/cmux/blob/main/LICENSE) | Apache-2.0 | Proprietary |

<sub>"Not documented" means we didn't find it, not that it's missing. The Emdash column is about its open source app, now called Emdash Classic. Something wrong or out of date? Open an issue.</sub>

**Choose something else** if you work on Windows or Linux (T3 Code, Emdash), or want a phone app of its own (T3 Code, Conductor, cmux).

## Use nokeep's models

Sandtrout is made by [nokeep](https://nokeep.ai). You don't need a nokeep account to use it. If you have a key, Claude Code agents can run on the [nokeep API](https://nokeep.ai/api) instead of a Claude plan.

<details>
<summary>Settings for one project</summary>

Save this as `.claude/settings.local.json` in the project. Every Claude Code agent you start there uses it:

```json
{
  "env": {
    "ANTHROPIC_BASE_URL": "https://nokeep.ai",
    "ANTHROPIC_AUTH_TOKEN": "your nokeep key",
    "ANTHROPIC_API_KEY": "",
    "ANTHROPIC_MODEL": "deepseek-v4.1-flash-1214-uncensored",
    "ANTHROPIC_DEFAULT_OPUS_MODEL": "deepseek-v4.1-flash-1214-uncensored",
    "ANTHROPIC_DEFAULT_SONNET_MODEL": "deepseek-v4.1-flash-1214-uncensored",
    "ANTHROPIC_DEFAULT_HAIKU_MODEL": "deepseek-v4.1-flash-1214-uncensored",
    "CLAUDE_CODE_DISABLE_EXPERIMENTAL_BETAS": "1"
  }
}
```

Keep the file out of Git, because it holds your key. Don't pass it with `claude --settings`: that replaces the settings Sandtrout adds, and the agent's state stops updating. More in the [Claude Code guide](https://nokeep.ai/claude-code-api).

</details>

## Contributing

Issues, ideas and pull requests are welcome. [CONTRIBUTING.md](CONTRIBUTING.md) says how to build and test it, what you can do without a Mac, and how to send a change.

## Credits

Built on [libghostty](https://github.com/ghostty-org/ghostty) (MIT), [CefSwift](https://github.com/Rajaniraiyn/CefSwift) (MIT) and [chrome-devtools-mcp](https://github.com/ChromeDevTools/chrome-devtools-mcp) (Apache-2.0). Not affiliated with Anthropic, OpenAI or Google.

Sandtrout was called Tako until the end of 2026. <!-- rebrand:keep: says the old name once --> [MIT license](LICENSE).
