# Security on a server

In one sentence: Sandtrout protects the way to your server and stops makers from approving their own requests by mistake or through its tools, but **all makers on the server run as one Linux user**, so it can't protect one project there from a maker of another.

## Who can read what

| Who | What they can read |
| --- | --- |
| Every maker on the server | All files of the user `user`: every project in `~/work`, `.env` files, the sign-ins of Claude, Codex, `agy` and `gh`, and the service's database with messages and replies |
| The server's administrators, and whoever controls the cloud account or the physical machine | The same, and everything else on the machine |
| Each maker's AI provider | What that maker sends: your prompts, and the code and output it reads |
| A bastion, VPN or cloud tunnel in between | That there is a connection, not what is in it. SSH runs from the Mac to the server |
| Sandtrout's authors | Nothing. There is no Sandtrout account and no server of ours |

## What is protected

**The way to the server**

- Everything goes through SSH. The service opens no network port; its two sockets are files only this Linux user can open.
- Sandtrout compares the server's Ed25519 host key with the one you gave it, on each connection. It never accepts a new or changed key by itself.
- It uses a key of its own, not your SSH agent, and forwards no agent.

**The service**

- Each window, such as your Mac, has a token of its own. The service keeps only its hash. `trout-server client list` shows them, and `trout-server client remove NAME` takes one away.
- Each maker has its own token. It works only on the makers' socket and ends with the maker.
- Makers can't answer permission requests through Sandtrout's tools: their socket has no way to. The windows' socket refuses programs that a maker started.
- A request that is too long to show in full can only be denied from a window.
- Commands and secrets don't travel in SSH's arguments, where other programs could read them.
- The service refuses to store text that looks like a password or key in Naib's memory. That catches common shapes, not all.

**What stays on the Mac**

- Claude's sign-in is never sent. You sign in on the server.
- For makers started without the service, Sandtrout can send a short-lived Codex token and your GitHub sign-in, each only after you said yes. Any program on the server can use them while they are there.

## What is not protected

- **Makers from each other.** Tokens and checks stop mistakes, and one maker posing as another through Sandtrout's tools. They don't stop a program that sets out to get around them: as the same Linux user it can read the database, read another project's files, or press a key in a maker's terminal through tmux, and so approve a request.
- **The server from a maker you gave free rein.** Permission modes belong to Claude, Codex and `agy`. With full access, a maker runs any command without asking.
- **You from code you run.** Tests, build scripts and packages run as `user` too, with the same reach as a maker.
- **Your network from the server.** Makers reach whatever the server reaches.
- **The data on the disk.** The database, its copies and the makers' conversations aren't encrypted by Sandtrout. They hold prompts and replies. Use the provider's disk encryption, and keep copies private.
- **Against a stolen Mac.** Sandtrout's SSH key has no passphrase, so that it can reconnect alone. Use FileVault. If the Mac is lost, take the key out of `/home/user/.ssh/authorized_keys` and run `trout-server client remove mac`.

## What follows from that

1. **One server for work that may mix.** If two projects or clients must stay apart, give each a server. Sandtrout connects to one server per Mac, so the other one needs another Mac or no Sandtrout.
2. **No administrator rights for `user`.** Not in `sudo`, `docker`, `lxd` or `libvirt`.
3. **No production secrets on the server.** Use test keys. Let something else deploy, after your review.
4. **Narrow GitHub access.** The sign-in you make with `gh auth login` can reach everything your account can. For less, use an account or a fine-grained token that covers only the repositories you work on there, and protect your main branch.
5. **Close the network.** SSH only from where you are, and no way from the server to systems a maker shouldn't touch. See [firewall rules](private-network.md#firewall-rules).
6. **Install updates.** Ubuntu's own with `sudo apt-get upgrade`, and [Sandtrout's service and tools](own-server.md#update).
7. **Keep a copy elsewhere.** Push your work. The service's daily copies are on the same disk.

A second Linux user for the service would close part of the first gap. It isn't built.

## How long things are kept

The service keeps finished messages, requests and replies for 30 days, and closed makers for 90. The conversations of Claude, Codex and `agy` are in their own folders in the home folder, and those programs decide how long.

## Report a problem

Please don't open a public issue for a security problem. [SECURITY.md](../../SECURITY.md) says how to reach us.
