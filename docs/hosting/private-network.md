# Run makers on a server in a private network

For a server without a public address, such as one in a VPC (a cloud's private network), an office or at home. The setup on the server is the same as in [Your own Linux server](own-server.md). This page is about the way there, the firewall, outgoing access and secrets.

## What the app can do

Sandtrout runs plain `ssh` to one IPv4 address or host name and one port, with its own key. **It doesn't read `~/.ssh/config`**, so `ProxyJump`, `ProxyCommand` and host aliases don't work in the app. That leaves two ways:

1. **A VPN.** The Mac gets a route to the server's private address, and you enter that address: `10.0.0.5:22`.
2. **A tunnel on the Mac.** Another program listens on the Mac, here on port 2201, and passes everything on to the server's port 22. You enter `127.0.0.1:2201`.

In both cases the host key is the **server's own**, not that of the bastion or the VPN. Sandtrout checks it end to end, so whatever stands in between can't pose as the server.

While the VPN or tunnel is down, makers on the server go on. You can't see or answer them until it is back, and Sandtrout keeps trying.

| Way | Fits when | Keep in mind |
| --- | --- | --- |
| [Tailscale](#tailscale) | You want the least upkeep | A company in between runs the coordination |
| [WireGuard](#wireguard) | You want to run it all yourself | One UDP port must be reachable |
| [Bastion](#a-bastion-with-ssh) | You already have a jump host | The tunnel must be kept open |
| [AWS](#aws), [Google Cloud](#google-cloud), [Azure](#azure) | The server is there, and access should follow the cloud's own permissions | They end idle or long connections |

**Order of work:** open the VPN or tunnel first, then follow the [server guide](own-server.md) from step 1. Through a tunnel, every `ssh` line there gets `-p 2201` and the address `127.0.0.1`, for example `ssh -p 2201 admin@127.0.0.1`. The line for Sandtrout starts with `127.0.0.1:2201`.

## Tailscale

1. On the server, as administrator, [install it](https://tailscale.com/docs/install/linux) and sign in. If the server can't be reached yet, use its console.

   ```sh
   curl -fsSL https://tailscale.com/install.sh | sh
   sudo tailscale up
   tailscale ip -4
   ```

2. Install Tailscale on the Mac and sign in to the same network.
3. Use the `100.x.y.z` address from step 1 in the server guide and in the line for Sandtrout: `100.64.0.5:22 ssh-ed25519 AAAA…`.

Leave **Tailscale SSH** off (don't use `--ssh`). It takes over port 22 on the Tailscale address and lets people in by [Tailscale's rules](https://tailscale.com/docs/features/tailscale-ssh) instead of by Sandtrout's key.

A device's sign-in to Tailscale runs out, after 180 days in new networks. For a server, turn that off in Tailscale's admin console: Machines, the server's menu, *Disable key expiry* ([docs](https://tailscale.com/docs/features/access-control/key-expiry)).

## WireGuard

A minimal pair with [`wg-quick`](https://man7.org/linux/man-pages/man8/wg-quick.8.html). One side needs a UDP port the other can reach; here that is the server, on 51820. If nothing can reach the server, run WireGuard on a gateway of that network instead and route the server's address through it.

Install it on the server with `sudo apt-get install -y wireguard`. Make a key pair on each side: `umask 077; wg genkey | tee private.key | wg pubkey > public.key`.

On the server, `/etc/wireguard/wg0.conf`:

```ini
[Interface]
Address = 10.8.0.1/24
PrivateKey = SERVER_PRIVATE_KEY
ListenPort = 51820

[Peer]
PublicKey = MAC_PUBLIC_KEY
AllowedIPs = 10.8.0.2/32
```

Start it with `sudo systemctl enable --now wg-quick@wg0`. On the Mac, in the WireGuard app:

```ini
[Interface]
Address = 10.8.0.2/24
PrivateKey = MAC_PRIVATE_KEY

[Peer]
PublicKey = SERVER_PUBLIC_KEY
Endpoint = 192.0.2.10:51820
AllowedIPs = 10.8.0.1/32
PersistentKeepalive = 25
```

Enter `10.8.0.1:22` in Sandtrout. `AllowedIPs` on the Mac sends only this one address through the tunnel.

## A bastion with SSH

A bastion is a machine you can reach, which can reach the server. In a terminal you would use `ProxyJump`. For Sandtrout, open a tunnel through it:

1. Check the bastion's host key as in [step 1 of the server guide](own-server.md#1-check-the-host-key).
2. On the Mac, open the tunnel with your own key for the bastion, and leave it running:

   ```sh
   ssh -N -o ExitOnForwardFailure=yes -o ServerAliveInterval=15 \
     -L 127.0.0.1:2201:10.0.0.5:22 admin@bastion.example.com
   ```

3. Set the server up through it, and enter `127.0.0.1:2201` with the **server's** host key in Sandtrout.

The bastion's sshd must allow TCP forwarding for that login. It never sees Sandtrout's key or the content. To allow the login nothing else, put this before its key in the bastion's `authorized_keys`: `restrict,port-forwarding,permitopen="10.0.0.5:22"`.

### Keep a tunnel open

The tunnel ends with its terminal. To have macOS start it at login and again when it drops, save this as `~/Library/LaunchAgents/com.example.sandtrout-tunnel.plist`:

```xml
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>com.example.sandtrout-tunnel</string>
  <key>ProgramArguments</key><array>
    <string>/usr/bin/ssh</string><string>-N</string>
    <string>-o</string><string>BatchMode=yes</string>
    <string>-o</string><string>ExitOnForwardFailure=yes</string>
    <string>-o</string><string>ServerAliveInterval=15</string>
    <string>-L</string><string>127.0.0.1:2201:10.0.0.5:22</string>
    <string>admin@bastion.example.com</string>
  </array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>ThrottleInterval</key><integer>30</integer>
</dict></plist>
```

```sh
launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/com.example.sandtrout-tunnel.plist
launchctl bootout gui/$(id -u)/com.example.sandtrout-tunnel      # to stop and unload it
```

`BatchMode` means that SSH can't ask for a passphrase, so the key must be in the macOS Keychain or have none. For AWS, Google Cloud or Azure, put their command in `ProgramArguments` instead, with the full path of the program. It works for as long as you are signed in to that cloud on the Mac.

## AWS

**Session Manager** needs no open port at all.

1. The server needs the SSM Agent, which Ubuntu 24.04 images from AWS have, and an instance role with `AmazonSSMManagedInstanceCore` ([requirements](https://docs.aws.amazon.com/systems-manager/latest/userguide/session-manager-prerequisites.html)).
2. It must reach `ssm.REGION.amazonaws.com` and `ssmmessages.REGION.amazonaws.com` on port 443. Without a way to the internet, make [interface endpoints](https://docs.aws.amazon.com/systems-manager/latest/userguide/setup-create-vpc.html) for `com.amazonaws.REGION.ssm` and `com.amazonaws.REGION.ssmmessages`.
3. On the Mac install the AWS CLI and the [Session Manager plugin](https://docs.aws.amazon.com/systems-manager/latest/userguide/install-plugin-macos-overview.html), then run:

   ```sh
   aws ssm start-session --target i-0123456789abcdef0 \
     --document-name AWS-StartPortForwardingSession \
     --parameters '{"portNumber":["22"],"localPortNumber":["2201"]}'
   ```

4. Enter `127.0.0.1:2201` in Sandtrout.

An idle session ends after 20 minutes unless you [change that](https://docs.aws.amazon.com/systems-manager/latest/userguide/session-preferences-timeout.html), up to 60. Sessions to EC2 cost nothing extra. Endpoints and NAT gateways do.

**EC2 Instance Connect Endpoint** is the other way. The server's security group must allow port 22 from the endpoint's group ([docs](https://docs.aws.amazon.com/AWSEC2/latest/UserGuide/eice-security-groups.html)). Each tunnel ends after an hour at most, so Session Manager suits Sandtrout better.

```sh
aws ec2-instance-connect open-tunnel --instance-id i-0123456789abcdef0 --remote-port 22 --local-port 2201
```

## Google Cloud

Identity-Aware Proxy (IAP) needs one firewall rule for Google's own range, and the role `roles/iap.tunnelResourceAccessor` for you ([docs](https://docs.cloud.google.com/iap/docs/using-tcp-forwarding)).

```sh
gcloud compute firewall-rules create allow-ssh-ingress-from-iap \
  --direction=INGRESS --action=allow --rules=tcp:22 --source-ranges=35.235.240.0/20
gcloud compute start-iap-tunnel my-server 22 --local-host-port=localhost:2201 --zone=ZONE
```

If the server isn't in the `default` network, add `--network=NAME` to the rule. Enter `127.0.0.1:2201` in Sandtrout. IAP disconnects after an hour without traffic.

## Azure

Azure Bastion needs the Standard or Premium tier with native client support ([docs](https://learn.microsoft.com/en-us/azure/bastion/native-client)). It is billed by the hour from the moment you deploy it, used or not.

```sh
az network bastion update --name my-bastion --resource-group my-group --enable-tunneling
az network bastion tunnel --name my-bastion --resource-group my-group \
  --target-resource-id VM_RESOURCE_ID --resource-port 22 --port 2201
```

The server's network security group must allow port 22 from the range of `AzureBastionSubnet` ([docs](https://learn.microsoft.com/en-us/azure/bastion/bastion-nsg)). Enter `127.0.0.1:2201` in Sandtrout.

## Firewall rules

| Direction | What | From or to |
| --- | --- | --- |
| In | TCP 22 | Only the VPN's range, the bastion, or the cloud's tunnel service. For AWS Session Manager: nothing |
| In | UDP 51820 | Only with WireGuard on the server itself |
| In | anything else | Closed. Sandtrout's service has no network port, and makers' web servers reach the Mac through SSH |
| Out | TCP 443 | [The addresses below](#outgoing-access), or everywhere |
| Out | DNS and time | Your network's own servers |

Two rules that are easy to forget:

- **Keep the server away from what makers shouldn't reach.** They run commands, so whatever the server can reach, they can: databases, other machines, admin pages. Put it in a subnet of its own and allow only what a project needs.
- **Give the server no powerful cloud role.** Any program on it can ask the cloud's metadata address for the role's credentials. On AWS, the role for Session Manager is enough.

## Outgoing access

Makers need the internet: they talk to their AI provider and fetch code. A server without a public address needs a NAT gateway ([AWS](https://docs.aws.amazon.com/vpc/latest/userguide/vpc-nat-gateway.html), [Google Cloud](https://docs.cloud.google.com/nat/docs/overview), [Azure](https://learn.microsoft.com/en-us/azure/nat-gateway/nat-overview)) or a web proxy. On Azure, networks made with API versions released after 31 March 2026 have no outgoing access by default ([docs](https://learn.microsoft.com/en-us/azure/virtual-network/ip-services/default-outbound-access)).

If you filter by name, allow at least these on port 443:

| For | Addresses |
| --- | --- |
| Claude Code | `api.anthropic.com`, `claude.ai`, `platform.claude.com`, `downloads.claude.ai` ([full list](https://code.claude.com/docs/en/network-config)) |
| Codex | `*.openai.com`, `*.chatgpt.com`, also over WebSocket. We found no list for the CLI alone; this is from [OpenAI's general one](https://help.openai.com/en/articles/9247338) |
| GitHub | `github.com`, `api.github.com`, `codeload.github.com`, `objects.githubusercontent.com`, `release-assets.githubusercontent.com` |
| The tools script | `nodejs.org`, `registry.npmjs.org`, and GitHub |
| Ubuntu's updates | `archive.ubuntu.com` and `security.ubuntu.com`, or `ports.ubuntu.com` on ARM64. Over port 80 unless you changed it, and cloud images may use a mirror of the provider |
| Your projects | Their package registries and services |

**With a web proxy**, makers don't see variables from your shell, because the service starts them with a short, clean environment. Add the proxy to `~/.local/state/tako-brain/config.json`, inside `environment` › `all` beside what `setup` wrote:

```json
{"environment": {"all": {"HTTPS_PROXY": "http://10.0.0.2:3128", "NO_PROXY": "127.0.0.1,localhost"}}}
```

Then run `systemctl --user restart trout-server` and start new makers. Also run `git config --global http.proxy http://10.0.0.2:3128`, for copying projects. Claude Code documents `HTTPS_PROXY`. For Codex we found no clear promise in its docs, so try it before you rely on it.

## Secrets

- **Sign in on the server**, don't copy sign-in files there. See [the server guide](own-server.md#sign-in).
- **Give the server credentials of its own**, with the least they need: a GitHub sign-in for the repositories in use, test keys instead of production ones.
- **Every maker can read everything `user` can read**, including `.env` files of all projects there and the values in `config.json`. A secret store doesn't change that once a maker may fetch from it.
- **Don't forward your SSH agent** to the server. Sandtrout doesn't.
- **No production access.** Let something else deploy, after your review.

More in [Security](security.md).

## Check the way

```sh
nc -z 127.0.0.1 2201 && echo open          # a tunnel; for a VPN use the server's address and 22
ssh -i ~/.ssh/tako_vm_ed25519 -o IdentitiesOnly=yes -p 2201 user@127.0.0.1 'id -un'
```

The second line works once the server has Sandtrout's key. It shows the server's fingerprint the first time: compare it, as in step 1 of the server guide. It should print `user`. Then **Check and save**, or **Test SSH** for a saved server, works in Settings too.
