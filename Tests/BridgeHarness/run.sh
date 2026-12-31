#!/bin/sh
# Builds and runs the bridge harness without Xcode: the real HookServer, Bridge, RemoteAgentConfig
# and Shared MCP core, with Stubs.swift standing in for the app's store and handler.
#   Tests/BridgeHarness/run.sh            build ht and the harness, run the checks
#   Tests/BridgeHarness/run.sh serve DIR  keep a bridge up for real clients (see sdk-client.mjs)
set -e
SWIFT_JOBS="${SWIFT_JOBS:-2}"
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
T=${TMPDIR:-/tmp}
OUT=${OUT:-${T%/}/tako-bridge-harness}
mkdir -p "$OUT"
cd "$ROOT"
# CodexAdapter's hook table and trust hash, taken from the source at build time.
python3 - "$ROOT/Sources/Sandtrout/Launch/Agents/CodexAdapter.swift" "$OUT/CodexStub.swift" <<'PY'
import sys
src = open(sys.argv[1]).read()
body = src[src.index("    /// Sandtrout's hooks: event, Codex's key for it"):src.index("    func launchCommand(for spec")]
open(sys.argv[2], "w").write("import CryptoKit\nimport Foundation\n\nstruct CodexAdapter {\n" + body + "}\n")
PY
# AgyAdapter's plugin name and hooks file, the same way.
python3 - "$ROOT/Sources/Sandtrout/Launch/Agents/AgyAdapter.swift" "$OUT/AgyStub.swift" <<'PY'
import sys
src = open(sys.argv[1]).read()
body = src[src.index("    static let pluginName"):src.index("    /// Takes Sandtrout's bin folder off PATH")]
open(sys.argv[2], "w").write("import Foundation\n\nstruct AgyAdapter {\n" + body + "}\n")
PY
# ClaudeAdapter's list of the browser's read-only tools, the same way.
python3 - "$ROOT/Sources/Sandtrout/Launch/Agents/ClaudeAdapter.swift" "$OUT/ClaudeStub.swift" <<'PY'
import sys
src = open(sys.argv[1]).read()
start = src.index("    static let browserReadOnlyTools")
open(sys.argv[2], "w").write("struct ClaudeAdapter {\n" + src[start:src.index("    ]\n", start) + 6] + "}\n")
PY
swiftc -j "$SWIFT_JOBS" -swift-version 5 -parse-as-library -Onone Tests/BridgeHarness/Stubs.swift Tests/BridgeHarness/Harness.swift "$OUT/CodexStub.swift" "$OUT/AgyStub.swift" "$OUT/ClaudeStub.swift" \
  Sources/Shared/*.swift Sources/Sandtrout/IPC/HookServer.swift Sources/Sandtrout/IPC/BrowserPass.swift Sources/Sandtrout/Cloud/HookSecret.swift Sources/Sandtrout/Cloud/CloudRegistry.swift Sources/Sandtrout/Cloud/RemoteHooks.swift Sources/Sandtrout/Cloud/ForwardedPorts.swift Sources/Sandtrout/IPC/Bridge.swift Sources/Sandtrout/IPC/BridgeScope.swift Sources/Sandtrout/IPC/AskChrome.swift Sources/Sandtrout/IPC/RemoteAgentConfig.swift Sources/Sandtrout/IPC/OfflineTools.swift \
  Sources/Sandtrout/IPC/Bridge+Browser.swift Sources/Sandtrout/IPC/CallerWatch.swift Sources/BrowserWire/WireLines.swift \
  $(for f in Reach Proxy Helper Tools Image Agent Server; do echo Sources/Sandtrout/Cloud/Browser/CloudBrowser$f.swift; done) \
  Sources/Sandtrout/Cloud/Browser/DevTools*.swift Sources/Sandtrout/Cloud/Browser/TargetFilter.swift \
  Sources/Sandtrout/Cloud/Browser/Gzip.swift Sources/Sandtrout/Cloud/Browser/RouterAddress.swift \
  -o "$OUT/harness"
if [ "$1" = serve ]; then exec "$OUT/harness" serve "$2"; fi
# What `ht mcp` lists over stdio, without Sandtrout running: the harness checks that the bridge lists the
# same definitions (check 3). There is no comparison with an older ht: the tools have changed since.
swiftc -j "$SWIFT_JOBS" -swift-version 5 -Onone Sources/ht/*.swift Sources/Shared/*.swift -o "$OUT/ht"
printf '%s\n' \
  '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18"}}' \
  '{"jsonrpc":"2.0","method":"notifications/initialized"}' \
  '{"jsonrpc":"2.0","id":2,"method":"tools/list"}' \
  | HT_SOCKET="$OUT/none.sock" HT_LABEL=alpha HT_SESSION_ID=00000000-0000-0000-0000-000000000001 "$OUT/ht" mcp > "$OUT/ht.out"
"$OUT/harness" "$OUT"
