import Foundation

/// What a helper on the Linux server can't do, said when it starts rather than after its first failed
/// build: work that needs Xcode, and files that are only on the Mac.
enum MacOnlyWork {
    /// For the reply to whoever started the helper; nil when nothing points to such work.
    /// `folder` is the project's checkout on this Mac. Reads one folder, so off the main thread.
    static func note(folder: String, task: String) -> String? {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: expandTilde(folder))) ?? []
        let notes = [buildsWithXcode(names, folder: expandTilde(folder)) ? "This project has an Apple app, and the server is Linux: it can't run Xcode, the Simulator or a Mac app. "
                        + "Have it leave such builds to CI or to a maker on the Mac." : nil,
                     macPath(in: task).map { "The task names \($0), which is only on the Mac: the helper can't open it. Send it what it needs from there." }]
        let said = notes.compactMap { $0 }
        return said.isEmpty ? nil : said.joined(separator: "\n")
    }

    static func buildsWithXcode(_ names: [String], folder: String) -> Bool {
        if names.contains(where: { $0.hasSuffix(".xcodeproj") || $0.hasSuffix(".xcworkspace") }) { return true }
        // XcodeGen's file has a common name, so its contents decide.
        guard names.contains("project.yml"), let text = try? String(contentsOfFile: folder + "/project.yml", encoding: .utf8) else { return false }
        return text.range(of: "(?m)^targets:", options: .regularExpression) != nil && text.contains("platform:")
    }

    /// The first path in `task` that can only be on a Mac.
    static func macPath(in task: String) -> String? {
        let pattern = "(?<![\\w/.~-])(?:/Users/[^\\s/]+/|/Applications/|/Volumes/|~/(?:Desktop|Downloads|Documents|Library)/)[^\\s\"'`,;:)]+"
        return task.range(of: pattern, options: .regularExpression).map { String(task[$0].prefix(120)) }
    }
}
