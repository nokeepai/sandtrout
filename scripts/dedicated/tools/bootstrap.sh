#!/bin/bash
# Installs the tools Tako's agents need on a dedicated guest (Ubuntu 24.04 or 26.04, x86_64 or ARM64):
# Node LTS with npm, pnpm, Codex CLI, Claude Code, and optionally gh and uv. Runs as the guest's
# own user, never as root, and touches nothing outside $HOME but this user's linger setting. It carries no sign-in and asks for
# none: each guest signs in by itself (docs/hosting/tools.md).
#
#   bootstrap.sh [--profile personal|automation] [--with gh,uv]   install or repair, then check
#   bootstrap.sh --check                                          look only, change nothing
#   bootstrap.sh --sign-in-status                                 whether Codex and Claude are signed in
#
# Safe to run again at any time: what is right already is left alone.
# Exit: 0 all right, 1 something is missing or wrong, 2 wrong usage or not a supported guest.
#
# Tako runs commands as `/bin/bash -c` over ssh with $HOME/.local/bin and $HOME/.local/node/bin in
# front of PATH, and no startup file is counted on. So those two folders are the contract: every
# command below is in one of them. .bashrc is neither read nor written.
# shellcheck disable=SC2034  # the pins per architecture are read by name (see pin)
set -euo pipefail

# --- Pins. How to move them: docs/hosting/tools.md, "Moving the versions". --------------------
# Node: SHASUMS256.txt of the release, whose signature was checked against nodejs/release-keys.
NODE_VERSION=26.15.1
NODE_SHA256_x64=382e7f8a496c242fcfa2063d23d7904cb5b0629a6cb059e26548f047511e41ae
NODE_SHA256_arm64=47740c479c839dec174bfffccda8207540211c4d33031759fa168472f2fa6420
# npm packages: the registry's integrity of the package and of the binary it brings along.
PNPM_VERSION=12.31.0
PNPM_SRI=sha512-kM3+6MZe+YIIFSUmk7DKFNFrsVKD+1cp2Cs33DPEb2mg3CU5wMyop/c3paHiCjUdYwYRzggJUE+CTap+NvS50A==
PNPM_SRI_x64=sha512-FbXjzFxWxRxmNgeD6M6/YIHQuA+z3/hyvlPqCvrfe8aN0vekv+QUp7FrutIwqd2iqhOSuZWQHCTulRdCV/Qz6g==
PNPM_SRI_arm64=sha512-zsHXvsTqMDcydOY6DGD4JeNqWJD74IGPk+UodofXCAqBQza1BKnatmJJgoryqP6Mspnc4+cIdGXSlykB4mwbHg==
CODEX_VERSION=0.180.0
CODEX_SRI=sha512-zzTQhaseqFwVMeOSQmZEsNfdB/WfNwntpu2AQ9LBpolgdCPJswsdPSbjqT4e4jzrUjM/bcNyCtzoVEfk3UUNXA==
CODEX_SRI_x64=sha512-J4NDVus5omTCK+onN+a8KFUcXmP2ddc3FB/FPikrGQfIU5eJyMZ/5gu5bvp49+9pbbvx2YwO6VDMqmT+arcyQg==
CODEX_SRI_arm64=sha512-8biBqj5XLrjfB1PKB5/WlZjKUGhQ8koRBVi5CIRwg97ZXlcd039vizJ3gOfr/3z/0sUaI+9Rx8GVEtS+fsQ5sA==
CLAUDE_VERSION=2.1.358
CLAUDE_SRI=sha512-vOhjx8df1dHH0dG1bIX7ww+xQaYmbZYbAgwHYNZzLPq78/iDfGthO9tBUbtu2sSuLacgtzAUTRrjlXWq/KfX6A==
CLAUDE_SRI_x64=sha512-hJzq7K+oWwLZAe6VlpCAvk2WE3ZQKybzSveBE3a+9VD5ICQHkoc+J5wu1aiabJuTafMImHES9i9CQYI6LfF1KA==
CLAUDE_SRI_arm64=sha512-Ygp6cwBQruDgABJMGuNqU9vzBke06TY2XnS6TWr+7LgQfiKSBwqrrTFmKCICdVQRZIw1+Z8OToxAMqvUq+caEg==
# Optional ones: the checksums their GitHub releases publish.
GH_VERSION=2.108.0
GH_SHA256_x64=09e70fd99387e52be0194131aafbac111d3404970ccc0a936f77654bba5f691e
GH_SHA256_arm64=46bb1b078dc84ce817b6a14dc1eeb3e1d7c7e6c16f61a84b73ed8a2f4466df02
UV_VERSION=0.14.0
UV_SHA256_x64=5ef099434875a9c9178db4c6d058b829f9b0619aaf9258ee38dec848acc216b9
UV_SHA256_arm64=8c02faed8eca1fba99194a9ee56c4795ff78d894bb28559cc2898257d7a88fef

# What cloud-init installs, as commands. Without the first group nothing can be installed.
NEEDED="git curl tar xz sha256sum flock timeout"
EXPECTED="tmux jq python3 unzip make gcc g++ mosh-server"
APT="git curl ca-certificates tar xz-utils util-linux coreutils tmux jq python3 unzip build-essential mosh bubblewrap apparmor-profiles"

SYSTEM_PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
# The system's own commands do the work here, whatever the caller's PATH says.
export PATH=$SYSTEM_PATH LC_ALL=C.UTF-8
umask 022

say() { printf '%s\n' "$*"; }
die() { printf 'error: %s\n' "$*" >&2; exit 1; }
refuse() { printf 'error: %s\n' "$*" >&2; exit 2; }

# --- Arguments and the guest ---------------------------------------------------------------------
mode=install profile="" with="" with_given=""
while [ $# -gt 0 ]; do
  case "$1" in
    --check) mode=check ;;
    --sign-in-status) mode=sign-in ;;
    --profile) [ $# -ge 2 ] || refuse "--profile needs personal or automation"; profile=$2; shift ;;
    --with) [ $# -ge 2 ] || refuse "--with needs a list, such as gh,uv"; with=$2 with_given=1; shift ;;
    -h|--help) sed -n '2,18s/^# \{0,1\}//p' "$0"; exit 0 ;;
    *) refuse "unknown argument: $1 (try --help)" ;;
  esac
  shift
done
case "$profile" in ""|personal|automation) ;; *) refuse "--profile is personal or automation, not $profile" ;; esac
for tool in ${with//,/ }; do case "$tool" in gh|uv) ;; *) refuse "--with knows gh and uv, not $tool" ;; esac; done

[ "$(uname -s)" = Linux ] || refuse "this runs on the guest, not on $(uname -s)"
[ "$(id -u)" -ne 0 ] || refuse "run this as the guest's own user, not as root: everything goes into that user's home"
# shellcheck source=/dev/null
os=$(. /etc/os-release 2>/dev/null && printf '%s %s' "${ID:-}" "${VERSION_ID:-}") || os=unknown
case "$os" in "ubuntu 24.04"|"ubuntu 26.04") ;; *) refuse "this is for Ubuntu 24.04 or 26.04; the guest is $os" ;; esac
case "$(uname -m)" in
  x86_64) arch=x64 ;;
  aarch64) arch=arm64 ;;
  *) refuse "no builds for $(uname -m), only x86_64 and aarch64" ;;
esac
# These characters would split PATH or npm's settings.
[[ "${HOME:-}" =~ ^/[A-Za-z0-9._/@+-]+$ ]] || refuse "can't work with the home folder '${HOME:-}'"
[ -O "$HOME" ] && [ -w "$HOME" ] || refuse "$HOME isn't this user's own folder"

BIN=$HOME/.local/bin
NODE_LINK=$HOME/.local/node
LIB=$HOME/.local/lib/node_modules
SHARE=$HOME/.local/share/tako-tools
SETTINGS=$SHARE/settings
NODE_DIR=$SHARE/node-v$NODE_VERSION-linux-$arch
TAKO_PATH=$BIN:$NODE_LINK/bin:$SYSTEM_PATH
SESSION_ENV=$HOME/.config/environment.d/60-tako-tools.conf

# The value for this machine of a pin that has one per architecture.
pin() { local name="$1_$arch"; printf '%s' "${!name}"; }

# What an earlier run was told, so --check and repairs need no arguments.
setting() { [ ! -f "$SETTINGS" ] || sed -n "s/^$1=//p" "$SETTINGS" | tail -n 1; }
old_profile=$(setting profile)
profile=${profile:-${old_profile:-personal}}
[ -n "$with_given" ] || with=$(setting with)
wants() { case ",$with," in *",$1,"*) return 0 ;; *) return 1 ;; esac; }

# --- Running things ------------------------------------------------------------------------------
# Nothing the caller has in its environment (tokens, npm settings, NODE_OPTIONS) reaches a
# download, an install script or a version check; only how to get to the network does.
network=()
for name in http_proxy https_proxy no_proxy HTTP_PROXY HTTPS_PROXY NO_PROXY NODE_EXTRA_CA_CERTS SSL_CERT_FILE; do
  [ -z "${!name:-}" ] || network+=("$name=${!name}")
done
clean() {
  (cd / && env -i HOME="$HOME" USER="$(id -un)" LOGNAME="$(id -un)" LC_ALL=C.UTF-8 PATH="$TAKO_PATH" \
    DISABLE_AUTOUPDATER=1 ${network[@]+"${network[@]}"} "$@")
}

# The version a command prints, or nothing if it doesn't run.
version_of() {
  local out
  out=$(clean timeout 60 "$1" --version 2>/dev/null </dev/null) || return 0
  [[ "$out" =~ ([0-9]+\.[0-9]+\.[0-9]+) ]] && printf '%s' "${BASH_REMATCH[1]}"
  return 0
}

at_least() { [ "$(printf '%s\n%s\n' "$1" "$2" | sort -V | head -n 1)" = "$2" ]; }

# Personal guests may be ahead of the pin (Claude updates itself): never taken back. Automation
# guests run exactly the pin, so that two of them, or the same one next week, behave alike.
right_version() {
  [ -n "$1" ] || return 1
  if [ "$profile" = automation ]; then [ "$1" = "$2" ]; else at_least "$1" "$2"; fi
}
node_is_right() { [ "$(readlink -f "$NODE_LINK")" = "$(readlink -f "$NODE_DIR")" ] && [ "$(version_of "$NODE_LINK/bin/node")" = "$NODE_VERSION" ]; }

# --- Installing ----------------------------------------------------------------------------------
space_checked=""
need_space() {
  [ -z "$space_checked" ] || return 0
  local free
  free=$(df --output=avail -k "$HOME" | tail -n 1)
  [ "$free" -ge 3000000 ] || die "only $((free / 1000)) MB free in $HOME; installing needs 3000 MB for a moment"
  space_checked=1
}

# url, sha256, file
download() {
  need_space
  clean curl --proto '=https' --proto-redir '=https' --tlsv1.2 -fsSL --retry 5 --retry-all-errors \
    --connect-timeout 20 --speed-limit 1000 --speed-time 60 -o "$3" "$1" || die "couldn't download $1"
  printf '%s  %s\n' "$2" "$3" | sha256sum --check --status || die "$1 isn't the file that was pinned (sha256 differs). Nothing of it was installed"
}

install_node() {
  if [ -e "$NODE_LINK" ] && [ ! -L "$NODE_LINK" ]; then
    die "$NODE_LINK is a folder this script didn't make. Move it away and run this again"
  fi
  if node_is_right; then say "node $NODE_VERSION: already there"; return; fi
  if [ "$(version_of "$NODE_DIR/bin/node")" != "$NODE_VERSION" ]; then
    local name=node-v$NODE_VERSION-linux-$arch
    say "node $NODE_VERSION: downloading"
    download "https://nodejs.org/dist/v$NODE_VERSION/$name.tar.xz" "$(pin NODE_SHA256)" "$work/node.tar.xz"
    tar -xJf "$work/node.tar.xz" -C "$work" --no-same-owner || die "couldn't unpack Node"
    [ "$(version_of "$work/$name/bin/node")" = "$NODE_VERSION" ] || die "the downloaded Node doesn't run on this guest"
    rm -rf "$NODE_DIR"
    mv "$work/$name" "$NODE_DIR"
  fi
  # In one step, so that no command finds the link missing. Older versions stay for what still runs on them.
  ln -s "$NODE_DIR" "$work/node-link"
  mv -Tf "$work/node-link" "$NODE_LINK"
  say "node $NODE_VERSION: installed"
}

# Node's own npm, with settings of its own: the user's .npmrc could name another registry or
# hold a token.
run_npm() {
  local command=$1; shift
  clean timeout 1200 "$NODE_LINK/bin/npm" "$command" --userconfig="$work/npmrc" --cache="$work/npm-cache" \
    --registry=https://registry.npmjs.org/ --update-notifier=false "$@"
}

pinned_in_registry() {
  local found
  found=$(run_npm view "$1" dist.integrity) || die "couldn't ask the npm registry about $1"
  [ "$found" = "$2" ] || die "$1 in the npm registry isn't the one that was pinned (integrity differs). It wasn't installed"
}

# command, package, version, integrity, the binary's package@version, its integrity, "scripts" if
# the package's own install script has to run (it puts the binary in place)
install_package() {
  local command=$1 package=$2 version=$3 have link scripts=()
  have=$(version_of "$BIN/$command")
  if right_version "$have" "$version"; then say "$command $have: already there"; return; fi
  if [ -e "$BIN/$command" ] || [ -L "$BIN/$command" ]; then
    link=$(readlink "$BIN/$command" || true)
    [[ "$link" == *"/node_modules/$package/"* ]] \
      || die "$BIN/$command (version: ${have:-none, it fails}) came from another installer. Update it with that, or remove it and run this again"
  fi
  need_space
  say "$command $version: installing${have:+ over $have}"
  pinned_in_registry "$package@$version" "$4"
  pinned_in_registry "$5" "$6"
  # What an npm that was killed leaves behind makes the next one fail.
  rm -rf "$(dirname "$LIB/$package")/.$(basename "$package")-"*
  # npm sees nothing to do when only the binary is missing or broken.
  if [ -z "$have" ] && [ -d "$LIB/$package" ]; then
    run_npm uninstall --global --prefix="$HOME/.local" "$package" >/dev/null || die "couldn't remove the broken $package"
  fi
  [ -n "$have" ] || rm -f "$BIN/$command"
  [ -z "${7:-}" ] || scripts=("--allow-scripts=$package")
  run_npm install --global --prefix="$HOME/.local" --include=optional --no-audit --no-fund \
    --strict-allow-scripts ${scripts[@]+"${scripts[@]}"} "$package@$version" || die "npm couldn't install $package@$version"
  # npm calls it a success when the binary's package couldn't be fetched.
  have=$(version_of "$BIN/$command")
  [ "$have" = "$version" ] || die "$command was installed but doesn't run as $version (it says: ${have:-nothing}). Run this again"
  say "$command $version: installed"
}

# command, version, url, sha256, then the files to take from the archive
install_binaries() {
  local command=$1 version=$2 url=$3 sum=$4 have file; shift 4
  have=$(version_of "$BIN/$command")
  if right_version "$have" "$version"; then say "$command $have: already there"; return; fi
  say "$command $version: downloading"
  download "$url" "$sum" "$work/$command.tar.gz"
  mkdir -p "$work/$command"
  tar -xzf "$work/$command.tar.gz" -C "$work/$command" --strip-components=1 --no-same-owner || die "couldn't unpack $command"
  for file in "$@"; do
    chmod 755 "$work/$command/$file"
    mv -f "$work/$command/$file" "$BIN/$(basename "$file")"
  done
  [ "$(version_of "$BIN/$command")" = "$version" ] || die "$command was installed but doesn't run"
  say "$command $version: installed"
}

# --- PATH where Tako's prefix isn't: login shells (tmux), and systemd user jobs ------------------
BEGIN="# >>> tako tools >>>"
END="# <<< tako tools <<<"
# shellcheck disable=SC2016
BLOCK="$BEGIN"'
case ":$PATH:" in
  *":$HOME/.local/bin:$HOME/.local/node/bin:"*) ;;
  *) PATH="$HOME/.local/bin:$HOME/.local/node/bin:$PATH"; export PATH ;;
esac
'"$END"
# shellcheck disable=SC2016
SESSION_LINE='PATH=${HOME}/.local/bin:${HOME}/.local/node/bin:${PATH}'

block_of() { [ ! -f "$1" ] || awk -v b="$BEGIN" -v e="$END" '$0 == b { on = 1 } on { print } $0 == e { on = 0 }' "$1"; }

# Bash reads only the first of these when it logs in; .profile also serves sh.
login_files() {
  printf '%s\n' "$HOME/.profile"
  local file
  for file in "$HOME/.bash_profile" "$HOME/.bash_login"; do
    if [ -f "$file" ]; then printf '%s\n' "$file"; return; fi
  done
}

write_block() {
  [ "$(block_of "$1")" != "$BLOCK" ] || return 0
  if [ -f "$1" ]; then
    [ "$(grep -cxF "$BEGIN" "$1")" = "$(grep -cxF "$END" "$1")" ] || die "$1 has half of the block '$BEGIN'. Remove it and run this again"
    awk -v b="$BEGIN" -v e="$END" '$0 == b { on = 1 } !on { print } $0 == e { on = 0 }' "$1" > "$work/profile"
  else
    : > "$work/profile"
  fi
  printf '%s\n' "$BLOCK" >> "$work/profile"
  # Written through, so that a link into a dotfiles folder and the file's mode stay.
  cat "$work/profile" > "$1"
  say "PATH: added to $1"
}

npm_prefix() { [ ! -f "$HOME/.npmrc" ] || sed -n 's/^[[:space:]]*prefix[[:space:]]*=[[:space:]]*//p' "$HOME/.npmrc" | tail -n 1; }

write_paths() {
  local file
  while IFS= read -r file; do write_block "$file"; done < <(login_files)
  if [ "$(cat "$SESSION_ENV" 2>/dev/null)" != "$SESSION_LINE" ]; then
    mkdir -p "$(dirname "$SESSION_ENV")"
    printf '%s\n' "$SESSION_LINE" > "$SESSION_ENV"
    say "PATH: written for systemd user jobs (from the user manager's next start)"
  fi
  # So that `npm install -g`, and Claude's own updates through it, land beside these tools and
  # outlive a new Node. A prefix the user chose stays.
  if [ -z "$(npm_prefix)" ]; then
    [ -e "$HOME/.npmrc" ] || (umask 077; : > "$HOME/.npmrc")
    [ -z "$(tail -c 1 "$HOME/.npmrc")" ] || printf '\n' >> "$HOME/.npmrc"
    printf 'prefix=%s\n' "$HOME/.local" >> "$HOME/.npmrc"
    say "npm: global packages go to ~/.local"
  fi
}

# tmux gives every pane a systemd scope of its own, and systemd ends a whole scope once Linux has
# killed one process in it for memory: a test that grew too big took its agent along. With this
# only the test ends, and the agent is there to say so.
MEMORY_CONF=$HOME/.config/systemd/user.conf.d/60-tako-memory.conf
MEMORY_LINES='[Manager]
DefaultOOMPolicy=continue'

keep_agents_alive() {
  if [ "$(cat "$MEMORY_CONF" 2>/dev/null)" != "$MEMORY_LINES" ]; then
    mkdir -p "$(dirname "$MEMORY_CONF")"
    printf '%s\n' "$MEMORY_LINES" > "$MEMORY_CONF"
    say "memory: a command that runs out of it no longer ends its agent"
  fi
  # Counts for running agents too, and stops nothing. Without a user manager, its next start reads it.
  [ "$(memory_policy)" = continue ] || user_manager daemon-reload || true
}

user_manager() { XDG_RUNTIME_DIR=${XDG_RUNTIME_DIR:-/run/user/$(id -u)} timeout 20 systemctl --user "$@" 2>/dev/null; }
memory_policy() { user_manager show -p DefaultOOMPolicy --value || true; }

# Without lingering, systemd stops this user's manager soon after the last login ends: every Mac
# asleep or offline. The agents' scopes belong to that manager.
lingers() { timeout 20 loginctl show-user "$(id -un)" -p Linger --value 2>/dev/null || true; }

stay_without_login() {
  [ "$(lingers)" != yes ] || return 0
  if timeout 20 loginctl --no-ask-password enable-linger 2>/dev/null; then say "logins: agents go on when nobody is signed in"; fi
}

# Automation guests: Claude doesn't replace itself under a running job. $1 is on or off.
claude_updates() {
  clean "$NODE_LINK/bin/node" - "$HOME/.claude/settings.json" "$1" <<'JS' || die "couldn't change ~/.claude/settings.json (is it valid JSON?)"
const fs = require('node:fs'), path = require('node:path')
let [file, wanted] = process.argv.slice(2)
if (fs.existsSync(file)) file = fs.realpathSync(file)
const text = fs.existsSync(file) ? fs.readFileSync(file, 'utf8') : ''
const settings = text.trim() ? JSON.parse(text) : {}
const env = { ...settings.env }
if (wanted === 'off') env.DISABLE_AUTOUPDATER = '1'
else delete env.DISABLE_AUTOUPDATER
if (env.DISABLE_AUTOUPDATER === settings.env?.DISABLE_AUTOUPDATER) process.exit(0)
settings.env = env
fs.mkdirSync(path.dirname(file), { recursive: true, mode: 0o700 })
const mode = text ? fs.statSync(file).mode & 0o777 : 0o600
fs.writeFileSync(file + '.tako-new', JSON.stringify(settings, null, 2) + '\n', { mode })
fs.renameSync(file + '.tako-new', file)
console.log(`claude: its own updates are ${wanted}`)
JS
}

# --- Checking: reads and runs `--version`, changes nothing ---------------------------------------
wrong=0
good() { printf 'ok    %s\n' "$*"; }
bad() { printf 'FAIL  %s\n' "$*"; wrong=$((wrong + 1)); }
note() { printf 'note  %s\n' "$*"; }

check_version() {
  local have
  have=$(version_of "$BIN/$1")
  if right_version "$have" "$2"; then good "$1 $have"
  elif [ -z "$have" ]; then bad "$1: missing or doesn't run (want $2)"
  else bad "$1 is $have, want $2"; fi
}

# As Tako calls it (`direct`), and in a login shell that starts with the system's PATH (`login`).
found_as() {
  if [ "$1" = direct ]; then clean /bin/bash -c "command -v $2" 2>/dev/null
  else clean env PATH="$SYSTEM_PATH" /bin/bash -lc "command -v $2" 2>/dev/null </dev/null | tail -n 1; fi || true
}

check_paths() {
  local how tool found lost file commands="node npm npx pnpm codex claude"
  ! wants gh || commands="$commands gh"
  ! wants uv || commands="$commands uv uvx"
  for how in direct login; do
    lost=""
    for tool in $commands; do
      found=$(found_as $how "$tool")
      case "$found" in "$BIN/$tool"|"$NODE_LINK/bin/$tool") ;; *) lost="$lost $tool(${found:-not found})" ;; esac
    done
    case "$how" in direct) how="bash -c with Tako's PATH, no startup files" ;; login) how="login shell" ;; esac
    if [ -z "$lost" ]; then good "$how finds every tool"; else bad "$how:$lost"; fi
  done
  while IFS= read -r file; do
    [ "$(block_of "$file")" = "$BLOCK" ] || bad "PATH isn't set in $file"
  done < <(login_files)
  if [ "$(cat "$SESSION_ENV" 2>/dev/null)" = "$SESSION_LINE" ]; then good "PATH for systemd user jobs"; else bad "PATH for systemd user jobs: $SESSION_ENV"; fi
  if [ "$(npm_prefix)" = "$HOME/.local" ]; then good "npm install -g goes to ~/.local"
  else note "npm install -g goes to '$(npm_prefix)', as ~/.npmrc says, not to ~/.local"; fi
}

# Codex's sandbox (and Claude's, where it is on) is bubblewrap, which Ubuntu 24.04 stops from making
# user namespaces until root loads its AppArmor profile. A test container has rules of its own.
check_sandbox() {
  local report=bad why
  ! systemd-detect-virt --container --quiet 2>/dev/null || report=note
  if ! command -v bwrap >/dev/null 2>&1; then why="bubblewrap isn't installed"
  elif clean timeout 20 bwrap --ro-bind / / --unshare-user --unshare-pid --unshare-net --proc /proc /bin/true >/dev/null 2>&1; then
    good "agents' commands can be sandboxed"; return
  else why="bubblewrap can't make a user namespace here"; fi
  $report "$why, so Codex can't sandbox commands. Needs root, see docs/hosting/tools.md, \"What root prepares\""
}

check_memory() {
  if [ "$(cat "$MEMORY_CONF" 2>/dev/null)" != "$MEMORY_LINES" ]; then bad "a command that runs out of memory ends its whole agent: $MEMORY_CONF"; return; fi
  case "$(memory_policy)" in
    continue) good "a command that runs out of memory doesn't end its agent" ;;
    "") note "the memory setting counts from this user's next login (no systemd user manager answers)" ;;
    *) bad "the memory setting isn't loaded: systemctl --user daemon-reload" ;;
  esac
}

check_linger() {
  case "$(lingers)" in
    yes) good "agents go on when nobody is signed in" ;;
    "") note "can't tell whether agents go on when nobody is signed in (no answer from loginctl)" ;;
    *) bad "agents may stop when nobody is signed in. Run: loginctl enable-linger (or as root: loginctl enable-linger $(id -un))" ;;
  esac
}

# A full disk breaks clones, commits and the conversations agents keep.
check_disk() {
  local free
  free=$(df --output=avail -k "$HOME" | tail -n 1)
  if [ "$free" -ge 20000000 ]; then good "$((free / 1000000)) GB of disk free"
  else bad "only $((free / 1000)) MB of disk free: agents need about 20 GB of room for clones and builds"; fi
}

check() {
  local command missing="" off
  say "guest: $os $arch, profile $profile${with:+, with $with}"
  for command in $NEEDED $EXPECTED; do command -v "$command" >/dev/null 2>&1 || missing="$missing $command"; done
  if [ -z "$missing" ]; then good "system packages"; else bad "system packages: no$missing. As root: apt-get install -y $APT"; fi
  # Claude's x64 binary needs AVX, which a VM only has when its CPU model passes it on.
  if [ "$arch" = x64 ] && ! grep -qw avx /proc/cpuinfo; then bad "this VM's CPU has no AVX, which Claude Code needs. Give the VM the host's CPU model"; fi
  if node_is_right; then good "node $NODE_VERSION, npm $(version_of "$NODE_LINK/bin/npm")"; else bad "node: want $NODE_VERSION at $NODE_LINK"; fi
  check_version pnpm "$PNPM_VERSION"
  check_version codex "$CODEX_VERSION"
  check_version claude "$CLAUDE_VERSION"
  ! wants gh || check_version gh "$GH_VERSION"
  ! wants uv || check_version uv "$UV_VERSION"
  check_paths
  check_sandbox
  check_memory
  check_linger
  check_disk
  if [ "$profile" = automation ]; then
    off=$(jq -r '.env.DISABLE_AUTOUPDATER // empty' "$HOME/.claude/settings.json" 2>/dev/null || true)
    if [ -n "$off" ] && [ "$off" != 0 ]; then good "Claude's own updates are off"; else bad "Claude's own updates are on"; fi
  fi
  if [ "$wrong" -eq 0 ]; then say "all right"; else say "$wrong wrong"; return 1; fi
}

# Only what the CLIs answer by their exit code; what they print names the account.
sign_in_status() {
  local code all=0
  code=0; PATH=$TAKO_PATH timeout 60 "$BIN/codex" login status >/dev/null 2>&1 </dev/null || code=$?
  case $code in 0) say "codex: signed in" ;; 1) all=1; say "codex: not signed in. On this guest: codex login --device-auth" ;; *) all=1; say "codex: no answer (exit $code)" ;; esac
  code=0; PATH=$TAKO_PATH timeout 60 "$BIN/claude" auth status >/dev/null 2>&1 </dev/null || code=$?
  case $code in 0) say "claude: signed in" ;; 1) all=1; say "claude: not signed in. On this guest: claude auth login" ;; *) all=1; say "claude: no answer (exit $code)" ;; esac
  return $all
}

install_all() {
  local command missing=""
  for command in $NEEDED; do command -v "$command" >/dev/null 2>&1 || missing="$missing $command"; done
  [ -z "$missing" ] || die "the guest lacks:$missing. Wait for cloud-init (cloud-init status --wait), or as root: apt-get install -y $APT"
  mkdir -p "$BIN" "$LIB" "$SHARE"
  exec 9>"$SHARE/lock"
  flock -n 9 || { say "waiting for another run of this script"; flock -w 1800 9 || die "another run has held the lock for 30 minutes"; }
  # Beside the tools, not in /tmp: moves stay on one disk, and /tmp may be small. Holding the
  # lock, anything here is left from a run that was killed.
  rm -rf "$SHARE"/tmp.*
  work=$(mktemp -d "$SHARE/tmp.XXXXXX")
  trap 'rm -rf "$work"' EXIT
  trap 'exit 130' INT TERM HUP
  : > "$work/npmrc"
  printf 'profile=%s\nwith=%s\n' "$profile" "$with" > "$work/settings"
  mv -f "$work/settings" "$SETTINGS"

  install_node
  install_package pnpm pnpm "$PNPM_VERSION" "$PNPM_SRI" "@pnpm/exe.linux-$arch@$PNPM_VERSION" "$(pin PNPM_SRI)" scripts
  install_package codex @openai/codex "$CODEX_VERSION" "$CODEX_SRI" "@openai/codex@$CODEX_VERSION-linux-$arch" "$(pin CODEX_SRI)"
  install_package claude @anthropic-ai/claude-code "$CLAUDE_VERSION" "$CLAUDE_SRI" "@anthropic-ai/claude-code-linux-$arch@$CLAUDE_VERSION" "$(pin CLAUDE_SRI)" scripts
  if wants gh; then
    local gh_arch=arm64; [ "$arch" = arm64 ] || gh_arch=amd64
    install_binaries gh "$GH_VERSION" "https://github.com/cli/cli/releases/download/v$GH_VERSION/gh_${GH_VERSION}_linux_$gh_arch.tar.gz" "$(pin GH_SHA256)" bin/gh
  fi
  if wants uv; then
    install_binaries uv "$UV_VERSION" "https://github.com/astral-sh/uv/releases/download/$UV_VERSION/uv-$(uname -m)-unknown-linux-gnu.tar.gz" "$(pin UV_SHA256)" uv uvx
  fi
  write_paths
  keep_agents_alive
  stay_without_login
  if [ "$profile" = automation ]; then claude_updates off
  elif [ "$old_profile" = automation ]; then claude_updates on; fi
  say ""
  check
}

case "$mode" in
  install) install_all ;;
  check) check ;;
  sign-in) sign_in_status ;;
esac
