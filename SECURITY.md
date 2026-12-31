# Security

## Report a problem

Please report it privately on GitHub: open the [Security tab](https://github.com/nokeepai/sandtrout/security) and choose **Report a vulnerability**. Only the maintainers see it. Don't open a public issue or pull request for it.

Tell us:

- what someone could do with it, and what they need first
- the steps, or a small example
- the commit you built (Sandtrout menu ▸ *About Sandtrout*), your macOS version, and the agent and its version

Leave out real keys, tokens and private code.

This is a small project, so we can't promise a reply time or a reward. We'll tell you whether we could reproduce it, and credit you when the fix is out if you want that.

## Which versions get fixes

Only the newest commit on `main`. There are no older release branches.

## What counts

Sandtrout types into terminals and answers permission requests for you, so these matter most:

- an agent that answers its own or another agent's permission request, or passes for you
- a risky command that is approved automatically
- a message, web page, repository or file name that makes Sandtrout run a command
- a server or box that gets more from your Mac than it should
- a Sandtrout Link friend who can do more than send messages
- a key, token or sign-in that is saved, logged or sent where it shouldn't be

These are known limits, not bugs. The [security model](docs/internals.md#security-model) explains them:

- Sandtrout is not a sandbox. An agent can do whatever its own CLI and your macOS or Linux account let it do.
- A program outside Sandtrout, and anything you run in your own shell, counts as you.
- Sandtrout doesn't protect against other programs that run as the same macOS user. They can read what your agents can read, and could pass for one of them.
- Agents' browsers on your Mac share one set of logins.
- Agents on the same server account can read each other's files.

Problems in Claude Code, Codex, Antigravity, Ghostty or Chromium themselves belong with those projects. If Sandtrout makes one worse, tell us too.
