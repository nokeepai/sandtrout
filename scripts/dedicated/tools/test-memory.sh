#!/bin/bash
# Tests bootstrap.sh's memory, login and disk checks in a private home, with stand-ins for systemctl
# and loginctl.
# Safe on a guest in use: it installs nothing and asks the real systemd nothing.
set -uo pipefail
here=$(cd "$(dirname "$0")" && pwd)
work=$(mktemp -d); trap 'rm -rf "$work"' EXIT
mkdir -p "$work/bin" "$work/home"
failed=0
expect() { local what=$1; shift; if "$@"; then echo "pass  $what"; else echo "FAIL  $what"; failed=$((failed + 1)); fi; }

# Answers as a user manager does: a changed file counts from the next reload.
cat > "$work/bin/systemctl" <<'EOF'
#!/bin/bash
[ -z "${NO_MANAGER:-}" ] || exit 1
case "$*" in
  *daemon-reload*) echo reload >> "$STATE/calls"; cp "$HOME/.config/systemd/user.conf.d/60-tako-memory.conf" "$STATE/loaded" ;;
  *DefaultOOMPolicy*) if grep -qs '=continue' "$STATE/loaded"; then echo continue; else echo stop; fi ;;
esac
EOF
cat > "$work/bin/loginctl" <<'EOF'
#!/bin/bash
[ -z "${NO_MANAGER:-}" ] || exit 1
case "$*" in
  *enable-linger*) [ -z "${REFUSED:-}" ] || exit 1; echo linger >> "$STATE/calls"; touch "$STATE/lingers" ;;
  *Linger*) if [ -f "$STATE/lingers" ]; then echo yes; else echo no; fi ;;
esac
EOF
cat > "$work/bin/df" <<'EOF'
#!/bin/bash
printf 'Avail\n%s\n' "${FREE_KB:-50000000}"
EOF
chmod +x "$work/bin/"*

# Only the functions: everything between the marks, without the installer around them.
{
  sed -n '/^MEMORY_CONF=/,/^memory_policy()/p' "$here/bootstrap.sh"
  sed -n '/^lingers()/p; /^stay_without_login()/,/^}/p' "$here/bootstrap.sh"
  sed -n '/^check_memory()/,/^}/p; /^check_linger()/,/^}/p; /^check_disk()/,/^}/p' "$here/bootstrap.sh"
} > "$work/part.sh"
part() {
  env HOME="$work/home" STATE="$work" PATH="$work/bin:/usr/bin:/bin" NO_MANAGER="${NO_MANAGER:-}" FREE_KB="${FREE_KB:-}" REFUSED="${REFUSED:-}" bash -euo pipefail -c '
    say() { echo "$*"; }; good() { echo "ok $*"; }; bad() { echo "FAIL $*"; }; note() { echo "note $*"; }
    . "$1"; '"$1" part "$work/part.sh"
}
says() { grep -q -- "$1" <<<"$2"; }

expect "a guest without the setting is wrong" says "^FAIL" "$(part check_memory)"
expect "it is written" says "no longer ends its agent" "$(part keep_agents_alive)"
expect "and loaded" says "^ok" "$(part check_memory)"
expect "again: nothing to say" test -z "$(part keep_agents_alive)"
expect "and nothing reloaded twice" test "$(grep -c reload "$work/calls")" = 1
rm "$work/loaded"
expect "written but not loaded is wrong" says "^FAIL.*daemon-reload" "$(part check_memory)"
expect "without a user manager it is a note" says "^note" "$(NO_MANAGER=1 part check_memory)"
expect "and the installer goes on" says "^on$" "$(NO_MANAGER=1 part 'keep_agents_alive; echo on')"
expect "a guest that stops with the last login is wrong" says "^FAIL.*enable-linger" "$(part check_linger)"
expect "a refusal doesn't end the installer" says "^on$" "$(REFUSED=1 part 'stay_without_login; echo on')"
expect "and is still wrong" says "^FAIL" "$(part check_linger)"
expect "lingering is turned on" says "nobody is signed in" "$(part stay_without_login)"
expect "and seen" says "^ok" "$(part check_linger)"
expect "again: nothing to say" test -z "$(part stay_without_login)"
expect "and nothing set twice" test "$(grep -c linger "$work/calls")" = 1
expect "without loginctl's answer it is a note" says "^note" "$(NO_MANAGER=1 part check_linger)"
expect "room on the disk" says "^ok 50 GB" "$(part check_disk)"
expect "a nearly full disk is wrong" says "^FAIL only 900 MB" "$(FREE_KB=900000 part check_disk)"
[ "$failed" -eq 0 ] && echo "all passed" || { echo "$failed failed"; exit 1; }
