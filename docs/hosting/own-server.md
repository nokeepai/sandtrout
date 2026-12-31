# Run makers on your own Linux server

From an empty Ubuntu server to a working maker. You need a terminal on the Mac and Sandtrout's Settings.

The examples use a server at `192.0.2.10`. Replace the address. If the server has no public address, set up the way to it first with the [private network guide](private-network.md).

## You need

- Ubuntu 24.04 or 26.04 on x86-64 (with AVX) or ARM64, with systemd
- an administrator login with `sudo`, here `admin`
- about 4 GB of memory for one Claude Code, more for builds and more makers
- 20 GB of free disk or more
- outgoing HTTPS, see [the addresses](private-network.md#outgoing-access)

Use a server that holds nothing you wouldn't show to every maker. [All of them share one Linux user](security.md).

## 1. Check the host key

On the server's own console (a screen and keyboard, or the provider's web console), run:

```sh
ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub
```

Then connect from the Mac for the first time:

```sh
ssh -o HostKeyAlgorithms=ssh-ed25519 admin@192.0.2.10
```

SSH shows an ED25519 fingerprint and asks whether to continue. Type `yes` only if it is the same `SHA256:…` text. If it differs, stop and find out why.

## 2. Prepare the server

As the administrator, on the server:

```sh
sudo apt-get update
sudo apt-get install -y git curl ca-certificates tar xz-utils util-linux coreutils tmux jq python3 unzip \
  build-essential mosh bubblewrap apparmor-profiles
sudo adduser --disabled-password --gecos "" user
sudo chmod 700 /home/user
```

The name must be `user`: Sandtrout signs in with it and checks for `/home/user`. Don't add this user to `sudo`, `docker`, `lxd` or `libvirt`. Each of them would give every maker full control of the server.

**On Ubuntu 24.04 only**, let Codex put its commands in a sandbox. 26.04 already has this profile.

```sh
sudo install -m 0644 /usr/share/apparmor/extra-profiles/bwrap-userns-restrict /etc/apparmor.d/bwrap-userns-restrict
sudo apparmor_parser -r /etc/apparmor.d/bwrap-userns-restrict
```

**Tell sshd to allow many sessions.** Sandtrout opens several at once, and a lost connection should be noticed soon:

```sh
sudo tee /etc/ssh/sshd_config.d/sandtrout.conf >/dev/null <<'CONF'
ClientAliveInterval 15
ClientAliveCountMax 3
MaxSessions 40
MaxStartups 60:30:200
CONF
sudo sshd -t && sudo systemctl reload ssh
```

If you hardened sshd before, `AllowTcpForwarding` must stay `yes` for `user`. Sandtrout forwards ports in both directions: makers' web servers to the Mac, and makers' browser calls to Sandtrout.

**Add Sandtrout's key.** On the Mac open **Settings › Your server**, press **Make key**, then **Copy public key**. On the server, paste it between the quotes:

```sh
KEY='ssh-ed25519 AAAA…'
sudo install -d -m 0700 -o user -g user /home/user/.ssh
echo "$KEY" | sudo tee -a /home/user/.ssh/authorized_keys >/dev/null
sudo chown user:user /home/user/.ssh/authorized_keys
sudo chmod 600 /home/user/.ssh/authorized_keys
```

The private key stays on the Mac at `~/.ssh/tako_vm_ed25519`. It has no passphrase, so that Sandtrout can reconnect by itself. Whoever has your unlocked Mac or its disk can use it: turn on FileVault.

**Print the line for Sandtrout**, still on the server and with its real address:

```sh
echo "192.0.2.10:22 $(cut -d' ' -f1,2 /etc/ssh/ssh_host_ed25519_key.pub)"
```

Keep that line for step 5. Close this session.

## 3. Install the tools

From here on, sign in **as `user`**, from the Mac:

```sh
ssh -i ~/.ssh/tako_vm_ed25519 -o IdentitiesOnly=yes user@192.0.2.10
```

Don't use `sudo -u user` or `su` instead: `systemctl --user` doesn't work in such a shell.

```sh
git clone https://github.com/nokeepai/sandtrout ~/sandtrout
cd ~/sandtrout
bash scripts/dedicated/tools/bootstrap.sh --with gh
```

This installs pinned versions of Node, pnpm, Codex, Claude Code and GitHub's `gh` in your home folder, without root. It ends with a list of checks and `all right`. A line with `FAIL` says what to do; fix it and run the script again. [More about the tools](tools.md).

Antigravity isn't in the script. If you want it, [install `agy`](https://antigravity.google) yourself so that it is in `~/.local/bin`.

## 4. Install the server service

The service keeps makers, messages, permission requests and scheduled tasks on the server, so they go on without the Mac. Still as `user`, in `~/sandtrout`:

```sh
server/install.sh
~/.local/bin/trout-server setup --git-name "Ada Example" --git-email ada@example.com --on actions
```

- `install.sh` copies this version to `~/.local/share/trout-server` and starts nothing.
- `setup` turns the service on, starts it with the server, and keeps it running while nobody is signed in. The name and email go into the commits makers make.
- `--on actions` lets makers ask you for more, such as a scheduled task, and starts the scheduler. Leave it out if you don't want that. `--on organizer` lets Naib, the maker that organizes the others, run here too. You can run `setup` again at any time to change either.

Sign out and in again, so that your shell finds `trout-server` and the other tools by name.

### Sign in

Sign in on the server, once each, for the CLIs you use:

```sh
claude auth login            # open the link; paste the code if the page shows one
codex login --device-auth    # open the link and type the code
gh auth login                # choose GitHub.com, HTTPS, and yes to signing Git in
```

For Codex, first allow device code sign-in in ChatGPT's security settings, or ask your workspace's administrator ([OpenAI docs](https://learn.chatgpt.com/docs/auth)). `agy` asks when it first starts.

Never copy `~/.codex/auth.json` or `~/.claude/.credentials.json` from the Mac. Two machines on one copy can sign each other out.

### Check

```sh
trout-server doctor
```

Every line should start with `ok`. After `no`, the line says what to run. CLIs you don't use may stay `no`. A Codex version that wasn't tried with Sandtrout is reported too; it may work all the same.

## 5. Connect Sandtrout

1. In **Settings › Your server**, paste the line from step 2 under *Dedicated host* and press **Check and save**. Sandtrout signs in, looks for the tools it needs and saves the host key.
2. Under **Server service**, *Use the service on my server* should say **Connected**.
3. New makers now start on the server. Turn on **Run makers on this Mac** if you want to choose for each.
4. Start a maker in a small GitHub project. The server clones it to `~/work/NAME`.
5. Close Sandtrout, wait a minute and open it again. The maker should still be there, further along.

Sandtrout copies a project from GitHub to the server the first time. Changes on your Mac that you didn't push don't go along, and a copy that is already there isn't updated by itself. Pull in `~/work/NAME`, or ask the maker to.

## Look around on the server

```sh
trout-server status                      # makers, open requests, waiting messages
trout-server answer a3 allow             # answer a request without the Mac
tmux -L tako-brain list-sessions         # the makers' terminals
journalctl --user -u trout-server -n 50  # the service's own log
```

To watch a maker, run `tmux -L tako-brain attach -t =NAME` with a name from that list. `Ctrl-B` then `D` leaves it running.

`trout doctor` on the Mac checks the way to the server and back.

## Update

```sh
cd ~/sandtrout && git pull
server/install.sh
systemctl --user restart trout-server
```

`install.sh` copies the database first when the service runs. Makers go on during the restart. If you use scheduled tasks, also run `systemctl --user restart trout-schedule`, at a time when no task runs: a restart cuts a running task off.

Update the app on the Mac at about the same time. If the two speak different versions of the protocol, Settings says so.

The tools update separately: `bash scripts/dedicated/tools/bootstrap.sh`, while no maker works.

## Go back

```sh
server/install.sh --list
server/install.sh --use 0.1.0-1a2b3c4d5e     # a name from the list
systemctl --user restart trout-server
```

Your data stays as it is. To go back to an older copy of the data as well, stop the service first. What happened since that copy is lost.

```sh
ls ~/.local/state/tako-brain/backups
systemctl --user stop trout-server
trout-server restore ~/.local/state/tako-brain/backups/NAME.db
systemctl --user start trout-server
```

The service makes a copy a day and keeps seven, on the same disk. Copy `~/.local/state/tako-brain/backups` to another machine if you need more than that. It holds prompts and replies, so keep it private.

## Turn it off

- **For a while:** `systemctl --user disable --now trout-server`. Makers go on in tmux, but nothing passes on their messages and requests. `trout-server setup` turns it on again.
- **Scheduled tasks only:** `trout-server setup --off actions`. This also stops one that runs right now.
- **In the app only:** turn off *Use the service on my server*. New makers then start on the server without the service: Sandtrout looks after them from the Mac, and they need it for messages and permissions.

## Remove it

First push what you want to keep. `~/work` holds the projects, and each maker's own copy is in `.claude/worktrees` inside its project.

On the server, as `user`:

```sh
trout-server status                       # stop each maker with: trout-server stop @name
trout-server setup --off actions
systemctl --user disable --now trout-server
tmux -L tako-brain kill-server            # ends any maker that is left
rm ~/.config/systemd/user/{trout-server,trout-schedule,tako-brain,tako-schedule}.service
rm ~/.local/bin/{trout-server,trout-schedule,tako-brain,tako-schedule}
systemctl --user daemon-reload
rm -rf ~/.local/share/trout-server
rm -rf ~/.local/state/tako-brain ~/.tako-schedule     # messages, tasks and their history: gone for good
loginctl disable-linger
```

Some files still carry `tako`, Sandtrout's earlier name.

To remove the tools and sign-ins too, see [Tools on the server](tools.md#remove). If the user has no other purpose, an administrator can delete it with everything in its home: `sudo deluser --remove-home user`.

On the Mac, quit Sandtrout and move `~/.sandtrout/dedicated/host.pub` to the Trash. Settings then offers the field for a server again. If you keep the server for something else, also take Sandtrout's key out of `/home/user/.ssh/authorized_keys`.

## Change the server's address

Settings has no button for this. Quit Sandtrout, move `~/.sandtrout/dedicated/host.pub` to the Trash, open Sandtrout and paste the new line. With the same host key, Sandtrout knows it as the same server.

## When something is wrong

| What you see | What to do |
| --- | --- |
| *Check the VM login (user), Python 3, tmux…* | SSH works. The login isn't `user` with `/home/user`, or a package from step 2 is missing |
| *Check the VM tunnel, host key and authorized SSH key* | Try the `ssh` line from step 3 in a terminal: it says more. Check the address, the port, the firewall and `authorized_keys` |
| *The service isn't installed on your server* | Do step 4 |
| *…is installed on your server but isn't running* | `systemctl --user enable --now trout-server`, then `journalctl --user -u trout-server -n 50` |
| *The service already has a window named mac* | Another Mac uses this server, or this Mac lost its token. If no other Mac uses it: `trout-server client remove mac`, then **Try again** |
| *Failed to connect to … bus* | You came in with `sudo` or `su`. Sign in as `user` over SSH |
| A project *couldn't be copied from GitHub* | `gh auth login` on the server, then `gh auth setup-git` |
| Makers stop when you sign out | `loginctl enable-linger` |
| A maker says it can't reach the browser | The browser is on the Mac. Open Sandtrout there |
