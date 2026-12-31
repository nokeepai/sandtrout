# Tools on the server

`scripts/dedicated/tools/bootstrap.sh` gives one account on an Ubuntu 24.04 or 26.04 server (x86-64 or ARM64) what Sandtrout's makers need. It runs as that account, needs no root, and writes only in its home. The one exception is its own linger setting, which lets its programs run while nobody is signed in; systemd keeps that in `/var/lib/systemd/linger`.

The [server guide](own-server.md#3-install-the-tools) uses it. This page has the details.

| Tool | Version | Where |
| --- | --- | --- |
| Node LTS ("Lithium") with npm 11.21.3 | 26.15.1 | `~/.local/node`, a link to `~/.local/share/tako-tools/node-v…` |
| pnpm | 12.31.0 | `~/.local/bin` |
| Codex CLI | 0.180.0 | `~/.local/bin` |
| Claude Code | 2.1.358 | `~/.local/bin` |
| gh, uv (only with `--with gh,uv`) | 2.108.0, 0.14.0 | `~/.local/bin` |

pnpm is pinned directly. Node stopped shipping corepack with version 25, so corepack would be one more thing to install and trust.

## What root prepares

These packages. The [server guide](own-server.md#2-prepare-the-server) installs them:

```sh
apt-get install -y git curl ca-certificates tar xz-utils util-linux coreutils tmux jq python3 unzip \
  build-essential mosh bubblewrap apparmor-profiles
```

Codex sandboxes commands with bubblewrap. Ubuntu 26.04 ships the profile it needs in `/etc/apparmor.d`, so skip the first command there. Ubuntu 24.04 doesn't let it make user namespaces until its AppArmor profile is loaded ([Codex docs](https://learn.chatgpt.com/docs/sandboxing)):

```sh
install -m 0644 /usr/share/apparmor/extra-profiles/bwrap-userns-restrict /etc/apparmor.d/bwrap-userns-restrict
apparmor_parser -r /etc/apparmor.d/bwrap-userns-restrict
```

Also:

- An x86-64 server must offer AVX, which Claude Code needs. A virtual machine has it only if its host passes it on (`host-passthrough` in libvirt).
- A maker must outlive a test that runs out of memory. tmux gives each maker a systemd scope, and by default systemd ends the whole scope when Linux kills one process in it. The script sets `DefaultOOMPolicy=continue` for the account and loads it. Reloading applies it to running makers too.
- `--check` fails below 20 GB of free disk.
- Allow 3 GB of free disk per account while installing, and 4 GB of memory for Claude Code.
- Ubuntu's own `nodejs` and `npm` packages aren't needed. If they are there, the pinned ones come first.

## Install

On the server, from a checkout of Sandtrout:

```sh
bash scripts/dedicated/tools/bootstrap.sh --with gh
```

Or from the Mac, without a checkout there. `SERVER` stands for your login, such as `user@192.0.2.10`, with the options you use for it:

```sh
ssh SERVER 'bash -s -- --with gh' < scripts/dedicated/tools/bootstrap.sh
```

It ends with the same report as `--check`. Exit 0 means all right, 1 that something is missing or wrong, 2 wrong usage or an unsupported system. Running it again leaves alone what is right and repairs what isn't. It remembers `--profile` and `--with`.

`--profile` decides who moves the versions:

- **personal** (the default): Claude Code updates itself. A tool newer than the pin is fine and is never taken back.
- **automation**: exactly the pinned versions. `DISABLE_AUTOUPDATER` is set in `~/.claude/settings.json`, so Claude doesn't replace itself under a running job. That file only counts for the default config folder: a session with its own `CLAUDE_CONFIG_DIR` needs `DISABLE_AUTOUPDATER=1` in its environment.

## PATH

Sandtrout runs `/bin/bash -c` over ssh with `~/.local/bin` and `~/.local/node/bin` in front of PATH, and the scheduler's service does the same. Every tool is in one of those two folders, so no startup file is needed. `.bashrc` is never read or written.

For everything else the script also sets PATH in:

- `~/.profile`, and `~/.bash_profile` or `~/.bash_login` if there is one, for login shells such as tmux panes;
- `~/.config/environment.d/60-tako-tools.conf`, for systemd user services. The user manager reads it when it starts.

Two cases need their own PATH: cron jobs (a `PATH=` line in the crontab) and a bare `ssh SERVER codex …` outside Sandtrout (`ssh SERVER 'bash -lc "codex …"'`).

`~/.npmrc` gets `prefix=~/.local` as a full path, unless it has a prefix already. So `npm install -g` lands in `~/.local/bin` and outlives a new Node.

## Sign in on the server

The script carries no sign-in and asks for none. Sign in once per account, on the server. **Never copy `~/.codex/auth.json` or `~/.claude/.credentials.json` from a Mac or between accounts.** They hold refresh tokens, and two machines using one copy can sign each other out.

```sh
ssh -t SERVER 'bash -lc "codex login --device-auth"'   # shows a link and a code for any browser
ssh -t SERVER 'bash -lc "claude auth login"'           # shows a link, then takes the code
ssh SERVER 'bash -s -- --sign-in-status' < scripts/dedicated/tools/bootstrap.sh
```

Codex's device login must first be allowed in ChatGPT's security settings, or by the workspace admin.

For unattended work, use a sign-in made for that account and nothing else:

- **Codex**: OpenAI recommends an API key for automation. On the server: `read -rs KEY; printf '%s' "$KEY" | codex login --with-api-key; unset KEY`. API use is billed separately.
- **Claude**: `claude auth login` works but ends after a while. `claude setup-token` prints a token that lasts a year and holds no refresh token. Make one per account, keep it in a file only that account can read (mode 0600), and have the job's own script load it as `CLAUDE_CODE_OAUTH_TOKEN`. Never put it in a job definition or an argument.

The status command shows only signed in or not, never the account.

## What is checked before it runs

- Node is compared with a sha256 in the script. It comes from the release's `SHASUMS256.txt`, whose signature was verified with key `890C08DB8579162FEE0DF9DB8BEAB4DFCF555EF4`, one of the release keys in Node's README.
- For pnpm, Codex and Claude, the registry's sha512 of the package and of its Linux binary must equal the ones in the script. npm then checks the downloads against the registry's.
- gh and uv are compared with the sha256 their releases publish.
- Only pnpm and Claude may run an install script; it puts their binary in place. Any other package with one stops the install.
- Downloads and install scripts get a clean environment. Tokens, npm settings and `NODE_OPTIONS` of the caller don't reach them.

## Test the script

In a disposable Ubuntu 24.04, as a normal user with the packages above. It downloads about 1 GB, signs in nowhere and starts no maker.

```sh
TAKO_DISPOSABLE_GUEST=1 scripts/dedicated/tools/test-bootstrap.sh
```

It covers a clean install, a second run that changes nothing, repairs, a wrong checksum and the automation profile. In a container the sandbox line is a note, because containers restrict namespaces in their own way. `scripts/dedicated/tools/test-memory.sh` checks the memory, login and disk checks alone, and is safe on a server in use.

A container can't show these, so check them on the real server:

- `--check` says `agents' commands can be sandboxed`.
- After a restart, `--check` is still all right.
- Makers go on when nobody is signed in: close every connection for a few minutes, then look at `trout-server status`.

## Turn the memory rule on where makers already work

`bootstrap.sh` does it. It stops no maker, and none needs a restart: systemd applies the rule to running makers too when it reloads. That was tested on Ubuntu 26.04 with real tmux panes. The script also repairs any tool older than its pin, so run `--check` first. If that names a tool, wait until no maker is working.

```sh
ssh SERVER 'bash -s -- --check' < scripts/dedicated/tools/bootstrap.sh   # before: FAIL for the memory rule only
ssh SERVER 'bash -s' < scripts/dedicated/tools/bootstrap.sh              # ends with "all right"
# Every running maker, by its rule. Expect only "continue":
ssh SERVER 'for s in $(systemctl --user list-units --type=scope --plain --no-legend "tmux-spawn-*" | cut -d" " -f1); do systemctl --user show -p OOMPolicy --value "$s"; done | sort | uniq -c'
```

To undo it, also without stopping a maker:

```sh
ssh SERVER 'rm ~/.config/systemd/user.conf.d/60-tako-memory.conf && systemctl --user daemon-reload'
```

## Moving the versions

Change the pins at the top of the script, run the test, then run the script on each account while no maker is working there: npm replaces a package in place. An older Node folder stays for programs still running on it; delete it from `~/.local/share/tako-tools` later.

```sh
# Node: verify first, then take the two linux-*.tar.xz lines
curl -fsSLO https://nodejs.org/dist/vX.Y.Z/SHASUMS256.txt
curl -fsSLO https://nodejs.org/dist/vX.Y.Z/SHASUMS256.txt.sig
curl -fsSLo nodejs.kbx https://github.com/nodejs/release-keys/raw/HEAD/gpg/pubring.kbx
gpgv --keyring ./nodejs.kbx SHASUMS256.txt.sig SHASUMS256.txt

# npm packages: the package, and its binary for each architecture
npm view pnpm@X dist.integrity;                      npm view @pnpm/exe.linux-x64@X dist.integrity
npm view @openai/codex@X dist.integrity;             npm view @openai/codex@X-linux-x64 dist.integrity
npm view @anthropic-ai/claude-code@X dist.integrity; npm view @anthropic-ai/claude-code-linux-x64@X dist.integrity
```

## Remove

```sh
npm uninstall -g pnpm @openai/codex @anthropic-ai/claude-code
rm -rf ~/.local/node ~/.local/share/tako-tools ~/.config/environment.d/60-tako-tools.conf \
  ~/.config/systemd/user.conf.d/60-tako-memory.conf ~/.local/bin/{gh,uv,uvx}
```

Makers stay when nobody is signed in until you run `loginctl disable-linger`. Then take the `tako tools` block out of `~/.profile` and the prefix line out of `~/.npmrc`. Sign-ins stay until `codex logout` and `claude auth logout`, which come first if you want them gone.
