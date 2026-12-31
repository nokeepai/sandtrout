#!/bin/bash
# Tests bootstrap.sh for real, on a guest that can be thrown away: it installs, breaks and repairs
# the tools in this user's home, and moves .bashrc aside. Needs the network (about 1 GB in all),
# no sign-in and no root. Never run it on a guest in use, or on a Mac.
#
#   TAKO_DISPOSABLE_GUEST=1 ./test-bootstrap.sh
set -uo pipefail

[ "${TAKO_DISPOSABLE_GUEST:-}" = 1 ] || { echo "only on a guest that can be thrown away: set TAKO_DISPOSABLE_GUEST=1" >&2; exit 2; }
[ "$(uname -s)" = Linux ] && [ "$(id -u)" -ne 0 ] || { echo "only on the Linux guest, as its own user" >&2; exit 2; }
for kept in .codex/auth.json .claude/.credentials.json .local/node; do
  [ ! -e "$HOME/$kept" ] || { echo "this guest is in use: ~/$kept is there" >&2; exit 2; }
done

here=$(cd "$(dirname "$0")" && pwd)
bootstrap=$here/bootstrap.sh
logs=$(mktemp -d)
failed=0
expect() { # what, then the command that must succeed
  local what=$1; shift
  if "$@"; then echo "pass  $what"; else echo "FAIL  $what"; failed=$((failed + 1)); fi
}
# what, the exit code wanted, then bootstrap's arguments
run() {
  local what=$1 want=$2 code=0; shift 2
  log=$logs/$(printf '%s' "$what" | tr -c 'a-z0-9' '-').log
  bash "$bootstrap" "$@" > "$log" 2>&1 || code=$?
  if [ "$code" = "$want" ]; then echo "pass  $what (exit $code)"; else
    echo "FAIL  $what: exit $code, want $want"; sed 's/^/        /' "$log" | tail -n 25; failed=$((failed + 1))
  fi
}
logged() { grep -q -- "$1" "$log"; }
not() { ! "$@"; }

# As Tako's commands arrive: nothing but PATH, and no startup file.
as_tako() {
  env -i HOME="$HOME" PATH="$HOME/.local/bin:$HOME/.local/node/bin:/usr/local/bin:/usr/bin:/bin" /bin/bash -c "$1"
}
tools_run() { as_tako 'cd / && node --version && npm --version && pnpm --version && codex --version && claude --version' >/dev/null 2>&1; }
# Everything the script owns or edits, with the times files last changed.
state() {
  { find "$HOME/.local/share/tako-tools" "$HOME/.local/bin" "$HOME/.local/lib/node_modules" \
      "$HOME/.local/node" "$HOME/.config/environment.d" -printf '%p %l %s %T@\n' | grep -v '/tako-tools\(/lock\|/settings\)\? '
    sha256sum "$HOME/.profile" "$HOME/.npmrc" "$HOME/.local/share/tako-tools/settings"; } | sort | sha256sum
}

[ ! -f "$HOME/.bashrc" ] || mv "$HOME/.bashrc" "$HOME/.bashrc.aside"

echo "== a clean guest"
run "check before installing" 1 --check
expect "check left nothing behind" test ! -e "$HOME/.local/share/tako-tools"
# Tokens of the caller must reach neither the disk nor an install script.
canary=tako-canary-$RANDOM$RANDOM$RANDOM
CLAUDE_CODE_OAUTH_TOKEN=$canary GH_TOKEN=$canary NPM_TOKEN=$canary npm_config_ignore_scripts=true \
  run "install" 0
expect "the caller's tokens are nowhere on disk" not grep -rqsF "$canary" "$HOME"
expect "no sign-in was made" test ! -e "$HOME/.codex/auth.json" -a ! -e "$HOME/.claude/.credentials.json"
expect "every tool runs with Tako's PATH and no .bashrc" tools_run
expect "npm install -g goes to ~/.local" test "$(as_tako 'cd / && npm prefix -g' 2>/dev/null)" = "$HOME/.local"
expect "no work folder left" test -z "$(find "$HOME/.local/share/tako-tools" -maxdepth 1 -name 'tmp.*')"

echo "== again"
before=$(state)
run "install again" 0
expect "nothing was downloaded" not logged "downloading\|installing"
expect "nothing changed" test "$before" = "$(state)"
run "check" 0 --check
code=0; bash -s -- --check < "$bootstrap" > "$logs/piped.log" 2>&1 || code=$?
expect "and through a pipe, as over ssh" test "$code" = 0
expect "check changed nothing" test "$before" = "$(state)"

echo "== repairs"
ln -sfn /nowhere "$HOME/.local/node"
run "check sees a broken Node link" 1 --check
run "repair the Node link" 0
expect "without a download" not logged downloading
find "$HOME/.local/lib/node_modules/@openai/codex" -type f -name codex -delete
run "check sees Codex without its binary" 1 --check
run "repair Codex" 0
rm -f "$HOME/.local/bin/claude"
run "check sees a missing claude" 1 --check
run "repair Claude" 0
sed -i '/tako tools/,/tako tools/d' "$HOME/.profile"
run "check sees a login shell without PATH" 1 --check
run "repair PATH" 0
expect "one block in .profile" test "$(grep -c '>>> tako tools >>>' "$HOME/.profile")" = 1

echo "== a changed download"
other=$(mktemp -d "$HOME/tako-test-home.XXXXXX")
sed 's/^\(NODE_SHA256_[a-z0-9]*\)=./\1=x/' "$bootstrap" > "$logs/changed.sh"
code=0; HOME=$other bash "$logs/changed.sh" > "$logs/changed.log" 2>&1 || code=$?
expect "a wrong hash stops the install" test "$code" = 1
expect "and says why" grep -q "isn't the file that was pinned" "$logs/changed.log"
expect "and installs nothing" test ! -e "$other/.local/node"
rm -rf "$other"

echo "== automation, with gh and uv"
run "install as automation" 0 --profile automation --with gh,uv
expect "Claude's own updates are off" test "$(jq -r .env.DISABLE_AUTOUPDATER "$HOME/.claude/settings.json")" = 1
run "later runs remember" 0
expect "the profile and tools" logged "profile automation, with gh,uv"
expect "gh and uv run" as_tako 'gh --version >/dev/null && uv --version >/dev/null'
run "not signed in is said, not an error of the tools" 1 --sign-in-status
expect "for both" test "$(grep -c 'not signed in' "$log")" = 2
run "back to personal" 0 --profile personal --with ""

[ ! -f "$HOME/.bashrc.aside" ] || mv "$HOME/.bashrc.aside" "$HOME/.bashrc"
echo
if [ "$failed" -eq 0 ]; then echo "all passed on $(uname -m)"; else echo "$failed failed on $(uname -m); output in $logs"; exit 1; fi
