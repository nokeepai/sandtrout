# trout-server

The service that runs Sandtrout's makers on your own Linux server. It owns them in tmux, for one person, with their messages, rings and approvals, and keeps a log that a window can follow and resume. Python 3.12 or newer and tmux; nothing else to install.

It is off until you turn it on, and it never touches makers the Mac app started without it.

To set up a server from the start, follow [Your own Linux server](../docs/hosting/own-server.md). This page is the reference. [The design](../docs/server-brain.md) says why it works as it does, and [Security](../docs/hosting/security.md) what it doesn't protect.

## Run it

```sh
server/install.sh                              # copies this version, starts nothing
trout-server setup --git-name NAME --git-email EMAIL   # or all at once: name, on, linger; add --on organizer, --on actions
trout-server doctor                              # what this server still needs
systemctl --user enable --now trout-server       # on
systemctl --user disable --now trout-server      # off; its makers keep running in tmux
server/install.sh --list; server/install.sh --use NAME   # go back to a version, then restart the service
server/install.sh --switch                     # where a version from before the new name runs: change over, or put everything back
```

`install.sh` also brings the scheduler (`scripts/dedicated/schedule`) as a second user service, `trout-schedule`. `setup --on actions` turns it on. It needs no root and keeps its tasks in `~/.tako-schedule`. A task runs at an interval, `"every_minutes": 60`, or at a time of day, `"when": {"at": "09:00", "days": ["mon", "fri"], "zone": "Europe/Berlin"}`. `trout-schedule list` gives both; a time of day also says 1440 minutes there, for clients that know nothing else. `failures` counts those in a row, and `paused_by_failures` says that the third one paused it.

`setup` also keeps it running when nobody is logged in (`loginctl enable-linger`; `loginctl disable-linger` takes that back). `setup --off actions` stops the scheduled tasks too, also one that runs right now; `--on actions` brings them back.

```sh
trout-server start claude api --cwd ~/work/shop --task "Fix the failing test"
trout-server status                              # agents, open requests, waiting messages
trout-server watch --state ~/.brain-seen         # follow the log, and go on from there next time
trout-server send @api "Also run the linter"     # after its turn; --now doesn't wait
trout-server answer a3 allow                     # or always, deny --reason "…"
trout-server group create shop @api @web --lead @api
trout-server keys @api down enter                # for a CLI's own dialogs
trout-server stop @api; trout-server resume @api
trout-server start codex web --worktree          # a worktree and branch of its own
trout-server close @web                          # off the list; its worktree goes only if all of it is pushed
echo "Check the shop" | trout-server run claude --label check   # one agent, one turn, its closing words
trout-server start claude naib --organizer       # with the organizer switched on
trout-server organizer plan '{"action": "show"}' # its plan and memory, as you
trout-server export FILE; trout-server import FILE --map /Users/me/shop=~/work/shop --check
trout-server action page.list                    # a shared action, without a card
trout-server client add mac                      # a token for a window, shown once
```

A window on another machine runs `ssh SERVER trout-server connect` and speaks the protocol over stdin and stdout.

## Settings

`~/.local/state/tako-brain/config.json`, all optional:

```json
{
  "organizer": false,
  "actions": false,
  "programs": {"claude": ["/path/to/claude"]},
  "environment": {
    "all": {"GIT_AUTHOR_NAME": "…", "GIT_AUTHOR_EMAIL": "…", "GIT_COMMITTER_NAME": "…", "GIT_COMMITTER_EMAIL": "…"},
    "codex": {"CODEX_HOME": "/path/to/a/signed-in/home"}
  }
}
```

`organizer` allows one maker to be Naib, `actions` the [shared actions](../docs/server-brain.md#shared-actions). Both are read when the service starts, and a maker gets their tools when it starts.

Makers start with a short, clean environment, so what they need must be named here. The server has no git identity of its own: without one, `git commit` fails for every maker.

## Protocol 1

The rules are in the [design](../docs/server-brain.md#protocol-version-1), a recorded session in [`fixtures/protocol-1.jsonl`](fixtures/protocol-1.jsonl). A changing command also takes `request_id`. Times are Unix seconds. `null` is unknown.

| Method | Parameters → result |
| --- | --- |
| `agent.start` | `kind` (claude, codex, agy), `label`, `cwd`; optional `task`, `model`, `effort`, `mode` (manual, acceptEdits, plan, auto), `args`, `keep`, `group`, `worktree` (error `no_repository`), `organizer` → `agent` |
| `agent.close` | `agent` (id only, ended) → `removed`, `worktree` (removed, kept, null), `kept_because` |
| `agent.stop`, `agent.resume`, `agent.rename` | `agent` (id or @label); `label` → `agent` |
| `agent.read` | `agent`, `lines` → `agent`, `screen` |
| `agent.question` | `agent` → `question`: `id`, `text`, `options` (`key`, `label`, `detail`), or null when a number alone doesn't answer it |
| `agent.choose` | `agent`, `question` (its id), `option` (a key). `changed` when another question is on the screen by now |
| `agent.keys` | `agent`, `keys` → `pressed` |
| `message.send` | `to` (@label or #group), `text`, `when` (idle, now), `written_by` (label of a maker elsewhere whose words these are; also in `group.post`) → `message`, or `post_id` and `messages` |
| `message.cancel` | `message` → `message`. Only while `queued` |
| `approval.answer` | `approval`, `decision` (allow, always, deny), `reason` → `approval` |
| `group.create` | `name`, `members`, `lead`, `helpers_max` → `group` |
| `organizer.tool` | `name` (standup, plan, recall, remember), `arguments` → `text` |
| `organizer.export`; `organizer.import` | → the export; `data`, `maps`, `check` → `facts`, `tasks`, `notes` |
| `action.run` | `action`, `fields` → `text` and the action's data. The owner's click: no card |
| `mac.take`; `mac.finish` | `approval`; and `worked`, `text` → `approval`. Only the window that took it finishes it |
| `settings.report` | `settings` [{key, name, about, words, value, allowed}], `sources` [{name, sample}] |
| `group.add`, `remove`, `set_lead`, `post`, `pause`, `unpause`, `delete` | `group` and `agent`, `lead` (or null), `text`, `reason` |

| Record | Fields worth knowing |
| --- | --- |
| maker | `state`, `state_since`, `reason` (what it waits for), `last_heard`, `last_output`, `quiet`, `activity`, `last_reply`, `last_error`, `unknown_reason`, `started_by`, `depth`, `project`, `cwd`, `branch`, `worktree` (null: it shares a folder), `model`, `tmux`, `usage` (always null in this version). Only once set: `status` (its own words), `ports` [{port, address}], `old_labels`, `organizer` |
| message | `sender` {kind, id, label}, `target`, `text`, `state`, `state_at`, `reason`, `post_id`, `conversation` |
| approval | `kind` (permission, ring, action), `agent`, `tool`, `summary`, `detail` (the whole input), `is_cut` (too long to show: only deny works), `can_always`, `lasting_rule` (what "always" would allow), `lasting`, `state` (pending, allowed, denied, expired, withdrawn), `answered_by`, `created_at`, `expires_at` |
| ring | `name`, `lead`, `members`, `limit` {helpers_max, usage}, `paused`, `paused_reason`, `approved_by`. Its events carry `why`: lead_exited, lead_removed, handed_over, paused, unpaused |

With the organizer on: `task`, `fact`, `watch`, `news`, `desk` and `reply` (`agent`, `text` up to 40,000 characters, `at`). With actions on: `page` and `schedule`, and requests of kind `action` with `action`, `fields`, `fields_asked` (before the owner changed them), `target`, `project`, `runs_on` (brain, mac), `outcome` (null, running, done, failed, uncertain), `outcome_text`.

`last_reply` keeps the first 4,000 characters.

Errors have a `code` and a `message` for people. Codes a window handles itself: `resync`, `already_answered` (with the `approval`), `too_late`, `unauthorized`, `unsupported_protocol`, `request_id_reused`, `uncertain` (the same command was cut off the first time: look whether it worked).

## Limits of this version

- agy has no hook for its permission questions. The brain reads them from its screen and presses the key of the answer, after checking that the same question is still open. A question that isn't shown whole can only be refused; other dialogs of agy show as `needs_you`, and `keys` answers them. A new version of agy that draws them differently would need a change in `screen.py`.
- agy starts its MCP servers only with its first turn. So the brain opens and closes agy's `/mcp` panel before the first message, which takes up to 12 seconds. If that fails, agy has Sandtrout's tools from its second turn on.
- A schedule at a time of day follows the clocks of its zone: a time they skip runs right after the gap, a doubled one runs once. After three failures in a row the scheduler pauses it.
- Closing a maker counts ignored folders such as `node_modules` as build output and removes them with the worktree. An ignored file that only exists there keeps it.
- What only the Mac can do (`ask_chrome`, `notify_user`, changing a setting) waits until the app is open and connected.
- A helper gets its own worktree (`.claude/worktrees/`) and branch (`tako/…`) from the last commit of the maker that starts it. Uncommitted work isn't in it, and nobody merges or removes it automatically. Outside a git repository it shares that maker's folder, and the maker is told so.
- Messages are typed. Claude's channel and Codex's app-server aren't used.
- Usage and cost are unknown, and a ring has no usage limit.
- Every maker runs as the same Linux user as the service. See "What this does not do" in the design.

## Tests

```sh
cd server && python3 -m unittest discover -s tests            # real service, real tmux, stand-in CLI, no model
TAKO_TEST_SYSTEMD=1 python3 -m unittest discover -s tests     # also restarts and kills a real user unit
```
