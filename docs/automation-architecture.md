# How scheduled tasks work inside

[README](../README.md) · [Everything it does](features.md) · [Internals](internals.md)

Scheduled tasks run on your Linux server while your Mac is asleep. There are two kinds:

- **On your server.** You write a sentence, and the server starts Claude Code or Codex with it at the time you chose. This is what most people see. The scheduler runs `trout-server run`: one maker, one turn, and its closing words are the result. When the time limit is over, the maker is stopped. After three failures in a row the task pauses.
- **On an automation VM.** The older kind, for people who set up a separate machine for it. It can also pursue a **Goal** and hand you a patch.

To use them, read [Scheduled tasks](hosting/scheduled-tasks.md). The rest of this page explains the second kind, and why it is built this way. Both use the same scheduler.

## The idea

**A task has a fixed address. Each attempt gets a throwaway workspace.** You can ask a task what happened, stop it, or change what it does next time. The work itself happens in a temporary copy, so a bad attempt leaves nothing behind.

```text
Mac      Scheduled tasks window
              │  commands ↓   ↑ receipts and history
              │  over SSH
Server   One scheduler per Linux account
              ├── tasks, runs, messages (SQLite, ~/.tako-schedule)
              ├── one run at a time
              └── a fresh Codex thread for each role, in a temporary clone
```

The worker opens no network port. The Mac runs one command over the SSH login it already has, and gets JSON back. An account sees only its own tasks.

## Three kinds of task

| Kind | What runs | What you get |
|---|---|---|
| **Command** | A program and its arguments, without a shell | Its log |
| **Maker** | One Codex turn that may only read | A report |
| **Goal** | Codex plans, edits and reviews, up to five attempts | A patch to review, or the reason there is none |

Goal and Maker tasks run on Codex only. A new task starts paused.

## How a Goal decides

A Goal doesn't ask you for a scoring script. A model picks the check, and the worker enforces the rules around it.

1. **Plan.** A read-only planner looks at a committed snapshot. It picks a measure, a starting point, up to 12 existing files that may change, up to five things that must keep working, and two different test cases. If it can't justify a check, it says what is missing and the run ends there.
2. **Edit.** Each attempt is a new thread in a clone of the best version so far. A change outside the chosen files is refused.
3. **Compare.** A new read-only reviewer sees the two versions as A and B, in random order. It isn't told which is new, and it doesn't see earlier verdicts. No clear win means the attempt is dropped.
4. **Confirm.** The best version is compared with the original once more, on the second test case, with A and B swapped. The editor never saw that case.
5. **Report.** The run ends with a patch only if all of this passed and your checkout is still clean. Nothing is applied, pushed or deployed.

Two misses in a row end the search early.

**What the plan can't do.** It never supplies a command for the server to run. For file size the worker counts the bytes itself. For the optional mobile check it measures pages in a browser. Any other number comes from the reviewer and is marked as such, and a plain judgment is marked as a judgment.

## Messages to a running task

| You choose | What happens |
|---|---|
| **This run** | Goes to the turn that is running now, by its turn ID. If that turn is over, it isn't sent to another one. Reviewers can't be steered. |
| **Next run** | Is kept as a note, and used once. You can take it back until a run claims it. |
| **Edit goal** or **Edit brief** | Changes the standing instructions, only while nothing is running. |
| **Discuss** | Asks about a finished run in a separate read-only turn. It never starts work. |
| **Stop run** | Ends the run and drops its partial result. |

Some rules behind that:

- **Nothing is sent twice.** Each request carries an ID. After a lost connection the Mac sends the same ID again and gets the first answer.
- **Nothing goes to the wrong run.** A command for an outdated brief, schedule or run is refused.
- **Accepted isn't obeyed.** A receipt says that Codex took the message. It can't say that the model acted on it.
- **The model can't set the status.** "Patch ready" comes from the worker's own events, never from the text of an answer.

## After a restart

- A task that was due several times while the server was off runs once.
- A run that was cut short is marked interrupted. It isn't repeated, because it may already have done something outside.
- A message that was never confirmed is marked so, and isn't moved to another run.

## Limits

- **An account is not a sandbox.** Codex runs with writes limited to the temporary copy and without network access, but it can still read what its Linux account can read. A Command task has all the rights of that account. Keep production keys off it.
- **The two test cases are only as good as the planner.** A patch that passed can still be wrong. Read it before you use it.
- **One run at a time per account.** A long run delays the next one.
- **It uses your Codex plan or credit.** The attempt limit caps the turns, not the cost of each turn.

## Not built

These are ideas, not features:

- a scheduled task as a member of a ring, or with a card beside your other makers
- Goal and Maker tasks on Claude Code or Antigravity
- answering a permission request of a scheduled run from your Mac or phone
- several editors working on one Goal at the same time

## Where to look

| | |
|---|---|
| The worker and its commands | [`tako-schedule`](../scripts/dedicated/schedule/tako-schedule) |
| Messages, briefs and notes | [`tako_automation.py`](../scripts/dedicated/schedule/tako_automation.py) |
| Goal: plan, compare, confirm | [`tako_goal.py`](../scripts/dedicated/schedule/tako_goal.py) |
| The Codex client and its sandbox | [`tako_codex.py`](../scripts/dedicated/schedule/tako_codex.py) |
| The Mac's side | [`ScheduleClient.swift`](../Sources/Sandtrout/Cloud/ScheduleClient.swift) |

The files keep the name Tako, because installed servers use it. <!-- rebrand:keep: explains the old names -->

Ideas came from [autoresearch](https://github.com/karpathy/autoresearch) (a fixed budget, keep or discard) and [NanoClimb](https://github.com/paradigmxyz/nanoclimb) (a fresh context for each attempt).
