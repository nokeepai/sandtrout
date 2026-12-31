# Run makers on a rented cloud server

This is a Linux virtual machine from any provider. You create it there, then follow [Your own Linux server](own-server.md). Sandtrout has no connection to the provider: it can't create, resize, stop or delete the machine, and it doesn't know what it costs.

## 1. Create the machine

Choose:

- **Image:** Ubuntu Server 24.04 LTS or 26.04 LTS, x86-64 or ARM64.
- **Processor:** on x86-64 it must offer AVX, which Claude Code needs. Some small virtual machines hide it. Step 3 of the server guide checks this.
- **Memory:** at least 4 GB for one Claude Code. Builds, tests and more makers need more on top. Pick a type you can resize later.
- **Disk:** at least 20 GB must be *free* after the system is installed, or the check fails. Projects with large dependencies need much more.
- **SSH key:** your own administrator key, not Sandtrout's. You add Sandtrout's key later.

## 2. Close everything but SSH

In the provider's firewall (security group, firewall rule, network security group), allow incoming TCP port 22 only from your own address, such as `203.0.113.7/32`. Allow nothing else in. Sandtrout needs no other port: makers' web servers reach your Mac through the SSH connection.

If your address changes often, don't open port 22 to the whole internet for that reason. Use the [private network guide](private-network.md) instead.

Leave outgoing traffic open, or use the [list of addresses](private-network.md#outgoing-access) makers need.

## 3. Note the host key

The first connection is the one an attacker could stand in for, so compare the host key with what the provider's own console says.

- **Any provider with a web console:** sign in there and run `ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub`.
- **AWS:** `aws ec2 get-console-output --instance-id i-0123456789abcdef0 --latest --output text`, a few minutes after the first start. Look for `BEGIN SSH HOST KEY FINGERPRINTS` ([AWS docs](https://docs.aws.amazon.com/AWSEC2/latest/UserGuide/connection-prereqs-general.html)).
- **Google Cloud:** `gcloud compute instances get-guest-attributes my-server --query-path="hostkeys/" --zone=ZONE`. This works only if the machine had `enable-guest-attributes=TRUE` in its metadata before its first start ([Google docs](https://docs.cloud.google.com/solutions/connecting-securely)).
- **Azure:** `az vm run-command invoke -g my-group -n my-server --command-id RunShellScript --scripts "ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub"` ([Azure docs](https://learn.microsoft.com/en-us/azure/virtual-machines/linux/run-command)).

Keep the `SHA256:…` fingerprint of the ED25519 key. You compare it in step 1 of the next guide.

## 4. Set it up

Follow [Your own Linux server](own-server.md) from step 1.

## Cost

You pay the provider for as long as the machine exists, also while no maker works. A machine you stop usually still costs its disk, and sometimes its address. Stopping it ends all makers; you can resume their conversations afterwards. Sandtrout shows none of this. Set a budget alert with your provider.

## When you no longer need it

Push or copy what you want to keep, follow [removal](own-server.md#remove-it) for the Mac's side, and delete the machine **and its disks** in the provider's console.
