import Foundation

// rebrand:keep-start: this file is the list of old names

/// Names the app had before: Tako until 2027, and Hyperterm before that. The moves look for them, and paths,
/// links and settings outside the app hold them for good.
///
/// scripts/rebrand.py and scripts/check-names.sh skip this whole file. Every old name that code or a test
/// needs is here, newest first, and nowhere else.
enum LegacyNames {
    /// The data folder in the home folder.
    static let dataFolders = [".tako", ".hyperterm"]
    /// Chromium's download, under ~/Library/Caches.
    static let browserCaches = ["Tako/cef", "Hyperterm/cef"]
    /// Under ~/Library/Application Support.
    static let supportFolders = ["Tako", "Hyperterm"]
    static let apps = ["Tako", "Hyperterm"]
    /// How the app's own notes to agents began. Saved conversations hold them, and they must never pass for the
    /// owner's words.
    static let notePrefixes = ["Tako: ", "Hyperterm: "]

    /// The data folder as the app has always written it where its path stands for this Mac: labels on cloud boxes,
    /// Keychain accounts, names of ssh sockets. It must not follow the folder's new name, or this Mac would no longer
    /// know its own boxes and secrets. A dev build's $HT_HOME stays as it is.
    static func identityPath(home: URL = FileManager.default.homeDirectoryForCurrentUser,
                             environment: [String: String] = ProcessInfo.processInfo.environment) -> String {
        if let own = environment["HT_HOME"], !own.isEmpty { return URL(fileURLWithPath: own, isDirectory: true).path }
        return home.appendingPathComponent(dataFolders[0], isDirectory: true).path
    }
}
// rebrand:keep-end
