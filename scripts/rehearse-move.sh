#!/usr/bin/env bash
# Rehearses the move of the data to the app's new name on this Mac's own file system, in a made-up home.
#
#   scripts/rehearse-move.sh
#
# It compiles the real move files with a small program (scripts/rehearse-move.swift) and runs the move there: once
# through, killed with SIGKILL at every step and started again, with a failure at every step, and with every exchange
# of names refused. Each time it compares all files, the conversations as Claude Code looks for them, and a git
# worktree with unsaved work.
#
# Your own home is neither read nor written. On a Mac the program runs in a sandbox that refuses it. The app's own
# tests can't promise that: they run inside the app, under your user.
set -euo pipefail
cd "$(dirname "$0")/.."

sources=()
for name in DataDirectoryMigration CombinedFolders MoveInventory MoveObstacles ClaudeFolders; do
  file=$(find Sources -path "*/App/$name.swift")
  [ -n "$file" ] || { echo "Sources/…/App/$name.swift isn't on this branch: merge the move first." >&2; exit 2; }
  sources+=("$file")
done
sources+=(Sources/Shared/ControlProtocol.swift Sources/Shared/LegacyNames.swift)

work=$(mktemp -d "${TMPDIR:-/tmp}/rehearse-move.XXXXXX")
work=$(cd "$work" && pwd -P)
trap 'rm -rf "$work"' EXIT
mkdir "$work/src" "$work/user" "$work/tmp"
cp scripts/rehearse-move.swift "$work/src/main.swift"

# Two small pieces of files that need the whole app, taken from the source as they are: from the line that matches to
# the closing brace with the same indent.
piece() {
  local file
  file=$(grep -rlE --include='*.swift' "$1" Sources | head -1)
  [ -n "$file" ] || { echo "nothing in Sources matches: $1" >&2; return 1; }
  awk -v start="$1" '
    !on && $0 ~ start { on = 1; match($0, /^ */); indent = RLENGTH; print; if ($0 ~ /[}] *$/) exit; next }
    on { print; match($0, /^ */); if (RLENGTH == indent && $0 ~ /^ *[}]/) exit }' "$file"
}
{
  echo "import Foundation"
  piece '^enum MoveStep'
  echo "enum AgentTranscript {"
  piece 'static func projectFolder[(]_ cwd: String[)]'
  echo "}"
} > "$work/src/Pieces.swift"

real_home=$(cd "$HOME" && pwd -P)
swiftc=(swiftc) git=$(command -v git) guard=()
if [ "$(uname)" = Darwin ]; then
  swiftc=(xcrun swiftc)
  # /usr/bin/git only looks for this one.
  git=$(xcrun -f git)
  profile='(version 1)(allow default)(deny file-read* file-write* (subpath (param "REAL_HOME")))'
  guard=(sandbox-exec -D "REAL_HOME=$real_home" -p "$profile")
  case "$work/" in "$real_home"/*) echo "TMPDIR is inside your home folder; set it to another place." >&2; exit 2 ;; esac
  "${guard[@]}" /usr/bin/true || { echo "The sandbox doesn't start here, so nothing was run." >&2; exit 2; }
  if "${guard[@]}" /bin/ls "$real_home" >/dev/null 2>&1; then
    echo "The sandbox doesn't keep your home folder out, so nothing was run." >&2; exit 2
  fi
  disk=$(df -P "$work" | awk 'NR == 2 { print $1 }')
  echo "· disk: $(mount | grep "^$disk " | head -1)"
  [ "$disk" = "$(df -P "$real_home" | awk 'NR == 2 { print $1 }')" ] || echo "· NOTE: your home folder is on another disk than this rehearsal"
fi

echo "· compiling the real move files"
HOME="$work/user" "${swiftc[@]}" -swift-version 5 -suppress-warnings -module-cache-path "$work/modules" \
  "${sources[@]}" "$work"/src/*.swift -o "$work/rehearse"

echo "· rehearsing"
cd "$work"
env -i HOME="$work/user" CFFIXED_USER_HOME="$work/user" TMPDIR="$work/tmp" PATH=/usr/bin:/bin LANG=en_US.UTF-8 \
  ${LD_LIBRARY_PATH:+LD_LIBRARY_PATH="$LD_LIBRARY_PATH"} \
  ${guard[@]+"${guard[@]}"} "$work/rehearse" all "$work" "$git"
