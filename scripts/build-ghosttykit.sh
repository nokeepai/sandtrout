#!/bin/sh
# Builds GhosttyKit.xcframework (libghostty, ReleaseFast, arm64) from a pinned Ghostty tag and
# copies it plus Ghostty's version-matched resources (shell integration, terminfo) into the repo.
set -eu

GHOSTTY_TAG="v1.3.1"
GHOSTTY_COMMIT="332b2aefc6e72d363aa93ab6ecfc86eeeeb5ed28"
ZIG_VERSION="0.15.2"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
VENDOR="$ROOT/vendor/ghostty"
PATCH="$ROOT/scripts/ghostty-hidden.patch"

ZIG="$(command -v zig || true)"
[ -x /opt/homebrew/opt/zig@0.15/bin/zig ] && ZIG=/opt/homebrew/opt/zig@0.15/bin/zig
if [ -z "$ZIG" ] || [ "$("$ZIG" version)" != "$ZIG_VERSION" ]; then
  echo "need zig $ZIG_VERSION (brew install zig@0.15)" >&2
  exit 1
fi

if [ ! -d "$VENDOR" ]; then
  git clone --depth 1 --branch "$GHOSTTY_TAG" https://github.com/ghostty-org/ghostty.git "$VENDOR"
fi

(
  cd "$VENDOR"
  if [ "$(git rev-parse HEAD)" != "$GHOSTTY_COMMIT" ] || ! git diff --quiet HEAD; then
    echo "need a clean Ghostty $GHOSTTY_TAG checkout in $VENDOR" >&2
    exit 1
  fi
  # Keep the checkout reusable across builds and patch revisions. A mismatch
  # must fail before Zig runs, even when a previous framework exists.
  git apply --check "$PATCH"
  git apply "$PATCH"
  trap 'git apply --reverse "$PATCH"' EXIT
  "$ZIG" build \
    -Demit-xcframework=true -Dxcframework-target=native \
    -Demit-macos-app=false -Doptimize=ReleaseFast
)

rm -rf "$ROOT/GhosttyKit.xcframework" "$ROOT/Resources/ghostty" "$ROOT/Resources/terminfo"
cp -R "$VENDOR/macos/GhosttyKit.xcframework" "$ROOT/GhosttyKit.xcframework"
mkdir -p "$ROOT/Resources/ghostty"
cp -R "$VENDOR/zig-out/share/ghostty/shell-integration" "$VENDOR/zig-out/share/ghostty/themes" "$ROOT/Resources/ghostty/"
cp -R "$VENDOR/zig-out/share/terminfo" "$ROOT/Resources/terminfo"
cp "$ROOT/Resources/sandtrout-defaults.conf" "$ROOT/Resources/sandtrout-style.conf" "$ROOT/Resources/ghostty/"
echo "GhosttyKit ready"
