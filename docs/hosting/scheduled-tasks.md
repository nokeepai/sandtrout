# Scheduled tasks

A scheduled task starts a maker on your server at set times, also while your Mac sleeps. Tasks need [a server with the service](own-server.md); none run on the Mac.

A task has the same reach as any maker there: [everything the user `user` can read and do](security.md). Schedule only work you would let run without watching.

## Turn it on

On the server, as `user`:

```sh
trout-server setup --on actions
systemctl --user is-active trout-schedule
```

The second command should print `active`. Sign in to Claude or Codex there first ([how](own-server.md#sign-in)). Every run uses your plan's allowance or costs money, like any other turn.

## Make a task

Open **Run → Scheduled tasks…** and write one sentence, for example:

- *Read the error log every morning at 9 and tell me what is new*
- *Update the packages every Monday at 8 and run the tests*

Sandtrout reads the time out of the sentence and shows it, with the project, the CLI (Claude or Codex) and the time limit. Check them, then press **Turn on**.

- **When:** every so many minutes or hours, or at a time of day, every day or on days of the week. Not monthly and not every second week.
- **Project:** a folder in the server's home folder, or none.
- **Limit:** 1 to 60 minutes a run, 10 at first. A run that takes longer is stopped.

A maker can also ask for a task. You get a card with what it would do and when, and nothing is made before you allow it.

## Follow a task

Each row shows the last run and the next one. **Result** opens the maker's closing words. The menu has **Run now**, **Edit…** and **Delete…**; the switch pauses a task.

Good to know:

- **One at a time.** Tasks wait for each other, so a slow one can delay the next.
- **Three failures in a row pause a task.** Turn it on again once the cause is gone.
- **Failures are announced** while Sandtrout is open on the Mac. It looks about every five minutes.
- **After a server restart** a task that is overdue runs once. A run that was cut off is marked interrupted and isn't repeated by itself. Check what it had already done.
- **A time of day follows its time zone.** A time the clocks skip runs right after the gap; one that comes twice runs once.
- **Each run is a new maker.** It has your brief, and doesn't remember the run before.
- **Nothing is fetched, merged or published for you.** Say so in the brief if a run should pull first.

## On the command line

`trout-schedule` on the server handles the same list, and can do more. Its answers are JSON.

Try the scheduler without a model:

```sh
trout-schedule put <<'JSON'
{"name":"smoke","cwd":".","every_minutes":60,"timeout_seconds":30,"argv":["/usr/bin/id","-un"]}
JSON
trout-schedule run smoke
trout-schedule logs smoke
trout-schedule remove smoke
```

A few seconds after `run`, the log should hold the user's name. `list` should say `"worker_online": true`.

A maker on a timer, by the clock:

```sh
trout-schedule put <<'JSON'
{
  "name": "weekly-review",
  "cwd": "work/shop",
  "when": {"at": "09:00", "days": ["mon"], "zone": "Europe/Berlin"},
  "timeout_seconds": 1200,
  "argv": ["codex", "exec", "--sandbox", "read-only", "-"],
  "stdin": "Review last week's commits. Summarize the largest risk. Do not edit anything."
}
JSON
trout-schedule run weekly-review       # try it once
trout-schedule enable weekly-review    # then turn the timer on
```

| Command | What it does |
| --- | --- |
| `list` | All tasks, the last and next run, and whether the scheduler runs |
| `put`, `create` | Reads a task from standard input. `put` replaces one with the same name, `create` refuses to |
| `run NAME` | One run now, also when the timer is off |
| `enable NAME`, `disable NAME` | The timer on or off. A run that is going on finishes |
| `stop NAME` | Ends a run and keeps its log |
| `status NAME`, `logs NAME` | The last 20 runs; the end of the last run's output, up to 64 KiB |
| `thread NAME [RUN]` | A goal's conversation and result, see below |
| `remove NAME` | Deletes a task that is off and idle, with its history |

A task needs a `name` (lowercase letters, digits, `-` and `_`), a `cwd` inside the home folder, `argv`, and `every_minutes` or `when`. `timeout_seconds` is 900 if you leave it out, at most 86400. Tasks start switched off. Arguments go to the program directly, without a shell, and your shell's start files aren't read. Keep secrets out of tasks: they show up in the process list and in logs.

## Goals

A goal is a task that looks for an improvement by itself, tests it, and hands you a patch. It uses Codex, which must be signed in on the server, and a clean Git repository. So far a goal is made on the command line; the window doesn't offer it.

```sh
trout-schedule create <<'JSON'
{
  "name": "smaller-css",
  "cwd": "work/shop",
  "every_minutes": 1440,
  "timeout_seconds": 3600,
  "argv": [],
  "automation": {
    "brief": "Reduce the size of the shipped CSS. Preserve mobile navigation, content and focus styles.",
    "goal": {"attempts": 3}
  }
}
JSON
trout-schedule run smaller-css
trout-schedule thread smaller-css
```

What happens in a run:

1. A planner, which can only read, picks a measure, up to twelve existing files that may change, and up to five things that must still work. It keeps one test case back for the end. If it finds no sound way to check the goal, it says what is missing and stops.
2. Each attempt, one to five, gets a fresh maker in a throwaway copy. Changes outside the chosen files disqualify it.
3. Another maker compares two versions without knowing which is new. Byte sizes are measured by the scheduler, not by a model.
4. The best version must also win on the case that was kept back. Only then do you get a patch.

**Nothing is applied.** The patch is in the result of `thread`. Read it, then apply it yourself. Three attempts take up to eight model turns, and a turn can make several requests, so this is no spending limit. A reviewed patch can still be wrong: except for sizes and the mobile check below, the verdict is a model's judgment.

### Check mobile speed in Goal

For a site that builds with npm into a static `dist/`, a goal can measure load time in a real browser instead of asking a model. You prepare one project for it.

**1. Prepare.** On the server, with the project's own Playwright version (1.62.1 here) and a clean checkout in `~/work/site`:

```sh
umask 077
mkdir -m 700 ~/page-speed
npm install --prefix ~/page-speed --ignore-scripts --save-exact playwright@1.62.1
~/page-speed/node_modules/.bin/playwright install chromium
npm --prefix ~/work/site ci --ignore-scripts --no-audit --no-fund --cache ~/page-speed/npm-cache
```

Chromium also needs system libraries. An administrator installs them with Playwright's `install-deps chromium`.

**2. Choose six pages** of the site in `~/page-speed/pages.json`: three to search with, and three others for the final check.

```json
{
  "origin": "https://example.org",
  "search": ["/guide", "/answers", "/features"],
  "holdout": ["/about", "/examples", "/help"]
}
```

**3. Register the project** and the files a goal may change, up to twelve. Read the project's build scripts first: they run on your server. This builds a copy and measures all six pages twice, without a model.

```sh
cd ~
python3 -IB ~/.local/share/trout-server/current/schedule/tako_pages.py work/site src/Answer.tsx
trout-schedule projects
```

`projects` prints the registered check under `mobile`. Copy its `token` into the goal: `"goal": {"attempts": 3, "mobile": "TOKEN"}`.

To move to a new revision, turn the old tasks off, move `goal.json` and `reference.json` in `~/page-speed` aside, and register again. `tako_pages.py --check` builds and measures the registered revision once more and changes nothing.

**What is measured.** The largest contentful paint in Chromium at 390 × 844 with the processor slowed down four times, from a local copy with requests to other addresses blocked. A version must be faster by 5% or by the measured noise, whichever is more, and every page that was kept back must improve too. Changed text, links, metadata, missing files or sideways scrolling disqualify it. This is a lab measurement. It says nothing certain about real visitors or search traffic.

Build and browser run in a `bubblewrap` sandbox without your home folder, sign-ins or network. If the sandbox can't start, nothing is measured.

## A separate account for tasks

The scheduler can also run on its own, without the service, for one or more Linux accounts that hold nothing but what the tasks need. It is the better choice for tasks you trust less. An administrator installs it from a checkout, and names every account:

```sh
sudo scripts/dedicated/schedule/install.sh jobs
systemctl is-active tako-schedule@jobs
```

Each account must exist, be in no administrator group, and have a home only it can read (mode 0700). Together the workers may use 90% of the machine's memory, shared evenly. To change that, add a file to `/etc/systemd/system/tako-schedule@.service.d/` whose name sorts after `10-memory.conf`. Sign in to that account over SSH and use `tako-schedule` with the commands above; here the program has its earlier name. Prepare its tools with `scripts/dedicated/tools/bootstrap.sh --profile automation`.

Sandtrout's window doesn't show these tasks on a new install.

## When something is wrong

| What you see | What to do |
| --- | --- |
| *the scheduler on your server isn't running* | `systemctl --user enable --now trout-schedule`, then `journalctl --user -u trout-schedule -n 50` |
| A task never starts | Another one may still run: `trout-schedule list` |
| The program isn't found | It must be in `~/.local/bin`, `~/.local/node/bin`, `/usr/local/bin`, `/usr/bin` or `/bin`, or be named with its full path |
| A run was *interrupted* | The server or scheduler stopped meanwhile. Check what it had done, then run it again |
| Tasks fail after a sign-in ran out | Sign in again on the server. **Fix** in the row opens a terminal for it |
