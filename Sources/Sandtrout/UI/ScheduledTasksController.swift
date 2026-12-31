import AppKit
import SwiftUI

/// Which tasks the window shows: those on the owner's server, or the older ones on the automation VM.
@MainActor
final class SchedulePlaces: ObservableObject {
    enum Place { case server, vm }
    @Published var shown: Place
    /// Only for who has that VM, so that everybody else sees one list and no choice.
    @Published var hasVM: Bool

    init(shown: Place, hasVM: Bool) { (self.shown, self.hasVM) = (shown, hasVM) }

    /// The server, unless there is none and the older tasks are all there is.
    static func first(hasVM: Bool, status: BrainStatus) -> Place {
        switch status {
        case .off, .noServer, .notInstalled: return hasVM ? .vm : .server
        default: return .server
        }
    }
}

struct ScheduledTasksWindow: View {
    @ObservedObject var places: SchedulePlaces
    let server: ServerSchedulesModel
    let vm: ScheduledTasksModel

    var body: some View {
        VStack(spacing: 0) {
            if places.hasVM {
                SegmentedTabs(options: [(.server, "On your server"), (.vm, "Automation VM")], selection: $places.shown)
                    .frame(width: 280)
                    .accessibilityLabel("Where the tasks run")
                    .padding(.horizontal, Space.xl).padding(.top, Space.s)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            switch places.shown {
            case .server: ServerSchedulesView(model: server)
            case .vm: ScheduledTasksView(model: vm)
            }
        }
        .frame(minWidth: 760, minHeight: 420)
        .background(Tone.deep)
    }
}

/// The Scheduled Tasks window. It reads the hosts only while it is open.
@MainActor
final class ScheduledTasksController: NSObject, NSWindowDelegate {
    static let shared = ScheduledTasksController()
    private var window: NSWindow?
    private var model: ScheduledTasksModel?
    private var server: ServerSchedulesModel?
    private var places: SchedulePlaces?
    private var newDraft: ScheduleDraft?
    /// What was written for the server and not turned on.
    private var request = ScheduleRequest()
    private weak var store: SessionStore?
    private var watch: ScheduleWatch?
    private var serverWatch: ScheduleWatch?
    /// Tasks whose failure was told and that are on the server: a click on the banner opens them there.
    private var failedOnServer: Set<String> = []

    /// Once per launch: tells about runs that fail while the window is closed.
    func start(store: SessionStore) {
        guard watch == nil else { return }
        self.store = store
        let watch = ScheduleWatch(), serverWatch = ScheduleWatch(isConfigured: { BrainService.shared.canAct }, list: Self.serverTasks)
        watch.onFailure = { [weak self] task in self?.tell(task, isOnServer: false) }
        serverWatch.onFailure = { [weak self] task in self?.tell(task, isOnServer: true) }
        store.notifier.onScheduleActivate = { [weak self] name in self?.open(task: name) }
        watch.start()
        serverWatch.start()
        (self.watch, self.serverWatch) = (watch, serverWatch)
    }

    private static func serverTasks() async throws -> [ScheduledTask] {
        ServerSchedule.list(try await BrainService.shared.run("schedule.list"))?.tasks.map(\.task) ?? []
    }

    private func tell(_ task: ScheduledTask, isOnServer: Bool) {
        // The list in front of them already shows it.
        guard window?.isKeyWindow != true || places?.shown != (isOnServer ? .server : .vm) else { return }
        if isOnServer { failedOnServer.insert(task.name) } else { failedOnServer.remove(task.name) }
        store?.notifier.postScheduleFailure(task)
    }

    func open(task name: String) {
        show(nil)
        if failedOnServer.contains(name) || !ScheduleWatch.hasVM {
            places?.shown = .server
            server?.show(name)
        } else {
            places?.shown = .vm
            model?.open(name)
        }
    }

    // MARK: - Projects

    /// The projects New Terminal offers, newest first, then those set to run in the cloud.
    private func projectFolders() -> [String] {
        let recent = Array((store?.sessions ?? []).map(\.spec.cwd).reversed())
        return recent + CloudSettings.cloudRoots.sorted()
    }

    private nonisolated static func findProjects() async -> [SandtroutProject] {
        let folders = await shared.projectFolders()
        return await Task.detached { SandtroutProject.find(in: folders) }.value
    }

    /// Where the agents on the server work, newest first, and the projects on this Mac.
    private func serverProjects() async -> [ScheduleProject] {
        let agents = BrainService.shared.session.state.agents.values.sorted { $0.createdAt > $1.createdAt }
        let mac = await Self.findProjects()
        return ScheduleProject.each(server: agents.compactMap(\.project) + (server?.schedules.compactMap(\.project) ?? []), mac: mac)
    }

    private func projectHere() async -> String? {
        guard let session = store?.selected else { return nil }
        if let record = BrainService.shared.session.state.agents.values.first(where: { store?.brainSession($0.id) === session }), let project = record.project {
            return (project as NSString).lastPathComponent
        }
        let folder = session.spec.cwd
        return await Task.detached { SandtroutProject.find(in: [folder]).first?.name }.value
    }

    private static func folder(of project: ScheduleProject) async -> Result<String, BrainStartRefusal> {
        let place = await Task.detached { BrainFolder.of(project.folder) }.value
        guard let names = place.names else { return .failure(.init("\(project.name) is only on this Mac. Tasks on your server work in projects from GitHub or in folders there.")) }
        do {
            return BrainFolder.read(try await BrainService.shared.doors.folder(names), name: project.name)
        } catch {
            return .failure(.init("Your server can't be reached: " + LinkProblem.withoutAddresses(BoxText.printable("\(error)"))))
        }
    }

    // MARK: - The window

    /// A goal is planned and reviewed on the automation VM. Without one the text becomes a task for the server.
    func reviewGoal(from message: String) -> String {
        if window?.attachedSheet != nil {
            return "Finish the open panel in Scheduled Tasks first. Your message is still here."
        }
        guard ScheduleWatch.hasVM || newDraft != nil || model?.newDraft != nil else { return prepareTask(from: message) }
        if newDraft != nil || model?.newDraft != nil {
            return "You already have a draft. Continue or discard it in Scheduled Tasks first."
        }
        show(nil)
        guard let model else { return "Couldn’t open Scheduled Tasks. Your message is still here." }
        do {
            places?.shown = .vm
            try model.prepareGoal(from: message)
            return "Copied to Scheduled Tasks. The message here is still unsent."
        } catch let error as ScheduleDraft.Problem {
            return error.message
        } catch {
            return "Couldn’t prepare a goal. Your message is still here."
        }
    }

    private func prepareTask(from message: String) -> String {
        let written = server?.request ?? request
        guard written.words.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return "You are already writing a task. Turn it on or clear it in Scheduled Tasks first."
        }
        show(nil)
        places?.shown = .server
        server?.request = ScheduleRequest(words: message)
        return "Copied to Scheduled Tasks. Say there how often it should run. The message here is still unsent."
    }

    @objc func show(_ sender: Any?) {
        if window == nil { makeWindow() }
        window?.makeKeyAndOrderFront(nil)
    }

    private func vmModel() -> ScheduledTasksModel {
        let tasks = ScheduledTasksModel(projects: { await Self.findProjects() })
        tasks.onRead = { [weak self] jobs in
            ScheduleWatch.rememberVM()
            self?.watch?.read(jobs)
        }
        tasks.newDraft = newDraft
        newDraft = nil
        return tasks
    }

    private func serverModel() -> ServerSchedulesModel {
        let tasks = ServerSchedulesModel(.init(run: { try await BrainService.shared.run($0, $1) }, folder: Self.folder,
                                               projects: { [weak self] in await self?.serverProjects() ?? [] }, here: { [weak self] in await self?.projectHere() }))
        tasks.onRead = { [weak self] schedules in self?.serverWatch?.read(schedules.map(\.task)) }
        tasks.request = request
        return tasks
    }

    private func makeWindow() {
        let hasVM = ScheduleWatch.hasVM || newDraft != nil
        let vm = vmModel(), server = serverModel()
        let places = SchedulePlaces(shown: SchedulePlaces.first(hasVM: hasVM, status: BrainService.shared.status), hasVM: hasVM)
        (model, self.server, self.places) = (vm, server, places)
        let window = NSWindow(contentViewController: NSHostingController(rootView: ScheduledTasksWindow(places: places, server: server, vm: vm)))
        window.title = "Scheduled Tasks"
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        window.titlebarAppearsTransparent = true
        window.backgroundColor = Ink.deep
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.setContentSize(NSSize(width: 1040, height: 700))
        window.center()
        self.window = window
    }

    /// Lets go of the view, which ends its refreshing.
    func windowWillClose(_ notification: Notification) {
        newDraft = model?.newDraft
        request = server?.request ?? ScheduleRequest()
        (model, server, places) = (nil, nil, nil)
        window?.contentViewController = nil
        window = nil
    }
}
