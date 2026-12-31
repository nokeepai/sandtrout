# Where your makers run

Makers are the coding agents Sandtrout starts for you: Claude Code, Codex and Antigravity (`agy`). They run in one of two places: on your Mac, or on **one Linux server** that Sandtrout reaches over SSH. That server can be a virtual machine you rent, a machine you own, or one in a private network without a public address.

Sandtrout rents, resizes and bills nothing. You create the server and pay its provider; Sandtrout signs in to it.

## Choose

| | [On this Mac](mac.md) | [A rented cloud server](cloud-server.md) | [Your own Linux server](own-server.md) | [A server in a private network](private-network.md) |
| --- | --- | --- | --- | --- |
| **Good for** | Starting out, Mac and iOS apps, work that needs your own files | Long tasks without owning a machine | A machine you already have | Company rules, or no open port on the internet |
| **When the Mac sleeps** | Makers pause with it | Makers go on | Makers go on | Makers go on |
| **Who can read the code** | You, and the AI provider of each maker for what it sends | The same, and whoever controls the cloud account | The same, and the server's administrators | The same, and the network's and cloud account's administrators |
| **Cost besides your AI plans** | None | The provider's price for the machine, disk and traffic | Power and upkeep | The machine, and often a NAT gateway, a VPN or a bastion |
| **Effort** | Least | A server to create, then the own-server guide | One guide, start to finish | The same, plus a tunnel or VPN |
| **Main limits** | The Mac's memory; stops when it sleeps | Linux only; GitHub projects | Linux only; GitHub projects | The same, and the tunnel must be open for you to see and answer makers |

If you are unsure, start on the Mac: it works right away. You can connect a server later, and makers that already run stay where they are.

## What goes on when the Mac sleeps

With Sandtrout's [server service](own-server.md#4-install-the-server-service) on, these live on the server and go on while the Mac sleeps, is offline or has Sandtrout closed:

- makers and their terminals
- messages between makers, and rings (groups of makers)
- scheduled tasks
- requests for your permission. They wait for you. After nine minutes a request expires and the maker asks in its own terminal instead

These need the Mac awake, with Sandtrout open and connected:

- the browser that makers use, and your own Chrome
- notifications, and answering requests from the app
- makers that run on the Mac, and anything with Xcode

After a server restart, makers are shown as ended. You can resume each one on its conversation.

## What Sandtrout needs from any server

These rules come from the code, and they decide how you set a server up:

- **A Linux user called exactly `user`**, with the home folder `/home/user`. Another name is refused.
- **Ubuntu 24.04 or 26.04**, on x86-64 or ARM64. The tools script accepts nothing else.
- **An IPv4 address or a host name**, and any port. An IPv6 address can't be entered.
- **An Ed25519 host key**, which you give Sandtrout yourself. It never accepts an unknown key.
- **Its own SSH key**, `~/.ssh/tako_vm_ed25519` on the Mac. Your SSH agent and other keys aren't used.
- **`~/.ssh/config` is ignored.** Host aliases, `ProxyJump` and `ProxyCommand` have no effect in the app. The [private network guide](private-network.md) shows what works instead.
- **One server per Mac, and one Mac per server.** A second Mac can't sign in to the same server service under the same name.

## All guides

- [On this Mac](mac.md)
- [A rented cloud server](cloud-server.md)
- [Your own Linux server](own-server.md): the full setup, updating, going back and removal
- [A server in a private network](private-network.md): bastion, Tailscale, WireGuard, AWS, Google Cloud, Azure
- [Security](security.md): what is protected, and what isn't
- [Scheduled tasks](scheduled-tasks.md)
- [Tools on the server](tools.md): versions, sign-ins and checks
- [How the server service works](../server-brain.md), and its [command reference](../../server/README.md)
