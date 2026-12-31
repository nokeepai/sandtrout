import Foundation

/// The names other programs know the app by, as they are now. What they were before is in
/// `OutsideNames`, which the rename leaves alone; this file it changes.
enum OurNames {
    /// The MCP server agents on this Mac get, and so the start of its tools' names.
    static let mcpServer = "sandtrout"
    static let toolPrefix = "mcp__\(mcpServer)__"
    /// The start of the names of its Keychain items.
    static let keychainPrefix = "sandtrout-"
}
