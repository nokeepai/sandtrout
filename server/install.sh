#!/usr/bin/env bash
# Installs this version of the server, and the scheduler it uses, for the current user. Needs no root.
#   install.sh               install this checkout's version. It becomes the current one, and nothing is restarted
#   install.sh --switch      the same where an older version with the old name runs: that one is stopped, this one is
#                            started, and if anything fails everything is put back. Agents go on meanwhile
#   install.sh --use NAME    go back (or forward) to an installed version, also one with the old name
#   install.sh --list        installed versions
set -euo pipefail
umask 022
here=$(dirname "$(realpath "$0")")
source "$here/legacy-names.sh"
base="$HOME/.local/share/trout-server"
old_base="$HOME/.local/share/$old_program"
fail() { echo "trout-server install: $*" >&2; exit 1; }
[[ $EUID != 0 ]] || fail "run it as the user whose agents it will hold, not as root"

would_cross() { /usr/bin/python3 -I -B "$here/switch.py" "$1" --would-cross; }
use() {  # the folder of a version
    if would_cross "$1"; then
        /usr/bin/python3 -I -B "$here/switch.py" "$1" --cross || exit 1
        switched=yes
    else
        /usr/bin/python3 -I -B "$here/switch.py" "$1" || exit 1
        switched=
    fi
    echo "Current version: $(basename "$1")"
}
list() {
    ls "$base/versions" "$old_base/versions" 2>/dev/null || true
    local program; program=$(readlink -f "$HOME/.local/bin/trout-server" || true)
    [[ -n $program ]] || program=$(readlink -f "$HOME/.local/bin/$old_program" || true)
    [[ -n $program ]] && echo "current: $(basename "$(dirname "$(dirname "$program")")")" || echo "current: none"
}

wants_switch=
case "${1:-}" in
    --list) list; exit 0 ;;
    --use) [[ $# == 2 && $2 =~ ^[A-Za-z0-9._-]+$ ]] || fail "usage: install.sh --use NAME"
        if [[ -x $base/versions/$2/bin/trout-server ]]; then use "$base/versions/$2"
        elif [[ -x $old_base/versions/$2/bin/$old_program ]]; then use "$old_base/versions/$2"
        else fail "no installed version $2"; fi
        [[ -n $switched ]] && echo "It runs now, if the one before did." || echo "Now: systemctl --user restart trout-server"
        exit 0 ;;
    --switch) wants_switch=yes ;;
    "") ;;
    *) fail "usage: install.sh [--switch | --use NAME | --list]" ;;
esac

/usr/bin/python3 -c 'import sys, sqlite3; sys.exit(sys.version_info < (3, 12))' || fail "needs Ubuntu's Python 3.12 or newer"
command -v tmux >/dev/null || fail "needs tmux"
kit="$here/../scripts/dedicated"
[[ -f $kit/schedule/$schedule_file ]] || fail "run it from a checkout of the repository; the scheduler is in scripts/dedicated"
name="$(/usr/bin/python3 -I -B "$here/bin/trout-server" version)-$(git -C "$here" rev-parse --short=10 HEAD 2>/dev/null || date +%Y%m%d%H%M%S)"
[[ -z $(git -C "$here" status --porcelain -- . "$kit" 2>/dev/null) ]] || name="$name-changed$(date +%s)"
if [[ ! -d $base/versions/$name ]]; then
    mkdir -p "$base/versions"
    fresh=$(mktemp -d "$base/versions/.new.XXXXXX")
    trap 'rm -rf "$fresh"' EXIT
    cp -R "$here/bin" "$here/trout_server" "$here/systemd" "$here/install.sh" "$here/switch.py" "$here/legacy-names.sh" "$fresh/"
    mkdir "$fresh/schedule"
    cp "$kit"/schedule/$schedule_parts "$kit/schedule/$schedule_file" "$kit/tools/score-pages.cjs" "$fresh/schedule/"
    find "$fresh" -name __pycache__ -prune -exec rm -rf {} +
    /usr/bin/python3 -m compileall -q "$fresh/trout_server" "$fresh/schedule"
    chmod 0755 "$fresh"
    mv -T "$fresh" "$base/versions/$name"
fi
if would_cross "$base/versions/$name" && [[ -z $wants_switch ]]; then
    echo "Installed $name. A version with the old name is still the current one, and nothing was changed for it."
    echo "To switch, with a way back: $here/install.sh --switch"
    exit 0
fi
use "$base/versions/$name"
if [[ -n $switched ]]; then
    echo "It runs now, if the one before did. To go back: $here/install.sh --use NAME, with a name from --list"
elif systemctl --user is-active --quiet trout-server 2>/dev/null; then
    "$HOME/.local/bin/trout-server" backup >/dev/null && echo "Copied the database first."
    echo "Still running the version before. To switch: systemctl --user restart trout-server"
else
    echo "Off. To turn it on: systemctl --user enable --now trout-server"
fi
if [[ -z $switched ]] && systemctl --user is-active --quiet trout-schedule 2>/dev/null; then
    echo "The scheduler still runs the version before. When no task runs: systemctl --user restart trout-schedule"
fi
