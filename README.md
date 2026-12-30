<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/images/banner-dark.jpg">
    <img src="docs/images/banner-light.jpg" alt="A clear glass octopus in front of an arched window, holding up a small cloud" width="510">
  </picture>
</p>

<h1 align="center">Tako</h1>

<p align="center">
  <strong>Run Claude Code, Codex and Antigravity together on your Mac.</strong><br>
  Your agents can compare notes in a group. When they need you, reply from your phone.
</p>

<p align="center">
  <img src="docs/images/platform.svg" alt="macOS 15+, Swift, libghostty, MIT license">
</p>

<p align="center">
  <a href="docs/images/tako-demo.mp4">Watch demo</a> ·
  <a href="#install">Install</a> ·
  <a href="#try-a-swarm">Try a swarm</a> ·
  <a href="#how-it-compares">Compare</a> ·
  <a href="docs/features.md">Features</a> ·
  <a href="docs/internals.md">Internals</a> ·
  <a href="https://nokeep.ai/tako">Website</a>
</p>

[![Watch the 32-second Tako demo. Sumi splits a task across three agents, who share updates and ask for a decision on your phone.](docs/images/tako-demo.jpg)](docs/images/tako-demo.mp4)

<p align="center"><a href="docs/images/tako-demo.mp4"><strong>Watch the demo · 32 seconds</strong></a></p>

Tako runs the `claude`, `codex` and `agy` commands you already use, with your logins, skills and MCP servers. It’s a native macOS app built with Swift, AppKit and Ghostty’s terminal engine. Free and open source under the [MIT license](LICENSE).

## Install

To build Tako from source, you’ll need macOS 15 or later, Xcode 16 or later and [Homebrew](https://brew.sh). Install and sign in to at least one of [Claude Code](https://claude.com/product/claude-code), [Codex](https://github.com/openai/codex) or [Antigravity](https://antigravity.google). Browser control also requires Node.js.

```sh
brew install xcodegen zig@0.15
git clone https://github.com/nokeepai/tako
cd tako
scripts/build-ghosttykit.sh   # Build the terminal engine once
scripts/install.sh            # Install Tako in Applications and open it
```

## Try a swarm

Press **⌃⌘O** to open **Sumi**. Give it one job and tell it which parts can run in parallel.

> Start three agents in separate worktrees and group them in #refresh. Have one polish the layout, one update navigation and one check the API. Have a fourth agent write the release notes once the API checks pass.

<p align="center">
  <img src="docs/images/sumi-plan-board.png" width="380" alt="Sumi’s plan for the workspace refresh. Layout and navigation are done. API checks are running and release notes are waiting.">
</p>

**Follow the conversation.** Open the **Group** tab to see what the agents tell each other. Send a message to `#refresh` for everyone, or ask `@api-contracts` directly which checks are still running.

**Make your own group.** Drag one agent onto another. **⌘-click** a second group to see both side by side.

## Know which agent needs you

![Three agents in Tako. The design agent is working, the API agent needs approval to run tests, and the navigation agent has finished.](docs/images/workspace.png)

| In the sidebar | What you can do |
| --- | --- |
| **Working** | Follow the agent’s current task or switch to another group. |
| **Needs you** | The group turns gold and the question comes to the front. Check the command and choose **Allow** or **Deny**. Press **⌘J** to jump to the agent. |
| **Done** | The group turns green when everyone finishes. Press **⌥⌘R** to review changes, comment on a line or undo a turn. |

## Step away with Phone Mode

When Claude Code runs Sumi, turn on **Phone Mode** in the toolbar. Open the session in the Claude app on your phone through Claude Code Remote Control.

<p align="center">
  <img src="docs/images/phone-mode.png" width="300" alt="Phone Mode is on. Routine requests are allowed. Questions and risky requests come to you.">
</p>

**Tako automatically allows routine permission requests while Phone Mode is on.** Sumi sends you questions and higher-risk requests, including pushes and deploys. Reply to Sumi to send instructions back to the group.

## More ways to work

- **Give each agent a browser.** Watch the agent test its changes in Chromium and take over whenever you want. Each agent can also work on its own Git branch in a separate folder.
- **Start a task from any app.** Press **⌃⌥Space**, type what you need and press Return.
- **Review before merging.** Inspect a single turn or a whole branch, then commit, open a pull request and merge from Tako.

<details>
<summary><strong>Control agents from your shell</strong></summary>

Choose <strong>Tako → Use ht in Your Shell…</strong> to enable the <code>ht</code> command. With an agent named <code>@api-contracts</code> running, try these commands.

```sh
ht ls
ht send @api-contracts "Share the test results with #refresh"
```

</details>

<details>
<summary><strong>See the sidebar, activity timeline and agent details</strong></summary>

![Tako’s sidebar, Activity tab and Info tab showing approvals, recent work and usage](docs/images/panels.png)

</details>

[Explore all features](docs/features.md) · [Use nokeep models with Claude Code](https://nokeep.ai/claude-code-api)

## How it compares

| Tool | How you organize work | How you stay involved |
| --- | --- | --- |
| **[Tako](docs/features.md)** | Ask Sumi to split a task across Claude Code, Codex and Antigravity. Agents can message each other by name or group. | Approve commands on your Mac or answer Sumi from your phone through Claude Code Remote Control. |
| [Conductor](https://www.conductor.build/) | Run agents in isolated cloud workspaces. | Share a workspace link so teammates can join and prompt agents together. |
| [Emdash Classic](https://github.com/generalaction/emdash) | Run agents in separate Git worktrees locally or over SSH. | Review diffs and open pull requests in the desktop app. |
| [cmux](https://github.com/manaflow-ai/cmux) | Arrange terminals and browser panes in workspaces. | Follow sidebar notifications and script the browser from the CLI. |
| [Claude Squad](https://github.com/smtg-ai/claude-squad) | Pair each agent’s tmux session with a Git worktree. | Switch sessions and review changes from the terminal. |

## What runs where

Tako has no account system or analytics. Your agents still communicate with their providers. Cloud workspaces are optional and use your own [boat.dev](https://boat.dev) account.

Tako adds hooks when it starts Claude Code and Codex. For Antigravity, it adds two entries to the agent’s config file. [Configuration details](docs/internals.md#nothing-global-is-modified) · [Security model](docs/internals.md#security-model)

## Contributing

Issues, ideas and pull requests are welcome. Build with `scripts/run.sh`. Before opening a pull request, run the tests described in [Internals](docs/internals.md) and `scripts/lint-design.sh`. Include tests for changes to how agents are launched or identified.

## Credits

Built on [libghostty](https://github.com/ghostty-org/ghostty) (MIT), [CefSwift](https://github.com/Rajaniraiyn/CefSwift) (MIT) and [chrome-devtools-mcp](https://github.com/ChromeDevTools/chrome-devtools-mcp) (Apache-2.0).

Tako is independent of Anthropic, OpenAI and Google.

---

<p align="center"><strong>蛸</strong> (tako) is Japanese for octopus. Made by <a href="https://nokeep.ai">nokeep</a>.</p>
