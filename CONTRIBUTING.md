# Contributing to Sandtrout

Bug reports, ideas and pull requests are welcome. For anything large, open an issue first, so you don't build something that can't be merged.

Found a security problem? Don't open an issue. See [SECURITY.md](SECURITY.md).

## What you need

| To work on | You need |
|---|---|
| The Mac app (`Sources/`) | A Mac with Apple silicon, macOS 15 or later, Xcode 16 or later, Homebrew |
| The server service (`server/`) | Linux with Python 3.12 or later, Git, tmux |
| The scheduler and server scripts (`scripts/dedicated/`) | Python 3 and Git; Linux for all of it |
| The docs | Any editor |

## Build the app

```sh
brew install xcodegen zig@0.15
git clone https://github.com/nokeepai/sandtrout && cd sandtrout
scripts/build-ghosttykit.sh   # once: builds the terminal engine, needs Zig 0.15.2
scripts/run.sh                # builds the debug app and opens it
```

- The first build downloads Chromium (about 130 MB) into `~/Library/Caches/Sandtrout/cef`.
- Our CI builds the terminal engine with Xcode 16, and the app with Xcode 16 and 26. If the engine doesn't build with Xcode 26, select an Xcode 16 for that step: `sudo xcode-select -s /Applications/Xcode_16.app` (use your own path).
- Xcode 26 ships its Metal compiler separately: `xcodebuild -downloadComponent MetalToolchain`.
- The debug app keeps its data in `~/.sandtrout-dev`, so it runs beside an installed Sandtrout without touching it.
- macOS forgets folder permissions each time an unsigned build changes. `scripts/make-signing-cert.sh` makes a local signing certificate once, and they stick.

The Xcode project is generated from `project.yml` and isn't in Git. After you add or remove a file, run `xcodegen generate` (`scripts/run.sh` does it for you).

## Test

On a Mac:

```sh
xcodegen generate
xcodebuild -project Sandtrout.xcodeproj -scheme Sandtrout -derivedDataPath build/DerivedData test
scripts/lint-design.sh        # the interface uses only the sizes and colors in Design.swift
scripts/smoke.sh              # optional: end to end, on a hidden copy with its own data
```

If you run these from a terminal inside Sandtrout, `trout` and `ht` talk to the app you are in. Put `env -u HT_SOCKET -u HT_SESSION_ID -u HT_LABEL` in front to reach a test copy. The scripts do this themselves.

Without a Mac:

```sh
scripts/linux-check.sh        # needs a Swift toolchain: parses every file, runs the design check and the pure-logic tests
scripts/dedicated/test.sh     # the scheduler and server scripts
(cd server && python3 -m unittest discover -s tests)   # the server service, with stand-in CLIs and no model; needs tmux
```

These can't show that the app builds or looks right. Say in your pull request what you couldn't check.

## Send a change

1. Fork the repository and make a branch.
2. Keep it to one subject. Match the code around it, and write comments that say why, not what.
3. Add a test for a bug you fix or a rule you add.
4. Use [conventional commit](https://www.conventionalcommits.org) messages: `feat:`, `fix:`, `refactor:`, `docs:`, `chore:`.
5. Open a pull request. Say what changed, how you checked it and what you didn't. Add a picture if the interface changed.

**Take care here.** Changes to how agents are started, how a caller is identified (`Sources/Sandtrout/IPC`) or what is approved automatically (`Sources/Sandtrout/Model/RiskyRules.swift`) are changes to the security boundary. They need tests, and a sentence on what could go wrong.

**Names you'll meet.** The interface says *maker* for a coding agent, *ring* for a group of them and *Naib* for the one that leads. The code mostly says `agent` and `group`. Some old names (`tako`, `hyperterm`, `kuronami`) are kept on purpose, because saved files or running servers use them. `scripts/rebrand-keep.txt` lists them with the reason, and `scripts/check-names.sh` fails on one that isn't listed. <!-- rebrand:keep: explains the old names -->

[Internals](docs/internals.md) has a map of the code.

## License

Sandtrout is under the [MIT license](LICENSE). By sending a change you agree to publish it under the same license.
