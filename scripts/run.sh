#!/bin/sh
# Build and (re)launch the debug app.
set -e
cd "$(dirname "$0")/.."
# A worktree has no Signing.local.xcconfig (it's ignored): take the main checkout's, so this build
# signs as the same identity and keeps the folder access already allowed.
MAIN=$(dirname "$(git rev-parse --path-format=absolute --git-common-dir)")
if [ ! -f Signing.local.xcconfig ] && [ -f "$MAIN/Signing.local.xcconfig" ]; then
  cp "$MAIN/Signing.local.xcconfig" .
fi
xcodegen generate >/dev/null
xcodebuild -project Sandtrout.xcodeproj -scheme Sandtrout -configuration "${CONFIG:-Debug}" \
  -derivedDataPath build/DerivedData build 2>&1 | grep -E "error:|warning: .*Sandtrout|BUILD (SUCCEEDED|FAILED)" | sort -u
APP="$PWD/build/DerivedData/Build/Products/${CONFIG:-Debug}/Sandtrout.app"
PID=$(pgrep -f "$APP/Contents/MacOS/Sandtrout" || true)
if [ -n "$PID" ]; then kill "$PID"; sleep 1.5; fi
# Debug runs beside the installed app with its own data (~/.sandtrout-dev), so iterating here
# never restarts your real sessions. A dev folder of an earlier name stays where it is: its path is in the labels
# of its boxes, in git's worktree records and in the names of Claude's conversation folders.
DEV="$HOME/.sandtrout-dev"
for OLD in "$HOME/.hyperterm-dev" "$HOME/.tako-dev"; do # rebrand:keep: earlier names of the dev folder
  if [ -d "$OLD" ]; then DEV="$OLD"; fi
done
if [ "${CONFIG:-Debug}" = Debug ]; then open -n --env HT_HOME="$DEV" "$APP"; else open "$APP"; fi
