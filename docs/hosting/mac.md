# Run makers on this Mac

This works right away, and you can connect a server later. Makers run as programs of your macOS user, in your own folders, with the sign-ins you already have. There is no server and nothing to pay besides your AI plans.

## Set it up

1. Build and install Sandtrout as the [main README](../../README.md#install) says.
2. Install at least one of Claude Code, Codex or Antigravity (`agy`), and sign in to it in a terminal.
3. Start a maker in a small project. Its card should turn to *working* within a few seconds.

## Check it

In a terminal, run `trout doctor` (Sandtrout menu ▸ *Use trout in Your Shell…* sets it up). It says what is missing.

## Good to know

- **Sleep.** Makers pause when the Mac sleeps and go on when it wakes. A request to an AI provider that was cut off may have to be sent again.
- **Memory.** Every maker is a program of its own. When memory runs short, a new maker waits until there is room.
- **Reach.** A maker can do what your macOS user can do, within the permission mode you gave it. For work you don't trust, use a server that holds nothing else.
- **Any folder works.** On a server, a project must come from GitHub or already be there. On the Mac it can be any folder.

## Use both

Once you connect [a server](own-server.md), new makers start there. Turn on **Run makers on this Mac** in **Settings › Your server** to use both. **New makers run on** then sets the default, and *Run new makers in the cloud* in the Run menu gives one project its own place. A project set to the cloud asks for a server if none is connected. Projects that aren't on GitHub always run on the Mac. Sandtrout never switches a maker's place by itself.
