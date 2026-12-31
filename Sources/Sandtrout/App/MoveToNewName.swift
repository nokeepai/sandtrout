import AppKit
import SwiftUI

/// Runs the move of the data at the first launch under the app's new name: asks the older app to quit, moves, and shows
/// both in a small panel. It returns when the app may start, or ends this app. With nothing to move it shows nothing.
@MainActor
enum MoveToNewName {
    private static let offerKey = "oldAppRemovalOffer", chosenKey = "choseBetweenTwoDataFolders"
    private static var movedThisLaunch = false

    static func runAtLaunch(environment: [String: String] = ProcessInfo.processInfo.environment) {
        // A test host must never move the user's real data, and a dev build's own folder ($HT_HOME) isn't the app's.
        guard environment["XCTestConfigurationFilePath"] == nil, (environment["HT_HOME"] ?? "").isEmpty else { return }
        var migration = DataDirectoryMigration(home: FileManager.default.homeDirectoryForCurrentUser)
        let need = migration.need()
        switch need {
        case .nothing:
            migration.straightenLinks()
            if let missing = migration.finishCheck() { tell("Something is missing after the move", missing) }
        case .unreachable(let link, let target):
            waitForDisk(link: link, target: target)
            return runAtLaunch(environment: environment)
        case .both where UserDefaults.standard.bool(forKey: chosenKey):
            migration.straightenLinks()
        case .move(let old), .link(let old, _), .both(let old):
            migration.settings = Bundle.main.bundleIdentifier.flatMap(UserDefaults.standard.persistentDomain) ?? [:]
            let run = MoveRun(migration: migration, need: need, old: old, oldApp: oldApp)
            movedThisLaunch = run.untilAnswered()
            // Asked once: the user chose what is under the new name already.
            if run.keptNew { UserDefaults.standard.set(true, forKey: chosenKey) }
            if movedThisLaunch, oldApp != nil { UserDefaults.standard.set("due", forKey: offerKey) }
        }
    }

    /// The older app beside this one. It stays there, for the way back, until the user says otherwise.
    static var oldApp: URL? {
        let own = Bundle.main.bundleURL
        let places = [own.deletingLastPathComponent(), URL(fileURLWithPath: "/Applications")]
        return places.flatMap { place in LegacyNames.apps.map { place.appendingPathComponent("\($0).app") } }.first {
            $0.standardizedFileURL != own.standardizedFileURL && Bundle(url: $0)?.bundleIdentifier == Bundle.main.bundleIdentifier
        }
    }

    /// Asked once, at a later launch than the move: by then the user has seen that everything is there.
    static func offerToRemoveOldApp() {
        guard !movedThisLaunch, UserDefaults.standard.string(forKey: offerKey) == "due" else { return }
        UserDefaults.standard.removeObject(forKey: offerKey)
        guard let oldApp else { return }
        let name = oldApp.deletingPathExtension().lastPathComponent
        let alert = NSAlert()
        alert.messageText = "Move \(name) to the Trash?"
        alert.informativeText = "All your work is in Sandtrout now, so you don’t need \(name) any more. Your data isn’t touched."
        alert.addButton(withTitle: "Move to Trash")
        alert.addButton(withTitle: "Keep it")
        if alert.runModal() == .alertFirstButtonReturn { NSWorkspace.shared.recycle([oldApp]) }
    }

    private static func tell(_ title: String, _ text: String) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = text
        alert.runModal()
    }

    /// Returns to look again; quits if the user would rather not.
    private static func waitForDisk(link: URL, target: String) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "Your data is on a disk that isn’t connected"
        alert.informativeText = "Connect it and try again. Sandtrout looks for your data in \(target), because \(link.path) leads there."
        alert.addButton(withTitle: "Try again")
        alert.addButton(withTitle: "Quit")
        if alert.runModal() != .alertFirstButtonReturn { exit(0) }
    }
}

/// One run of the move with its panel.
@MainActor
private final class MoveRun {
    private let migration: DataDirectoryMigration
    private var need: DataDirectoryMigration.Need
    private let old: URL
    private let oldApp: URL?
    private var work: Task<Void, Never>?
    private var isMoved = false
    /// Asked which folder to use, the user took the one that has the new name already.
    private(set) var keptNew = false
    private lazy var progress = MoveProgress(hasOldApp: oldApp != nil) { [weak self] in self?.act(on: $0) }

    init(migration: DataDirectoryMigration, need: DataDirectoryMigration.Need, old: URL, oldApp: URL?) {
        (self.migration, self.need, self.old, self.oldApp) = (migration, need, old, oldApp)
    }

    /// True if the data was moved, false if the app opens it where it is.
    func untilAnswered() -> Bool {
        leaveToOtherCopy()
        let window = NSWindow(contentRect: .zero, styleMask: [.titled, .fullSizeContentView], backing: .buffered, defer: false)
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isReleasedWhenClosed = false
        window.contentViewController = NSHostingController(rootView: MovePanel(progress: progress))
        window.center()
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        if case .both = need { ask() } else { start() }
        NSApp.runModal(for: window)
        window.orderOut(nil)
        return isMoved
    }

    private func ask() { progress.phase = .choose([old, migration.data].map(Self.choice)) }

    private static func choice(_ folder: URL) -> MoveProgress.DataChoice {
        let list = folder.appendingPathComponent(ControlPaths.stateFileName)
        let facts = try? FileManager.default.attributesOfItem(atPath: list.path)
        let summary = (try? MoveInventory.read(folder).summary) ?? "What is in it can’t be read."
        return .init(folder: folder, summary: summary, lastChange: facts?[.modificationDate] as? Date)
    }

    private func start() {
        work?.cancel()
        work = Task {
            guard await closeOldApp(), !Task.isCancelled else { return }
            progress.phase = .moving(.backup)
            let migration = migration, need = need, progress = progress
            let result = await Task.detached(priority: .userInitiated) { () -> Result<(MoveInventory, [String]), Error> in
                Result {
                    let done = try migration.run(need) { step in DispatchQueue.main.async { progress.phase = .moving(step) } }
                    return (done.inventory, done.notes)
                }
            }.value
            switch result {
            case .success(let (inventory, notes)):
                isMoved = true
                progress.phase = .done(summary: inventory.summary, notes: notes)
            case .failure(let error):
                NSLog("Sandtrout: the move stopped: %@", String(describing: error))
                progress.phase = .failed(error as? DataDirectoryMigration.Failure ?? .init(reason: error.localizedDescription))
            }
        }
    }

    private func act(on answer: MoveProgress.Answer) {
        switch answer {
        case .open: NSApp.stopModal()
        case .openWithoutMoving:
            // Not moved, the app would open the folder the user didn't choose.
            if case .both = migration.need() { ask() } else { NSApp.stopModal() }
        case .use(let folder) where folder.path == migration.data.path:
            keptNew = true
            NSApp.stopModal()
        case .use(let folder):
            need = migration.taking(folder)
            start()
        case .again: if progress.phase == .waitingForOldApp { askToQuit() } else { start() }
        case .later: exit(0)
        case .openOldApp:
            guard let oldApp else { return }
            let how = NSWorkspace.OpenConfiguration()
            // Both have one identifier, so macOS would only bring this app to the front.
            how.createsNewApplicationInstance = true
            NSWorkspace.shared.openApplication(at: oldApp, configuration: how) { _, _ in exit(0) }
        }
    }

    // MARK: - The older app

    private var others: [NSRunningApplication] {
        NSRunningApplication.runningApplications(withBundleIdentifier: Bundle.main.bundleIdentifier ?? "")
            .filter { $0.processIdentifier != getpid() && !$0.isTerminated }
    }

    /// Opened twice: the first copy is at it.
    private func leaveToOtherCopy() {
        let own = Bundle.main.bundleURL.standardizedFileURL
        guard let first = others.first(where: { $0.bundleURL?.standardizedFileURL == own }) else { return }
        first.activate()
        exit(0)
    }

    /// Its data can't be moved from under it. It quits in its own way, and asks first if an agent is at work.
    private func closeOldApp() async -> Bool {
        let first = await probe()
        if first == .silent {
            progress.phase = .oldAppSilent
            return false
        }
        if first == .none, others.isEmpty { return true }
        progress.phase = .waitingForOldApp
        askToQuit()
        while !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(300))
            guard others.isEmpty else { continue }
            if await probe() == .none { return true }
        }
        return false
    }

    private func askToQuit() { others.forEach { $0.terminate() } }

    private func probe() async -> RunningInstance {
        let socket = old.appendingPathComponent("control.sock").path
        return await Task.detached { RunningInstance.probe(socketPath: socket) }.value
    }
}
