#!/bin/sh
# Cloud harness for Macs without Xcode (Command Line Tools only). It builds the whole Sandtrout
# target with SwiftPM (libghostty unresolved at link: -undefined dynamic_lookup, never called),
# runs the Cloud and bridge tests, or exercises a disposable personal VM over real SSH.
#   Tests/CloudHarness/run.sh
#   Tests/CloudHarness/run.sh schedule   # disposable local Docker worker, see docs/hosting/scheduled-tasks.md
#   Tests/CloudHarness/run.sh ux   # optional TAKO_CAPTURE_UI=/absolute/output/path
#   Tests/CloudHarness/run.sh phone   # offline handoff and reconnect tests, fake terminals only
#   Tests/CloudHarness/run.sh features /path/to/host.pub /path/to/test-ssh-key
set -eu
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
H="$ROOT/Tests/CloudHarness"
W="${HARNESS_DIR:-${TMPDIR:-/tmp}/tako-cloud-harness}"
mkdir -p "$W/Sources/Sandtrout" "$W/Sources/GhosttyKit" "$W/Sources/XCTest" "$W/Sources/Runner" "$W/Sources/FeaturesLive"
ln -sfn "$ROOT/Sources/Sandtrout" "$W/Sources/Sandtrout/Sandtrout"
ln -sfn "$ROOT/Sources/Shared" "$W/Sources/Sandtrout/Shared"
ln -sfn "$ROOT/Sources/BrowserWire" "$W/Sources/Sandtrout/BrowserWire"
if [ ! -f "$W/Sources/GhosttyKit/ghostty.h" ]; then
  header="${TAKO_GHOSTTY_HEADER:-$ROOT/vendor/ghostty/include/ghostty.h}"
  if [ "${1:-}" = phone ]; then
    if [ ! -f "$header" ]; then
      echo "Set TAKO_GHOSTTY_HEADER to a local copy of Ghostty v1.3.1 include/ghostty.h." >&2
      exit 1
    fi
    cp "$header" "$W/Sources/GhosttyKit/ghostty.h"
  else
    curl -sSf -o "$W/Sources/GhosttyKit/ghostty.h" https://raw.githubusercontent.com/ghostty-org/ghostty/v1.3.1/include/ghostty.h
  fi
fi
# Rewriting an identical module map invalidates every Swift file importing the header.
module="$W/Sources/GhosttyKit/module.modulemap"
definition='module GhosttyKit {
  header "ghostty.h"
  export *
}'
if [ ! -f "$module" ] || [ "$(cat "$module")" != "$definition" ]; then
  printf '%s\n' "$definition" > "$module"
fi
cp -p "$H/XCTestShim.swift" "$W/Sources/XCTest/XCTest.swift"
cp -p "$H/FeaturesLive.swift" "$W/Sources/FeaturesLive/main.swift"

rm -f "$W"/Sources/Runner/*Tests.swift
support="CarrySupport GitFixture MessagingTestSupport"
# Switching suites must drop fixture links that depend on the previous tests.
for name in $support; do
  link="$W/Sources/Runner/$name.swift"
  if [ -L "$link" ]; then rm -f "$link"; fi
done
if [ "${1:-}" = ux ]; then
  export TAKO_CAPTURE_UI="${TAKO_CAPTURE_UI:-$W/native}"
  support="$support BoxManagerTests BoxBootstrapTests"
  tests="AgyTests ChannelAckTests CloudBridgeTests DedicatedHostTests DiffLayoutTests GroupTests MCPToolTableTests MessageDeliveryTests ScheduledTasksTests StewardTests TurnResultTests UIReadoutTests InterfaceSnapshotTests"
elif [ "${1:-}" = phone ]; then
  export TAKO_CAPTURE_UI="${TAKO_CAPTURE_UI:-$W/native}" TAKO_CAPTURE_PHONE=1
  support="MessagingTestSupport"
  tests="ChannelAckTests GroupTests MessageDeliveryTests MessageReceiptTests PhoneModeTests NaibMenuConsentTests InterfaceSnapshotTests"
elif [ "${1:-}" = schedule ]; then
  tests=
  support=
  ln -sfn "$H/ScheduleWireTests.swift" "$W/Sources/Runner/ScheduleWireTests.swift"
else
  tests="DedicatedHostTests DedicatedStartTests ScheduledTasksTests BoxManagerTests CloudTransportTests CloudMoveTests MoveRollbackTests MoveBoxesTests BoxBootstrapTests CloudBridgeTests CloudSafetyTests CloudFastTests CloudSetupTests BridgeTests BoxPortsTests SwarmTests BoxListTests BoxWorkTests ProjectBoxesTests BoxSignInTests CloudSignInsTests CarryEnvTests CarryWorkTests CarryLimitsTests CarrySecretsTests CarrySetupTests GitHubAccessTests ChromeHelperTests"
fi
for t in $tests $support; do
  ln -sfn "$ROOT/Tests/SandtroutTests/$t.swift" "$W/Sources/Runner/$t.swift"
done
cat > "$W/Package.swift" <<PKG
// swift-tools-version:6.0
import PackageDescription
let lookup: [LinkerSetting] = [.unsafeFlags(["-Xlinker", "-undefined", "-Xlinker", "dynamic_lookup"])]
let v5: [SwiftSetting] = [.unsafeFlags(["-swift-version", "5"])]
let package = Package(
  name: "CloudHarness",
  platforms: [.macOS(.v15)],
  dependencies: [.package(path: "$ROOT/Packages/CefSwift")],
  targets: [
    .systemLibrary(name: "GhosttyKit", path: "Sources/GhosttyKit"),
    .target(name: "Sandtrout", dependencies: ["GhosttyKit", .product(name: "CefSwiftUI", package: "CefSwift"), .product(name: "CefKit", package: "CefSwift")],
      exclude: ["Sandtrout/App/Info.plist", "Sandtrout/App/main.swift"],
      swiftSettings: [.unsafeFlags(["-swift-version", "5", "-enable-testing"])]),
    .target(name: "XCTest", swiftSettings: v5),
    .executableTarget(name: "Runner", dependencies: ["Sandtrout", "XCTest"], swiftSettings: v5, linkerSettings: lookup),
    .executableTarget(name: "FeaturesLive", dependencies: ["Sandtrout"], swiftSettings: v5, linkerSettings: lookup),
  ])
PKG
cd "$W"
if [ "${1:-}" = ux ] || [ "${1:-}" = phone ]; then
  set -- "$1"
  for t in $tests; do set -- "$@" "Sources/Runner/$t.swift"; done
  shift
  sh "$H/gen-runner.sh" "$@"
else
  sh "$H/gen-runner.sh" Sources/Runner/*Tests.swift
fi
# Only the live check's driver, for a Mac that can't build them (.github/workflows/app.yml).
if [ "${1:-}" = build ]; then
  exec swift build -j "${SWIFT_JOBS:-3}" --product FeaturesLive
fi
if [ "${1:-}" = features ]; then
  : "${2:?pinned host file}" "${3:?test SSH key path}"
  swift build -j "${SWIFT_JOBS:-3}" --product FeaturesLive
  # Keep the checkout, trust database and user defaults away from the real app.
  mkdir -p "$W/features"
  HT_HOME="$(mktemp -d "$W/features/home.XXXXXX")"
  export HT_HOME XCTestConfigurationFilePath=harness TAKO_CLOUD_TRANSPORT="${TAKO_CLOUD_TRANSPORT:-ssh}"
  exec .build/debug/FeaturesLive "$2" "$3"
fi
# The temporary runner has no editor consuming a Swift index.
if [ "${TAKO_CAPTURE_PHONE:-}" = 1 ]; then
  swift build --disable-index-store -Xswiftc -gnone -j "${SWIFT_JOBS:-2}" --product Runner
else
  swift build --disable-index-store -j "${SWIFT_JOBS:-3}" --product Runner
fi
export HT_HOME="$W/home" XCTestConfigurationFilePath=harness
if [ "${1:-}" = schedule ]; then
  exec python3 -IB "$H/schedule.py"
fi
exec .build/debug/Runner
