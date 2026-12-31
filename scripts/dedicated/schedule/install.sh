#!/usr/bin/env bash
# Installs the scheduler for one or more accounts of this machine, each with its own worker, queue and home.
# Run it on the server as an administrator, and again to upgrade:
#   sudo ./install.sh ACCOUNT...
set -euo pipefail
PATH=/usr/sbin:/usr/bin:/sbin:/bin
here=$(dirname "$(realpath "$0")")
fail() { echo "tako-schedule: $*" >&2; exit 1; }
[[ $# -ge 1 ]] || fail "usage: install.sh ACCOUNT..."
[[ $EUID == 0 ]] || fail "run as the machine's administrator with sudo"
[[ -d /run/systemd/system && -x /usr/bin/python3 ]] || fail "needs systemd and Python 3 on Ubuntu 24.04"
uids=" "
for account in "$@"; do
    [[ $account =~ ^[a-z][a-z0-9_-]{0,30}$ ]] || fail "invalid Linux user name"
    uid=$(id -u "$account") || fail "$account must already exist"
    [[ $uid -ge 1000 && $uid -lt 65534 ]] || fail "expected a regular, non-root account"
    [[ $uids != *" $uid "* ]] || fail "accounts must have different UIDs"
    uids+="$uid "
    home=$(getent passwd "$account" | cut -d: -f6)
    [[ $home == "/home/$account" && -d $home && ! -L $home ]] || fail "expected /home/$account"
    [[ $(stat -c '%u:%a' "$home") == "$uid:700" ]] || fail "$home must be private and owned by $account"
    [[ ! "$(id -nG "$account")" =~ (^|[[:space:]])(sudo|admin|docker|lxd|libvirt)([[:space:]]|$) ]] || fail "$account must be unprivileged"
done
for module in tako_codex tako_climb tako_goal tako_pages tako_projects tako_discussion tako_automation; do
    install -o root -g root -m 0644 "$here/$module.py" "/usr/local/bin/$module.py"
done
install -o root -g root -m 0644 "$here/../tools/score-pages.cjs" /usr/local/bin/score-pages.cjs
install -o root -g root -m 0755 "$here/tako-schedule" /usr/local/bin/tako-schedule
install -o root -g root -m 0644 "$here/tako-schedule@.service" /etc/systemd/system/tako-schedule@.service
# The workers share the machine's memory evenly, with those installed earlier and not named now. To set other
# limits, add a file to this folder whose name sorts after this one; it wins and is never overwritten.
workers=$({ printf 'tako-schedule@%s.service\n' "$@"
    systemctl list-units --all --plain --no-legend 'tako-schedule@*.service' | awk '{ print $1 }'; } | sort -u | wc -l)
limits=/etc/systemd/system/tako-schedule@.service.d
install -d -o root -g root -m 0755 "$limits"
printf '[Service]\nMemoryHigh=%d%%\nMemoryMax=%d%%\n' $((76 / workers)) $((90 / workers)) >"$limits/10-memory.conf"
chmod 0644 "$limits/10-memory.conf"
systemctl daemon-reload
for account in "$@"; do
    systemctl enable --now "tako-schedule@$account.service"
    systemctl is-active --quiet "tako-schedule@$account.service"
done
echo "Scheduler installed. On upgrades, restart each worker once its current job finishes."
