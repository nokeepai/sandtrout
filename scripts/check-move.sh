#!/usr/bin/env bash
# Looks whether this Mac's data can move to the app's new name, without starting the app and without changing anything.
# It compiles the app's own rules in a temporary folder, so its answer is the one the app would give.
#
#   scripts/check-move.sh [home folder]     another home folder is for tests
#
# Prints agents' names and reasons, never what is in a file. Exit code: 0 the move can go ahead (or there is nothing to
# move), 1 something is in the way, 2 it couldn't look.
set -uo pipefail
home="${1:-$HOME}"
[ -d "$home" ] || { echo "“$home” isn’t a folder."; exit 2; }
home="$(cd "$home" && pwd -P)"
cd "$(dirname "$0")/.." || exit 2

work="$(mktemp -d)" || { echo "No temporary folder could be made."; exit 2; }
trap 'rm -rf "$work"' EXIT
mkdir "$work/code" "$work/home" "$work/swap"

for file in Sources/Shared/{ControlProtocol,LegacyNames}.swift \
            Sources/*/App/{DataDirectoryMigration,MoveInventory,MoveObstacles,ClaudeFolders,CombinedFolders}.swift; do
  cp "$file" "$work/code/" || { echo "“$file” is missing from this checkout."; exit 2; }
done
# Two small pieces of files that need the whole app.
{ echo 'import Foundation'
  awk '/^enum MoveStep/ { on = 1 } on { print } on && /}/ { exit }' Sources/*/App/MoveProgress.swift
  echo 'enum AgentTranscript {'
  sed -n '/static func projectFolder/,/^    }/p' Sources/*/Model/AgentTranscript.swift
  echo '}'; } > "$work/code/Pieces.swift"

cat > "$work/code/main.swift" <<'SWIFT'
import Foundation

let home = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
let swap = URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true)
let claudeVersion = CommandLine.arguments[3]
let fm = FileManager.default

var move = DataDirectoryMigration(home: home)
move.names.folder = ".sandtrout"
move.names.cache = "Sandtrout/cef"
move.names.support = "Sandtrout"
let data = home.appendingPathComponent(move.names.folder)
var isBlocked = false, isBlind = false

func inTheWay(_ words: String) { print("  IN THE WAY: \(words)"); isBlocked = true }
func couldNotLook(_ words: String) { print("  COULDN’T LOOK: \(words)"); isBlind = true }

func describe(_ url: URL) {
    let name = "~/\(url.lastPathComponent)"
    guard let kind = (try? fm.attributesOfItem(atPath: url.path))?[.type] as? FileAttributeType else {
        return print("  \(name): missing")
    }
    guard kind == .typeSymbolicLink else { return print("  \(name): \(kind == .typeDirectory ? "a folder" : "not a folder")") }
    let target = try? fm.destinationOfSymbolicLink(atPath: url.path)
    // Left by a move that stopped just before the exchange. The next one replaces it.
    if target == url.path { return print("  \(name): a link to itself, left by a move that didn’t finish") }
    print("  \(name): a link to \(target ?? "?")")
    if !fm.fileExists(atPath: url.path) { inTheWay("\(name) leads nowhere. Is its disk connected?") }
}

func exchange(_ one: String, _ other: String) -> Int32 {
    #if canImport(Darwin)
    return DataDirectoryMigration.exchangeNames(one, other)
    #else
    // Only for trying this script away from a Mac.
    typealias Rename = @convention(c) (Int32, UnsafePointer<CChar>, Int32, UnsafePointer<CChar>, UInt32) -> Int32
    guard let symbol = dlsym(nil, "renameat2") else { return ENOTSUP }
    return unsafeBitCast(symbol, to: Rename.self)(AT_FDCWD, one, AT_FDCWD, other, 2) == 0 ? 0 : errno
    #endif
}

/// A folder and a link, as in the move, both made here.
func tryExchange() {
    let volume = { (url: URL) in (try? fm.attributesOfItem(atPath: url.path))?[.systemNumber] as? Int }
    guard let own = volume(home), own == volume(swap) else {
        return couldNotLook("the temporary folder is on another disk than the home folder. Set TMPDIR to an empty folder on the same disk.")
    }
    let folder = swap.appendingPathComponent("folder"), link = swap.appendingPathComponent("link")
    do {
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        try fm.createSymbolicLink(atPath: link.path, withDestinationPath: link.path)
    } catch { return couldNotLook(error.localizedDescription) }
    let problem = exchange(folder.path, link.path)
    let isExchanged = (try? fm.attributesOfItem(atPath: link.path))?[.type] as? FileAttributeType == .typeDirectory
    if problem == 0, isExchanged { print("  This disk can exchange two names in one step.") } else {
        inTheWay("this disk can’t exchange two names in one step: \(String(cString: strerror(problem)))")
    }
}

print("Folders")
([move.names.folder] + move.names.oldFolders).forEach { describe(home.appendingPathComponent($0)) }

print("What the app would do")
var source: URL?
switch move.need() {
case .nothing:
    print("  Nothing: there is no older data to move, or it has moved already.")
    source = fm.fileExists(atPath: data.path) ? data : nil
case .move(let from):
    print("  Give ~/\(from.lastPathComponent) the name ~/\(data.lastPathComponent).")
    source = from
case .link(let from, let target):
    print("  Leave the data at \(target.path), where ~/\(from.lastPathComponent) leads, and link ~/\(data.lastPathComponent) to it.")
    source = from
case let other:
    // Not by name: the app may learn new answers, and each of them means that it doesn't simply move.
    let answer = String(describing: other).replacingOccurrences(of: "file://", with: "")
    inTheWay(answer.hasPrefix("both") ? "there is saved work under the old and the new name. The app will ask which one to open." : answer)
    source = move.names.oldFolders.map(home.appendingPathComponent).first { fm.fileExists(atPath: $0.path) }
}
tryExchange()

if let source {
    print("Rights, lists and conversations")
    do {
        let obstacles = source == data ? [] : try MoveObstacles.find(source, data)
        obstacles.forEach(inTheWay)
        if obstacles.isEmpty { print("  Nothing in the way.") }
    } catch { couldNotLook(error.localizedDescription) }
    print("In ~/\(source.lastPathComponent)")
    do { print("  \(try MoveInventory.read(source).summary)") } catch { couldNotLook(error.localizedDescription) }
}

print("Claude Code")
if claudeVersion.isEmpty {
    print("  Not found, so its version couldn’t be compared. The names of its folders were worked out as in \(ClaudeFolders.measuredWith).")
} else if claudeVersion == ClaudeFolders.measuredWith {
    print("  \(claudeVersion), the version its folder names were measured with.")
} else {
    print("  NOTE: \(claudeVersion) is installed. Its folder names were measured with \(ClaudeFolders.measuredWith).")
}

print(isBlind ? "It couldn’t look at everything." : isBlocked ? "The move can’t go ahead yet." : "Nothing is in the way of the move.")
exit(isBlind ? 2 : isBlocked ? 1 : 0)
SWIFT

if ! swiftc -swift-version 5 -module-cache-path "$work/modules" -o "$work/look" "$work"/code/*.swift > "$work/log" 2>&1; then
  grep -E "error|not found" "$work/log" | head -5
  echo "The check couldn’t be compiled. It needs Xcode or its command line tools."
  exit 2
fi
# In an empty home folder of its own: Claude Code may write to its settings, even for this.
version=""
if claude="$(command -v claude)"; then
  version="$(cd "$work/home" && HOME="$work/home" CLAUDE_CONFIG_DIR="$work/home/.claude" DISABLE_AUTOUPDATER=1 "$claude" --version 2>/dev/null \
    < /dev/null | grep -oE '^[0-9]+(\.[0-9]+)+' | head -1)"
fi
"$work/look" "$home" "$work/swap" "$version"
code=$?
# A crash isn't an answer.
[ "$code" -le 2 ] || { echo "The check stopped halfway."; exit 2; }
exit "$code"
