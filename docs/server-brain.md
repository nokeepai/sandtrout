# How the server service works

`trout-server` is a small service on your own Linux server that owns the makers there: their terminals, messages, rings (groups of makers), permission requests and status. The Mac app is a window: it shows what the service knows and sends it commands. Closing the window changes nothing on the server.

This page is about the design, for people who work on the code or want to know what to rely on. To set a server up, read [Your own Linux server](hosting/own-server.md). Commands, methods and fields are in [`server/README.md`](../server/README.md). In the code and on this page the service is also called *the brain*, and some files carry `tako`, Sandtrout's earlier name.

## Who owns what

| The brain (server) | The Mac |
| --- | --- |
| Makers it starts, each in tmux, and their status | Makers that work on Mac files, Xcode, local devices |
| Every message and its state | Your own browser (`ask_chrome`) and Keychain |
| Rings, their lead and posts | Notifications, sounds, layout, selection, drafts being typed |
| Approvals and who answered | Makers the app starts on the server with the service switched off |
| The event log every window follows | A cached copy of the brain's state, never the truth |

One brain serves one person: one Linux account on one server.

## Shape

```text
Mac app ──ssh──▶ trout-server connect ──▶ client.sock ─┐
another window ─────────────────────────▶ client.sock ─┤   brain ── SQLite (state + events)
                                                       │     │
agent's MCP tools, approval hook ───────▶ agent.sock ──┤     └── tmux -L tako-brain ── agents
agent's status hooks ─▶ spool folder on disk ──────────┘
```

- **No network port.** Both sockets are files only this Linux user can open. A window reaches the brain by running `trout-server connect` over the SSH login it already has.
- **Hooks go to disk first.** Each status signal is one small file, renamed into place and deleted only after the brain has committed it. With the brain down they wait, all of them.
- **Tools survive an outage.** The maker's MCP server is a local process that lists its tools without asking the brain, and reconnects on each call. A maker started while the brain was down has its tools as soon as the brain is back, without a restart.

**Python 3, standard library only.** Ubuntu ships it, with SQLite and asyncio, so there is nothing else to install or audit, and a Node or npm update in the home folder can't break the service.

## Protocol, version 1

One JSON object per line, both ways.

```text
→ {"id":1,"method":"hello","params":{"protocol":1,"token":"…"}}
← {"id":1,"result":{"protocol":1,"server_version":"0.1.0","capabilities":["groups",…],"epoch":"…","head":812,"client":"mac"}}
→ {"id":2,"method":"snapshot"}
← {"id":2,"result":{"epoch":"…","seq":812,"agents":[…],"groups":[…],"messages":[…],"approvals":[…]}}
→ {"id":3,"method":"subscribe","params":{"epoch":"…","after":812}}
← {"id":3,"result":{"head":815}}
← {"event":{"seq":813,"at":1798650000.1,"type":"message.changed","data":{…}}}
```

- **Nothing missed.** A change and its event are one database transaction, numbered without gaps. The window saves the last number it applied, and asks for what follows. An event carries the whole new record, so applying it is "replace by id".
- **Nothing doubled.** The window ignores a number it already has. Every changing command carries a `request_id`; the brain stores the answer with the change, and a repeat gets the same answer and does nothing.
- **Start over when needed.** If the log was trimmed (30 days or 100,000 events) or the database was restored (new `epoch`), `subscribe` answers `resync` and the window takes a new snapshot.
- **Slow questions wait alone.** `agent.work`, `agent.changes` and `agent.closed` are answered beside the rest, up to four at a time, so their answers can come after those of later requests. Everything else is answered in order.
- **Versions.** `hello` refuses a protocol the brain doesn't speak and says its version and capabilities. Within protocol 1, both sides ignore fields and event types they don't know. `null` means unknown, never zero.
- **A recorded example** for client tests is in [`server/fixtures/protocol-1.jsonl`](../server/fixtures/protocol-1.jsonl).

**Switches.** The basic methods and records are always there. The organizer and the shared actions are two switches in `config.json`, both off. When off, no capability, record or event of theirs reaches a window. When on, the new record kinds are ordinary records in the same tables: the database keeps its shape, an older version can still open it, and a snapshot is still all a window needs.

Methods: `agent.start` `stop` `resume` `rename` `read` `keys`, `message.send` `cancel`, `approval.answer`, `group.create` `add` `remove` `set_lead` `post` `pause` `unpause` `delete`, `snapshot`, `subscribe`. Details and fields are in [`server/README.md`](../server/README.md).

## Rules

**Status.** `starting`, `idle`, `working`, `needs_you`, `failed`, `exited`, `unknown`. Each maker also has `last_heard` (its last signal) and `last_output` (its screen last changed). A window shows the age beside the state. A maker that says it works but has been silent and still for two minutes is marked `quiet`. When tmux can't be asked, the state is `unknown`, not the last one that was true.

**Messages.** `queued → sending → delivered → read`, or `cancelled`, `refused`, `uncertain`.

- *Delivered* means Return was pressed. *Read* means the maker's own prompt hook reported the text.
- The brain types only into an empty prompt with no dialog open. It pastes, looks again, and presses Return only if the prompt holds exactly its own text. If a person typed meanwhile, it waits. If their Return took the message along in changed form, it is `uncertain`, not sent again. A question that opens at that moment is never answered by the brain's Return.
- A message without `when: now` waits until the turn has really ended, also when the maker had a question in between.
- "Return is next" is stored before Return is pressed. After a crash at that moment the brain looks at the screen and at waiting hooks. If neither settles it, the message is `uncertain` and a person decides. It is never sent again by itself.
- Each maker's messages go in order. One that waits doesn't block another maker's.
- What makers and Sandtrout wrote while a maker was busy goes in as one prompt, up to 20 messages or 8,000 characters. The first carries the others (`carries`), and each keeps its own state. The user's words, a plan's brief, a lead's word and `when: now` always go alone, and nothing passes them.

**Approvals.** Claude's and Codex's permission hooks wait on the brain. All windows show the request; the first answer wins, and a later one is told who answered what. The hook reconnects if the brain restarts, so the request survives. A request too long to show in full can only be denied from a window. After nine minutes it expires and the CLI's own prompt takes over. The makers' socket has no way to answer, and the client socket refuses any process that was started by a maker.

**Rings.** A ring has a name, members and at most one lead, who is a member. A post to `#name` is one message per member, each with its own state. A maker can also write to another ring, in any project on the server. Only that ring's lead gets it, or its first running member when no lead is running, and the answer says who and in which project. The message says that a maker wrote it, not the user, with its ring and project. If several rings have the name, the one in the writer's project is meant; if that leaves more than one, nothing is sent and the answer lists them. Answers and errors name rings and projects, never paths, tasks or members other than the one who got it. A paused ring holds such a message like any other from a maker, and it isn't a lead's word, so no closing words go back by themselves. A maker of another project still can't be reached by its @label. A maker can ask for one ring of its own; you approve it like any other request. The lead can start helpers into its ring, up to the ring's limit (eight unless you say otherwise), and read and stop only those. Each helper works in its own worktree and branch when the project is a git repository. A helper may start helpers too, within the same limit, and hears from those itself. A lead can't add makers it didn't start, approve anything or raise its limit, and a helper's helper starts none. When a helper finishes or fails at something the lead asked for, the lead gets its closing words or the error. If the lead goes, the ring stays without one, for as long as it takes, and `group.changed` says why. You then name another lead or stop it. No one is promoted automatically.

**Reach.** A maker sees and messages makers of its own project or ring, nothing else.

## The organizer

One brain maker may be the organizer: Naib. Only a window can start it, one runs at a time, and it always comes back after a restart. `"organizer": true` turns it on.

- **Plan.** Tasks with an owner or a folder, and what they wait for. When a task is ready its owner gets the brief, or a maker is started in its folder. A task ends only on its owner's word (`TASK api: done` or `blocked: why`), never because a turn ended. All of this happens in the brain, with no window open.
- **Starting makers takes one yes.** Naib asks once with `request_group`; ready tasks then start makers within that number. A task you add from a window needs no yes. A start cut off by a crash is finished afterwards, once.
- **Memory.** Facts per project, preferences, lessons, with the Mac app's limits. Text that looks like a secret is refused.
- **Standup and watches.** What everybody does, what blocks them, who edits the same files. Naib hears of finishes, failures, exits and long waits. News is stored first and removed only when it arrived, so none is lost while Naib is away.
- **Its replies** are kept whole for 30 days, so a window can show them as a conversation.

- **Past makers.** Closing one keeps its record for 90 days (300 at most). Naib finds it with `session_history` and, after a yes, opens it again on its conversation.

Todos, test results, context, cost and limits are in the standup where the program tells them; otherwise they are unknown. Makers also share a board of notes, decisions and reserved files.

Two things Naib does on the Mac aren't on the server: approvals it learned, and the steward.

## Shared actions

`"actions": true` turns them on. An action is something a maker asks for and you allow on a card, such as a scheduled task. How the brain keeps it safe:

- **One table** (`catalog.py`) with each action's fields and level. What isn't in it can't be asked for.
- **A yes covers what was on the card.** The terms are stored with the state of the thing they are about. Both are looked at again right before acting. If that state changed, the old card is withdrawn and a new one comes.
- **Inside the database, answer and act are one transaction.** What reaches outside (the scheduler, the Mac) is written down as `running` first. If it is cut off, the brain looks at the real state or says `uncertain`. It never repeats it by itself.
- **Schedules run `trout-server run`**, which starts a maker, waits for its turn's end and prints its closing words. The maker belongs to that command: if the command is killed, the maker stops about 15 seconds later.

## Authentication

| Who | How |
| --- | --- |
| Window | Logged in over SSH as this Linux user, plus a token per window. The brain keeps only the token's hash. Each window can be removed alone. |
| Maker | A token derived from the brain's secret and the maker's id, given in its environment. It works on the maker socket only and ends with the maker. Hook files are signed with it, not stored with it. |

**What this does not do.** Every maker runs as the same Linux user as the brain. Tokens and checks stop mistakes, prompt-injected tool calls and one maker posing as another through Sandtrout's own tools. They can't stop a program that sets out to break them: it could read the database, or press a key in its own terminal through tmux. A second Linux account for the brain would stop that. It isn't built (decision 1 below). [Security](hosting/security.md) says what follows for you.

## When something stops

| What | What happens |
| --- | --- |
| The Mac sleeps or the link drops | Nothing on the server. The window catches up by number. |
| The brain crashes | systemd starts it again. Makers keep running in tmux. It reads the waiting hooks, looks at each screen and carries on. |
| The server restarts | tmux and the makers are gone. The brain marks them `exited` and can resume each conversation by id. It does that by itself only for makers marked `keep` (Naib). |
| Power cut | SQLite with a write-ahead log and full sync: a confirmed command is on disk. |

**Upgrade.** `install.sh` puts each version in its own folder and switches one link. It copies the database first when the service runs. **Rollback** switches the link back. The database's shape hasn't changed so far. The first change must copy the database before it migrates, and going back past it means restoring that copy, which gives a new epoch and loses what happened since. Makers keep running through both.

## Beside makers without the service

The brain has its own tmux server, folder and sockets. It never reads `tako-*` sessions, port 47830 or `/dev/shm/tako-hooks`. A maker belongs to the brain or to the Mac from its start, never to both. The two can run side by side.

What a window must do, as the app does in [`Sources/Sandtrout/Cloud/Brain`](../Sources/Sandtrout/Cloud/Brain):

1. Run `trout-server connect` over SSH, keep the client token in the Keychain, and reconnect with backoff.
2. Save `epoch` and the last applied `seq` together with the state they belong to. Follow the snapshot, subscribe and resync rules above.
3. Give each command a `request_id` before sending it and reuse it on retry. Show a command as pending until the brain answers. `agent.interrupt` is the exception: never repeat it on another connection, it would stop a later turn.
4. Show brain makers in the same cards. Show ages. Attach a terminal with `tmux -L tako-brain attach -t =<agent's tmux name>`.
5. Notify from `approval.changed` and `agent.changed`, once per id. Clear a notification when another window answered.
6. Never fall back to the Mac's own queue for a brain maker.

## Moving Naib

Only you start this, in Settings. On the Mac, Naib has five `organizer-*.json` files in the app's folder (plan, memory, approval history, last seen, desk) and a Claude conversation.

**What moves.** Memory (project facts, preferences, lessons), plan and Naib's own notes. You read the list in Sandtrout's Naib page first. Paths in project facts are Mac paths and must be mapped to the server's checkouts; those without one stay behind. Text that looks like a key is taken out on the Mac, and once more on the server. The conversation doesn't move: Naib starts fresh with a written handoff, as it does today after a clear. Logins never move.

**One Naib, one plan.** The app keeps where Naib is: `mac`, `moving` or `server`. Unless it is `mac`, none starts on the Mac, also while the server is away. An unclear answer leaves it at `moving` until the next snapshot tells. When Naib is back on the Mac and its copy on the server isn't settled yet, that is remembered as owed: the Mac's plan starts nothing until the server's Naib was stopped, its progress fetched and its plan cleared.

**What Naib can use on the server.** No key is copied for any of this.

| What | On the server |
|---|---|
| Makers, messages, rings, plan, memory, standup, watches, session history of server makers | works from the server |
| Its notes file | works from the server: `notes.md` in its own folder |
| Changing a Sandtrout setting, a notification on the Mac | through the open app |
| Sandtrout's browser for makers | through the open app; away while Sandtrout is closed |
| Your own Chrome, with its sign-ins | Mac only |
| `gh`, and `git push` to GitHub | after `gh auth login` on the server. The service hands out no sign-in, to any maker |
| Other command-line programs and Claude's connectors | those installed and signed in on the server |
| Answering makers' permission requests and sign-in questions | no: only you answer |
| Answering folder trust | done by the service: whoever starts a maker in a folder trusts it |
| Phone Mode, window layouts, the Mac's memory watch | not while Naib is on the server |
| Makers, terminals, files, apps and Xcode on the Mac, and the Mac's session history | Mac only |

**How.** `trout-server import FOLDER --check` reads the app's own files (or an export) and says what would happen. `--map /Users/…/shop=/home/…/shop` says where a folder is here. Without `--check` it copies the database, then adds. A second import changes nothing. It lists what it left out: folders that aren't here, text that looks like a secret, tasks that were running. A plan goes only into an empty one, and no maker is started. `trout-server export` writes the same shape back.

## Decisions

1. **One Linux account.** The brain runs as the same user as the makers. A separate account would be needed if approvals had to hold back a maker that is trying to get around them.
2. **It keeps running when nobody is signed in.** That is systemd's "linger". `trout-server setup` turns it on and `trout-server doctor` shows it. Without it the brain can stop at the last sign-out and doesn't return after a restart of the server until someone signs in.
3. **Naib doesn't answer approvals from the server.**
4. **No public port.** Every window comes in over SSH, with its own token.
5. **Events and messages are kept for 30 days.** They contain prompts and replies.
6. **After a restart of the server only makers marked `keep` come back by themselves**, because resuming uses your plan's allowance. The rest take a click.
7. **Backups stay on the server.** The brain makes a copy a day and keeps seven. A copy elsewhere is up to you.
