# Security, shell and internals

[README](../README.md) · [Everything it does](features.md) · [Where agents run](hosting/README.md)

- [Security model](#security-model)
- [What Sandtrout changes outside its own folder](#what-sandtrout-changes-outside-its-own-folder)
- [What goes over the network](#what-goes-over-the-network)
- [The `trout` command](#the-trout-command)
- [Keyboard](#keyboard)
- [How the state is found](#how-the-state-is-found)
- [Build](#build)
- [Project layout](#project-layout)

The app says *maker* for a coding agent, *ring* for a group and *Naib* for the maker that leads.

## Security model

Sandtrout types into terminals and answers requests for you, so it matters who may ask for what. Every command comes through one socket, `~/.sandtrout/control.sock`, which only your macOS user can open. Sandtrout looks up the process at the other end and its parents, and doesn't trust what the caller says about itself. The terminal it runs in decides which session it is. A process from inside Sandtrout whose terminal can't be told never counts as you.

| Who | What it is | What it may do |
|---|---|---|
| **You** | A process outside Sandtrout, or in a shell you opened yourself | Everything |
| **A maker** | Anything that comes from a maker's terminal | Read makers and servers, message makers, set its own status and name, restart servers, use its browser. Start a helper or a server **with your OK**. Close helpers and stop servers that it started |
| **Naib** | The one maker that leads | The above. Also answer requests, press keys, type and close makers, but only for makers you handed to it, in Phone Mode, or in a turn you started. Risky requests need your yes |
| **Unknown** | Servers, browsers, a project's own commands, and processes that left their terminal | Only read |

So an ordinary maker can't answer its own or another maker's request through Sandtrout, press keys in another terminal or open a shell. Messages between makers are stripped of control characters. Sandtrout's own Git calls run with the repository's hooks and fsmonitor switched off.

### Where it doesn't protect you

- **It is not a sandbox.** Sandtrout controls who may ask *Sandtrout*. A maker can still do whatever its own CLI allows, and one that may control other apps, for example with `osascript`, can act outside Sandtrout. Use the CLI's own sandbox for that.
- **Other programs of your macOS user.** Sandtrout doesn't protect against them. They can read what your makers can read, and could pass for one of them.
- **Your own shells count as you.** Code you run there has your rights in Sandtrout, also when a maker wrote it. Servers and project actions can only read.
- **Naib passes on your yes.** When you allow something risky by telling Naib, Sandtrout relies on Naib to report your answer truthfully. Naib also runs with full access.
- **The list of risky requests is a list of patterns.** Phone Mode and Naib use it to decide what needs you. It errs on the side of asking, but it can't know every harmful command.
- **A repository can bring commands.** Sandtrout shows you `setup` and `dev` from a project's `.sandtrout.json` before they first run, and again when they change. It doesn't check the scripts they call.
- **Browsers on your Mac share one profile** (`~/.sandtrout/browser`). A login in one is a login in all, imported Chrome logins included. While Chromium runs, any process on your Mac can connect to its DevTools port on `127.0.0.1`. Giving each maker its own browser keeps them out of each other's way. It is not isolation.
- **Your own Chrome.** If you let a maker on a server use your Chrome, it can ask for anything on the sites you are signed in to, as you. It isn't limited to certain sites. It is off for every maker until you allow it, and only you can answer the requests of the helper that does it.

### Makers on a server

- **The server service opens no network port.** Your Mac reaches it over SSH, and makers there talk only to the service on the same machine. Their tools have no way to answer a request.
- **Makers started without the service** reach your Mac through the SSH connection that Sandtrout opened. Each has its own signed token and a short list of tools: list, read and message makers of its own project, and start helpers on the server.
- **All makers on a server run as one Linux user.** They can read each other's files and sign-ins, and a program that sets out to get around Sandtrout there can. Keep work that must stay apart on separate machines.
- **Their browsers share none of your logins**, and can't open your Mac or your network unless you allow an address. Makers on the same server share one browser profile.
- **Sign-ins.** Claude Code's sign-in is never copied from your Mac. For makers started without the service, Sandtrout can send Codex's sign-in and your GitHub token, each only after you say yes, and keeps them fresh after that. Any code on the server can use them.
- **Env files** are sent only after you say yes for the project. After that, changed contents go along without asking again.
- **Sent without a question:** your Git name and e-mail if the server has none, and your `CLAUDE.md` files and skills. When you move a project that is on your Mac, or start a maker on the server yourself with the server service off, so are unpushed commits and uncommitted changes, up to 25 MB. Files that look like secrets are left out.

[Security on a server](hosting/security.md) has more. Found a problem? [Report it privately](../SECURITY.md).

## What Sandtrout changes outside its own folder

Its own data is in `~/.sandtrout`. Hooks, the status line, tools and permissions are given to Claude Code and Codex **each time a maker starts**, through small wrappers in `~/.sandtrout/bin`. They are added to your settings, and your own hooks keep running. Sandtrout never writes to `~/.claude/settings.json` or your shell's startup files.

It does write here:

| File | What | When |
|---|---|---|
| `~/.gemini/config/mcp_config.json` | Two entries, `sandtrout` and `browser`. Antigravity reads tools only from there. They offer nothing outside Sandtrout, and a server of yours with the same name is left alone | By itself |
| `~/.claude.json`, `~/.codex/config.toml`, Antigravity's settings | Folders you had already trusted under the app's old name stay trusted | Once, when an older install is updated |
| `~/.claude.json` | The `sandtrout` server for Claude's channels | When you turn on *Deliver Messages via Claude Channels* |
| `~/.ssh/config` | One `Include` line, to open server files in your editor | After you say yes |
| `~/.ssh/tako_vm_ed25519` | A key for your server, without a passphrase | When you make one in *Settings ▸ Your server* |
| Your repositories | Worktrees, their branches, hidden snapshot commits under `refs/kuronami/`, and a line in `.git/info/exclude` | While makers work there |
| The Keychain | Keys for the connection to your server, and sign-ins you allow it to keep | When needed |

Claude Code also starts with `--no-chrome`, so makers use Sandtrout's browsers. *Let Makers Use My Chrome* in the Sandtrout menu changes that.

## What goes over the network

There is no Sandtrout account, no tracking and no update check, and no server of ours. What does go out:

- the agents' own traffic to their providers, as in any terminal
- SSH to your server, if you connect one
- `git` and `gh`, for the repositories you use
- whatever the browsers open
- npm, once, to fetch `chrome-devtools-mcp`, and Chromium while you build
- Sandtrout Link on your local network, only while it is on

## The `trout` command

Add this line to `~/.zshrc`. *Use trout in Your Shell…* in the Sandtrout menu shows it too.

```sh
export PATH="$HOME/.sandtrout/bin:$PATH"
```

```sh
trout ls                                           # name, kind, state, ports, summary; --json for scripts
trout new claude --cwd ~/Code/app --worktree --task "fix the flaky auth test"
trout new codex @api --model NAME --effort high    # also: agy, shell
trout new server @web -- pnpm dev
trout new browser @docs -- localhost:3000
trout send @api "users.name is now display_name"   # --no-enter only types it
trout send "#research" "compare notes"             # everyone in a ring
trout approve @api                                 # also: always, or deny with a reason
trout deny @api "use a migration instead"
trout read @web -n 50                              # recent output
trout key @api down enter                          # press keys
trout heavy -- xcodebuild test                     # wait for a slot, then run
trout focus @ui
trout layout grid                                  # focus, split or grid
trout restart @web
trout rename @api backend
trout close @scratch
trout naib                                         # start Naib
trout doctor                                       # health checks
trout quit                                         # refuses while a maker is busy; --now doesn't
trout link status                                  # Sandtrout Link
```

`ht`, `sandtrout` and `tako` are the same command. <!-- rebrand:keep: they still work -->

## Keyboard

| | |
|---|---|
| ⌃⌥Space | Quick Ask, from any app |
| ⌘N / ⌘T | New terminal / shell here |
| ⇧⌘C / ⇧⌘X / ⇧⌘A / ⇧⌘B | Claude Code / Codex / Antigravity / browser here |
| ⌘P | Go to a terminal, run an action, or `@name message` |
| ⌘J | Next maker that waits for you |
| ⌥⌘Y / ⌥⌘N | Allow / deny the next request |
| ⌥⌘J | Standup |
| ⌃⌘O | Naib |
| ⌥⌘R / ⌥⌘A / ⌥⌘I | Changes / activity / inspector |
| ⌥⌘O / ⇧⌘O | Open in your editor / preview the server's port |
| ⌥⌘1 / ⌥⌘2 / ⌥⌘3 | Focus / split / grid |
| ⌘⏎ / ⌥⌘0 / ⇧⌘M | Zoom a tile / even out tiles / park a tile |
| ⌃⌥ and an arrow | Move the tile to that side |
| ⌘1–9, ⌘] / ⌘[ | A terminal by number, next / previous |
| ⌘. | Stop the turn |
| ⌘R / ⇧⌘R / ⌘W | Restart / rename / close |
| ⌘F, ⌘G / ⇧⌘G | Find in the terminal, next / previous |
| ⌃⌘S / ⌘, | Sidebar / settings |

## How the state is found

| Source | Used for |
|---|---|
| Claude Code's hooks | The turn, the exact request, activity, tests, todos, errors |
| Claude Code's status line | Cost, context, usage limits |
| Codex's app server, and its hooks | The turn, the exact request, activity, tests. Codex's `notify` is the fallback |
| Antigravity's hooks | The turn and activity |
| The first screen | Questions about trusting a folder or signing in |
| The process tree | Ports, a CLI that quit, a server that crashed |
| Git | Changed files, lines, work that isn't committed or pushed |
| Browser tool calls | Which maker uses which browser |

Events carry the time they were sent, so a slow hook can't turn the state back. The state machine is a pure function: [`StatusReducer.swift`](../Sources/Sandtrout/Status/StatusReducer.swift).

## Build

[CONTRIBUTING.md](../CONTRIBUTING.md) has what you need, the commands and the tests. Some background:

- **The terminal** is libghostty, built from Ghostty v1.3.1 with a small patch (`scripts/ghostty-hidden.patch`).
- **Chromium** comes through [CefSwift](https://github.com/Rajaniraiyn/CefSwift), kept in `Packages/CefSwift` at a fixed commit with a small patch. `scripts/embed-cef.sh` downloads Chromium once, checks it and puts it into the app.
- **The interface** takes every size, radius and color from `Sources/Sandtrout/UI/Design.swift`. `scripts/lint-design.sh` fails on any other.
- **`scripts/soak.sh -m 15`** watches memory while stand-in agents work. **`scripts/link-smoke.sh`** pairs two hidden copies over Sandtrout Link.

<!-- rebrand:keep-start: the history of the name -->
Sandtrout was called Tako until the end of 2026, and Hyperterm until October 2026. An existing install moves by itself on first launch: `~/.tako` (or `~/.hyperterm`) becomes `~/.sandtrout`, and the old names stay behind as links to it, so PATH lines, worktrees and saved paths keep working. The CEF cache moves to `~/Library/Caches/Sandtrout`, and Claude channels are registered again as `sandtrout`. The bundle id (`dev.hyperterm.app`) keeps the oldest spelling so your preferences and permissions carry over. The command is `trout`; `ht` and `tako` still work, and so do the `HT_*` environment variables.
<!-- rebrand:keep-end -->

## Project layout

```
Sources/Sandtrout/
  App          start, menus, build info
  Model        terminals, the store, approvals, rings, Naib, Phone Mode, risky requests
  Status       state machine, processes and ports, Git, checkpoints, worktrees, editors
  IPC          the control socket, who may do what, the bridge for makers on a server
  Launch       wrappers, and the hooks and tools each CLI gets
  Cloud        your server: connection, setup, moving work, sign-ins, scheduled tasks
  Browser      Chromium in the app
  Steward      memory, background speed, sleep, heavy jobs
  Swarm        the Naib page and its map
  Link         Sandtrout Link
  Actions, Pages, ServerFiles, Settings
  Ghostty      the bridge to libghostty: drawing, keyboard, mouse
  UI           design system, sidebar, tiles, inspector, sheets
Sources/ht               the trout command, hook entry points, MCP servers
Sources/Shared           code the app and the command share
Sources/SandtroutHelper  Chromium's helper process
Sources/SandtroutBrowser the browsers of makers on a server, in their own process
Sources/BrowserWire      how the app talks to it
server/                  the service on your Linux server (Python)
scripts/dedicated/       the scheduler and server scripts
Tests/                   unit tests, fixtures and test harnesses
```

## Status

Sandtrout is young and changes fast. Claude Code has had the most use, and Codex and Antigravity less. Importing Chrome logins hasn't been checked from end to end.

Keyboard and mouse handling in `TerminalSurfaceView.swift` and `GhosttyInput.swift` is adapted from Ghostty's macOS app (MIT).
