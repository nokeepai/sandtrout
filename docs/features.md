# Everything Sandtrout does

[README](../README.md) · [Where agents run](hosting/README.md) · [Security, shell and internals](internals.md)

Sandtrout calls a coding agent a **maker**, a group of them a **ring**, and the maker that leads the others **Naib**.

- [See every maker at a glance](#see-every-maker-at-a-glance)
- [Start makers](#start-makers)
- [Answer requests](#answer-requests)
- [Review the work](#review-the-work)
- [Rings](#rings)
- [Naib](#naib)
- [Phone Mode](#phone-mode)
- [Browsers makers can drive](#browsers-makers-can-drive)
- [Makers that talk to each other](#makers-that-talk-to-each-other)
- [Steer without switching terminals](#steer-without-switching-terminals)
- [A quick Mac](#a-quick-mac)
- [Scheduled tasks](#scheduled-tasks)
- [Projects and workspaces](#projects-and-workspaces)
- [Accounts and usage](#accounts-and-usage)
- [Sandtrout Link](#sandtrout-link)

## See every maker at a glance

<picture>
  <source media="(prefers-color-scheme: light)" srcset="images/workspace-light.png">
  <img src="images/workspace.png" alt="Three makers in tiles: one is working, one waits for an approval, one is done. Beside them, the Activity tab with a recap, sent messages and a timeline" width="100%">
</picture>

- **A card for each maker.** It shows the state (working, waiting on you, done, failed), what the maker does right now (`Bash: pnpm test`) and tags such as *Review +128 −41*. Hold the pointer over it for todo progress, branch, last test result and cost.
- **Cards stay where they are.** Grouped by project, a card doesn't move when its state changes, so ⌘1–9 keep working. Group by state if you prefer it the other way.
- **Shapes, not only colors.** Each state has its own symbol, so the sidebar can be read without color.
- **Focus, split or grid.** One terminal (⌘⌥1), the last two side by side (⌘⌥2) or all of them (⌘⌥3). ⌘⏎ zooms a tile.
- **Arrange it your way.** Drag the gap between tiles to resize them, and a tile by its header to move it. ⌃⌥ and an arrow sends the selected tile to that side. ⌥⌘0 makes all tiles even. ⇧⌘M parks a tile: it keeps running and stays in the sidebar. A tile can also have its own window.
- **Since you last looked.** Come back to a maker and its Activity tab sums up what happened: edits, commands, tests and the final answer.
- **Standup** (⌥⌘J) lists every maker, those that need you first.
- **Close to hide.** The red button hides the window and everything keeps running. ⌘Q quits, and asks first if makers are busy.

## Start makers

- **From the sidebar.** Type a task into *Ask a new maker…* and press Return. The maker gets a name from the task and its own git worktree.
- **From any app.** ⌃⌥Space opens a small field. Type a task and press Return, and go on with what you were doing.
- **Several on one task.** Give the same task to up to four each of Claude Code, Codex and Antigravity. Each works in its own worktree. Compare the results, then right-click the best one → *Pick this one…* to merge its branch and close the others. Their branches stay.
- **Your choice of permissions, model and effort.** *Ask First*, *Accept Edits*, *Plan* or *Full Access* become each CLI's own flags. If you choose nothing, the CLI's own settings apply.
- **Plans you approve.** A maker in plan mode shows *Plan ready* with *Approve plan* and *Keep planning*.
- **Fork a conversation.** Right-click a Claude Code maker → *Fork conversation* starts a second one that continues from the same point.
- **Reopen closed makers.** They stay under *Recently closed*, and their conversation resumes.

## Answer requests

- **The exact command is on the card**, with **Allow** and **Deny**. *Always allow* is under ⋯. A Deny can carry a reason that the maker sees.
- **Answer where you are.** On the card, in the macOS notification, with ⌥⌘Y and ⌥⌘N for the next request, or with `trout approve @api` in a shell. The CLI's own prompt in the terminal works too. The first answer counts.
- **How it works.** For Claude Code, Sandtrout adds a `PermissionRequest` hook when it starts the maker. Codex runs with a private app server on your Mac, and Sandtrout listens as a second client. If that server doesn't start within 5 seconds, Codex starts the usual way and its hook is used. Antigravity can't be answered through a hook, so Sandtrout picks the answer in Antigravity's own dialog.

## Review the work

<img src="images/diff-split.png" alt="A change shown side by side, removed lines in red and added lines in green" width="100%">

- **Any scope.** Everything since the branch left its base, only what isn't committed, or one turn. Unified or side by side. ⌥⌘R opens it.
- **Comment on lines.** Double-click a line to write a comment. Sandtrout sends all of them to the maker as one message.
- **Finish it.** Commit with a message that your own Claude Code or Codex drafts from the diff, push, open a pull request (with `gh`), merge into the base branch, or archive the worktree. Archiving commits what is left to the branch first.
- **Open it in your editor** with ⌥⌘O: Cursor, VS Code, Zed, Xcode, a JetBrains IDE and others.

**Checkpoints.** In a Git project, Sandtrout takes a snapshot when a turn starts and when it ends. The Activity tab lists the turns, and *Changes* shows what one turn did. *Revert files…* puts the files back to before it, and *Undo last revert* undoes that. The conversation stays as it is.

- Snapshots are hidden commits in your repository. Your index, HEAD, branches and stash aren't touched.
- Ignored files and untracked files over 5 MB are left out. A turn that would add more than 100,000 files or 4 GB gets no snapshot, and the timeline says so.
- An open maker keeps about its last 200 turns. A closed maker's snapshots go after 7 days, or sooner when they pass 2 GB in one repository.
- A revert never deletes or overwrites a file that Sandtrout has no copy of. It names the file instead.

## Rings

Put makers that work on the same thing together.

- **Make one** by dragging a card onto another, or ask Naib: *"group @a and @b as research"*. A maker is in one ring at a time.
- **In the sidebar** the cards of a ring are stacked. The one that asks you something comes to the front, and the ring turns gold. When all are done it says *All done*.
- **Click a ring** to see a tile for every maker that runs in it, helpers included. ⌘-click another one to put it beside the first. To keep a helper nested under the maker that started it, right-click its card and choose *Show as subagent*. *Open terminal* gives it a tile again.
- **Naib leads from outside.** It has no card or tile in a ring and isn't counted, but it gets the ring's messages.
- **They share a conversation.** A message to `#research` reaches everyone in the ring. The *Ring* tab shows what they say, and you can write to all of them there. Each message says who has it queued, delivered or read.
- **Take it apart** with right-click → *Ungroup*. The makers keep running.

## Naib

<img src="images/plan.png" alt="Naib's plan: two tasks done, one running. The picture is cut off after the third task" width="380" align="right">

One maker that runs the others. Open it with ⌃⌘O or the Sandtrout mark in the window's corner, and tell it what you want. It runs on Claude Code, Codex or Antigravity, whichever you choose.

- **Starts makers** in any folder, up to five on the same task at once, and arranges them on screen.
- **Runs a plan.** Tasks can have an owner, a brief and other tasks they wait for. When those are done, Naib sends the brief to the owner or starts a maker. A task counts as done when its maker reports it, and otherwise Naib looks at the result itself.
- **Watches.** It hears when a maker finishes, fails or gets stuck, so you can say *"when @api is done, tell @web"*.
- **Answers for you, only when you ask.** *"Handle @api's questions until it's done"* hands it that maker's questions and requests. The card shows a **Naib** tag meanwhile. If it doesn't answer within 90 seconds, you are asked as usual.
- **Remembers** your projects, your preferences and what you usually allow, across restarts.
- **Closes makers.** You confirm a close, unless you asked Naib for it yourself. A maker with work that could be lost needs a second yes.

**Naib runs with full access**, because its work spans all your projects.

**What it leaves to you**, also when a maker is handed to it: `sudo`, `git push`, `reset --hard`, `git clean`, merging, releasing, deploying and publishing, dropping tables, recursive deletes (except folders a tool makes again, like `node_modules`), piping a download into a shell, anything that touches secrets, and writes outside the maker's folder. This is a list of patterns that Sandtrout checks, not a proof that everything else is safe.

Naib can't answer requests of makers on your server. Only you can.

**The Naib page** in the sidebar has a map of all rings and makers, a list, and the plan. Click a maker on the map for its card, and drag it onto a ring to add it.

## Phone Mode

Leave your Mac and go on from your phone, through Claude Code's Remote Control. This needs Naib to run on Claude Code **on this Mac**. It isn't available while Naib runs on a server.

<img src="images/phone-mode.png" alt="The lower part of the Phone Mode popover: the request was submitted, with Request again and Turn off" width="300" align="right">

1. Click the Phone Mode button at the bottom of the sidebar.
2. Open the Claude app on your phone and check that the session is there. *Request submitted* only says that Sandtrout sent the command. Only Claude can confirm the connection.

While it is on:

- **Sandtrout allows routine requests by itself**, for your makers on this Mac. It uses the same list of risky things as Naib.
- **Questions and risky requests go to Naib**, and Naib asks you on your phone.
- **Nobody answers?** Naib is reminded every 90 seconds, up to three times. Then the request waits on the Mac.
- **Most of Sandtrout's own questions are skipped**, such as the one before a server starts. Closing a maker still needs your word.

To take only one conversation with you, right-click a maker → *Continue on phone…*. That changes no permissions.

## Browsers makers can drive

- **Real Chromium beside the terminal.** ⇧⌘B opens one. Makers click, type, take screenshots and read the console while you watch, and you can take over at any time.
- **One for each maker.** Its first browser action opens a browser of its own, so makers don't fight over a page. A maker can use another one by naming it.
- **Your logins, if you want.** *Import Chrome logins…* copies the cookies of your Chrome. All browsers on your Mac share one profile, so a login in one is a login in all.
- **Your own Chrome stays out of it** unless you turn on *Let Makers Use My Chrome* in the Sandtrout menu.

Makers use [chrome-devtools-mcp](https://github.com/ChromeDevTools/chrome-devtools-mcp) for this, so you need Node.js. For Claude Code, looking at a page needs no approval, and clicking, typing and running scripts do.

## Makers that talk to each other

<img src="images/messages.png" alt="You ask two makers to check the checkout together; @api answers @web" width="380" align="right">

A maker on your Mac gets these tools from Sandtrout:

| Tool | What it does |
|---|---|
| `list_terminals` | Who is doing what |
| `send_message` | A message to `@name`, or to a ring with `#name` |
| `read_terminal`, `server_logs` | Read a maker's or a server's output |
| `wait_for` | Wait until a maker finishes or a server prints a line |
| `agent_changes` | Another maker's commits, files and patch |
| `team_board` | Shared notes for a repository, and claims on files so that two makers don't edit the same one. A claim ends with its maker, or after two hours |
| `start_agent`, `close_terminal` | Start a helper with your OK, up to two levels deep, and close it again |
| `start_server`, `restart_server`, `stop_server` | Run dev servers. Starting one asks you, and a maker can only stop what it started |
| `open_in_browser` | Show a page |
| `set_status`, `rename_terminal`, `notify_user`, `task_result` | Say what it does, take a better name, notify you, report how a task ended |

A maker on a server has its own, similar set. A message waits until the maker's prompt is empty. It is never typed into a dialog or into something you are writing.

## Steer without switching terminals

- **Send a follow-up** in the Activity tab. Return sends it after the turn. ⌘Return sends it as soon as the prompt is free.
- **Receipts.** *Delivered* means it is in the terminal. *Read by the maker* means the CLI reported the prompt. Neither says that the maker has acted on it. *Delivery unknown* means the connection dropped at the wrong moment: look at the conversation before you send it again.
- **Stop** (⌘.) ends the current turn. Queued messages stay queued.
- **Continue after a limit.** When a maker stops at a usage limit, its card offers another of your accounts, or a time to continue.

## A quick Mac

- **Background speed.** Makers you don't see and that wait or rest run at macOS background priority.
- **Room before starting.** When memory is short, a new maker waits until there is room, and Sandtrout says so. You can start it anyway.
- **Sleep.** With *Put idle makers to sleep* on, a maker that has rested for 10 minutes quits its CLI to free memory. The next message wakes it, in the same conversation. Claude Code makers in their own worktree don't sleep.
- **Builds take turns.** `trout heavy -- <command>` waits for a slot, so that five makers don't build at once.
- **Warnings.** A maker that uses too much memory, or a disk that is almost full, is shown to you and to Naib. Nothing is closed without your word.

## Scheduled tasks

A task for later, or for every morning. It runs on [your server](hosting/README.md), also while your Mac sleeps.

Open *Scheduled tasks* in the sidebar and write a sentence, such as *"every weekday at 9, check the open issues"*. Sandtrout shows what it understood: the time, the project, Claude Code or Codex, and when to stop. Press *Turn on*. You can run it at once, change it, pause it, and read its last result. After three failures in a row it pauses itself.

A **goal** is another kind of task: it tries an improvement several times and hands you a patch. For websites it can measure mobile speed. On a new install, goals and the mobile check run from the command line on the server, not from this window. [Scheduled tasks](hosting/scheduled-tasks.md) covers both, and [how they work inside](automation-architecture.md) explains the design.

## Projects and workspaces

- **Project commands.** The play button in the sidebar's footer runs your project's commands. Sandtrout finds them in `package.json`, `Cargo.toml`, `Package.swift`, `go.mod`, `pyproject.toml` or a `Makefile`.
- **A setup of your own.** Put a `.sandtrout.json` in the repository:

  ```json
  {
    "setup": "pnpm i",
    "dev": "pnpm dev --port $PORT",
    "ports": [4100, 4199],
    "actions": [
      { "name": "Test", "command": "pnpm test" },
      { "name": "Storybook", "command": "pnpm storybook --port $PORT", "icon": "book", "server": true }
    ]
  }
  ```

  Each new worktree gets its own `$PORT`. `setup` and `dev` run beside each new maker in a worktree, once you have allowed them for the project. Sandtrout asks again when they change.
- **Worktrees.** Claude Code makes its own. Other makers get one under `~/.sandtrout/worktrees`. Files named in `.worktreeinclude`, such as `.env`, are copied in.
- **Clean up.** *Clean Up Worktrees…* lists what is left, and whether it is merged.

## Accounts and usage

- **Usage** of each account is in the sidebar: what is used, when it resets, and how old the reading is.
- **Several accounts.** *Settings ▸ Accounts* adds more Claude Code or Codex sign-ins. Each has its own login and history. Choose one for each maker, or `trout new claude --account work`.
- **Move a maker** to another account when it hits a limit: *Continue on* on its card. The conversation goes with it. Sandtrout never switches by itself. Add only accounts that are yours.

## Sandtrout Link

Message a friend's Sandtrout on the same network, Naib to Naib. It is off until you turn it on in *Settings ▸ Sandtrout Link*. Until then Sandtrout neither listens nor looks.

- **Pair once.** Both screens show the same 6-digit code. Compare it, then confirm.
- **Nothing leaves without a yes.** Only your own words after *"tell Alex: …"* go out directly. What Naib writes waits on a card with *Send*, *Edit* and *Deny*.
- **A friend is never you.** They can't approve a request, or start or close a maker.
- **Encrypted.** Each pair has its own keys. The log keeps who, what kind and how big, not the text. The limits are 30 messages a minute and 32 KB each.
- Both Sandtrouts must be open. If they don't find each other, use `trout link add <name> <fingerprint> <host:port>`.
