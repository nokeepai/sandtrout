import Foundation

/// The Scheduled Tasks window's state: the host's tasks, and the one change under way per task.
@MainActor
final class ScheduledTasksModel: ObservableObject {
    @Published private(set) var tasks: [ScheduledTask] = []
    /// Nil until the host has answered once.
    @Published private(set) var readAt: Date?
    @Published private(set) var isLoading = false
    @Published private(set) var busy: Set<String> = []
    @Published private(set) var message: String?
    /// Only an explicitly kept, unsent draft survives closing the window. Never written to disk.
    @Published var newDraft: ScheduleDraft?
    /// What the VM has and can do, for the New Task form. Nil until asked.
    @Published private(set) var vm: ScheduleVM?
    @Published private(set) var vmProblem: String?
    @Published private(set) var isChecking = false
    /// The projects the user has in Sandtrout on this Mac.
    @Published private(set) var localProjects: [SandtroutProject] = []
    @Published private(set) var copying: SandtroutProject?
    @Published private(set) var copyProblem: (project: SandtroutProject, message: String)?
    /// Every answer to a read of the task list, for the watch that tells about failed runs.
    var onRead: (([ScheduledTask]) -> Void)?

    enum Panel: Identifiable {
        case newTask(ScheduleDraft?)
        case log(String)
        case automation(ScheduledTask)
        case timing(ScheduledTask)

        var id: String {
            switch self {
            case .newTask: return "new"
            case .log(let name): return "log:\(name)"
            case .automation(let task): return "automation:\(task.name)"
            case .timing(let task): return "timing:\(task.name)"
            }
        }
    }

    @Published var panel: Panel?
    private var justCreated: ScheduledTask?

    /// Wait for the form's sheet to finish closing before showing its conversation.
    /// Cancelling a form, keeping a local draft, and creating a command stay in the list.
    func panelDismissed() {
        defer { justCreated = nil }
        guard panel == nil, let job = justCreated, tasks.contains(where: { $0 == job }) else { return }
        panel = .automation(job)
    }

    /// Just the unsent text, for review on this Mac. Choosing a guest folder and
    /// creating a paused task are separate decisions. Never displace another draft.
    func prepareGoal(from message: String) throws {
        guard panel == nil else {
            throw ScheduleDraft.Problem(message: "Finish the open panel in Scheduled Tasks first. Your message is still here.")
        }
        guard newDraft == nil else {
            throw ScheduleDraft.Problem(message: "You already have a draft. Continue or discard it in Scheduled Tasks first.")
        }
        guard !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ScheduleDraft.Problem(message: "Write a message to use as your goal.")
        }
        panel = .newTask(ScheduleDraft(timeoutMinutes: ScheduleDraft.suggestedTimeout(for: "goal"),
                                       mode: "goal", brief: message))
    }

    private let client: ScheduleClient
    /// Keyed by the VM's task identity so a replacement with the same name gets a blank draft.
    private var drafts: [String: AutomationDraft] = [:]
    private var discussions: [String: DiscussionDraft] = [:]

    func remember(_ draft: DiscussionDraft, key: String, run: Int) {
        discussions["\(key)#\(run)"] = draft.hasContent ? draft : nil
    }

    func discussion(key: String, run: Int) -> DiscussionDraft? { discussions["\(key)#\(run)"] }

    func saveDraft(_ draft: AutomationDraft, for key: String) {
        drafts[key] = draft.hasContent ? draft : nil
    }

    func draft(for key: String) -> AutomationDraft? { drafts[key] }
    /// Goes up with every read and every change, so an answer that was overtaken is dropped.
    private var asked = 0

    private let findProjects: @Sendable () async -> [SandtroutProject]
    /// A task to open once the list has it: its notification was clicked.
    private var opening: String?

    init(client: ScheduleClient = .live, projects: @escaping @Sendable () async -> [SandtroutProject] = { [] }) {
        self.client = client
        findProjects = projects
    }

    var canChange: Bool { readAt != nil && message == nil }

    var recentFolders: [String] {
        Array(Set(tasks.map(\.cwd))).sorted()
    }

    /// Folders on the VM that no project in Sandtrout stands for, with those tasks already use.
    var otherFolders: [String] {
        let matched = Set(localProjects.compactMap { project -> String? in
            guard let vm, case .ready(let path) = vm.place(of: project) else { return nil }
            return path
        })
        let known = (vm?.folders.map(\.path) ?? []) + recentFolders.filter { $0 != "." }
        return Set(known).subtracting(matched).sorted()
    }

    func projects() async throws -> ScheduleClient.Projects { try await client.projects() }

    func loadProjects() async { localProjects = await findProjects() }

    /// Asks what the VM has. An older scheduler still gives the list of folders; what it can't
    /// tell stays unknown, and unknown never stops a task.
    func checkVM(folder: String? = nil) async {
        guard !isChecking else { return }
        isChecking = true
        defer { isChecking = false }
        do {
            async let listed = client.projects()
            var state = await readSetup(folder: folder)
            state.add(try await listed)
            state.folderStates.merge(vm?.folderStates ?? [:]) { new, _ in new }
            vm = state
            vmProblem = nil
        } catch { vmProblem = "\(error)" }
    }

    /// For a folder typed by hand, which the list may not have.
    func checkFolder(_ path: String) async {
        guard canChange, vm?.isOutdated == false else { return }
        let state = await readSetup(folder: path)
        vm?.refresh(from: state)
    }

    private func readSetup(folder: String?) async -> ScheduleVM {
        var state = ScheduleVM()
        do {
            state.read(try await client.setup(folder: folder), folder: folder)
        } catch ScheduleError.outdated {
            state.isOutdated = true
        } catch {}
        return state
    }

    /// Copies a project to the VM and returns its folder there. The Mac sends only its GitHub
    /// address and a folder name.
    func copy(_ project: SandtroutProject) async -> String? {
        guard copying == nil, canChange, let source = project.source else { return nil }
        copying = project
        copyProblem = nil
        defer { copying = nil }
        do {
            let path = try await client.copy(source)
            vm?.folders.append(.init(path: path, github: project.github))
            vm?.folderStates[path] = .git
            return path
        } catch {
            copyProblem = (project, "\(error)")
            return nil
        }
    }

    func reload() async {
        asked += 1
        let ask = asked
        isLoading = true
        do {
            let fresh = try await client.overview()
            guard ask == asked else { return }
            (tasks, readAt, message) = (fresh.jobs, Date(), fresh.problem)
            onRead?(fresh.jobs)
            openRequested()
        } catch {
            guard ask == asked else { return }
            message = "\(error)"
        }
        isLoading = false
    }

    /// Reads again while the window is open. After a failure it waits for Refresh, so a rejected
    /// key isn't offered to the host over and over.
    func keepFresh() async {
        await reload()
        while !Task.isCancelled {
            // A manual run can arrive during the idle interval. Re-evaluate locally every
            // five seconds so it doesn't spend half a minute looking stuck on "Queued".
            do { try await Task.sleep(nanoseconds: 5_000_000_000) } catch { return }
            guard !Task.isCancelled, message == nil, busy.isEmpty, !isLoading else { continue }
            if tasks.contains(where: \.isBusy) || (readAt?.timeIntervalSinceNow ?? 0) <= -30 {
                await reload()
            }
        }
    }

    /// Shows a task's conversation or log, as soon as the list has it. A form that is open stays.
    func open(_ name: String) {
        opening = name
        openRequested()
    }

    private func openRequested() {
        guard let name = opening, let task = tasks.first(where: { $0.name == name }) else { return }
        opening = nil
        guard panel == nil else { return }
        panel = task.isAutomation ? .automation(task) : .log(name)
    }

    func run(_ task: ScheduledTask) async { await change(.run, task) }

    /// Ends a running command. An older scheduler answers with the same words as for a run that is
    /// already over, so a fresh list tells the two apart.
    func stop(_ task: ScheduledTask) async {
        guard task.canStop, let token = task.controlId, canChange, busy.insert(task.name).inserted else { return }
        defer { busy.remove(task.name) }
        do {
            let changed = try await client.manage(task.name, ScheduleUpdate(action: .stop, controlId: token))
            settle(tasks.map { $0.name == task.name ? changed : $0 })
        } catch ScheduleError.refused(let reason) where reason.hasPrefix("This action is no longer available") {
            await reload()
            guard message == nil, let now = tasks.first(where: { $0.name == task.name }), now.canStop,
                  now.lastRun?.id == task.lastRun?.id else { return }
            fail(task.name, ScheduleError.outdated("stop a running command from Sandtrout"))
        } catch { fail(task.name, error) }
    }

    func cancelQueued(_ task: ScheduledTask) async { await change(.cancel, task) }

    func markSeen(_ seen: Bool, _ task: ScheduledTask) async {
        guard task.canMarkSeen, task.seen != seen else { return }
        await change(seen ? .seen : .unseen, task)
    }

    func setEnabled(_ enabled: Bool, _ task: ScheduledTask) async {
        await change(enabled ? .enable : .disable, task)
    }

    func adjust(_ task: ScheduledTask, timing: ScheduleTiming) async throws {
        let update = try timing.update(for: task)
        guard canChange, busy.insert(task.name).inserted else {
            throw ScheduleDraft.Problem(message: "Refresh the task before changing its schedule.")
        }
        defer { busy.remove(task.name) }
        let result = try await client.manage(task.name, update)
        settle(tasks.map { $0.name == task.name ? result : $0 })
    }

    /// Saves a new task, switched off. Throws what the form should say.
    func create(_ draft: ScheduleDraft) async throws {
        guard busy.insert(draft.name).inserted else {
            throw ScheduleDraft.Problem(message: "A change to this task is already in progress.")
        }
        defer { busy.remove(draft.name) }
        // Give immediate feedback on duplicates. The server repeats this check inside the transaction.
        let revision = asked
        let current = try await client.list()
        let definition = try draft.definition(existing: current.map(\.name))
        // Asked again now: a sign-in may have ended, or been made, since the form opened.
        let ready = await readSetup(folder: definition.cwd)
        vm?.refresh(from: ready)
        if let blocker = ScheduleNeed.all(for: draft, on: ready).first(where: { $0.level == .blocks }) {
            throw ScheduleDraft.Problem(message: blocker.text)
        }
        let created = try await client.create(definition)
        // Preserve changes and refreshes that completed while the server was creating this job.
        let latest = revision == asked ? current : tasks
        settle((latest.filter { $0.name != created.name } + [created]).sorted { $0.name < $1.name })
        if case .newTask = panel, created.isAutomation { justCreated = created }
    }

    /// A stale preview must never start a replacement task or undo a newer schedule.
    /// Only the worker can grant this start. There is no unversioned retry.
    func startFirst(_ task: ScheduledTask, from snapshot: AutomationThread) async throws {
        guard snapshot.canStartFirst(task), let version = task.controlId,
              busy.insert(task.name).inserted else {
            throw ScheduleError.refused("Refresh the conversation before starting this task.")
        }
        defer { busy.remove(task.name) }
        let fresh = try await client.manage(task.name, ScheduleUpdate(action: .run, controlId: version))
        guard fresh.name == task.name, fresh.queued else { throw ScheduleError.unexpectedReply }
        settle(tasks.map { $0.name == task.name ? fresh : $0 })
    }

    func log(of name: String) async throws -> ScheduleLog { try await client.log(of: name) }

    func thread(_ name: String, run: Int?) async throws -> AutomationThread {
        try ScheduleClient.decode(AutomationThread.self, from: await client.send(.thread(name, run), nil))
    }

    struct Delivery: Decodable {
        let id: Int
        /// Older workers only send the receipt ID, so the caller refreshes separately.
        let thread: AutomationThread?
    }

    func direct(_ name: String, _ request: AutomationRequest) async throws -> Delivery {
        let body = try JSONEncoder().encode(request)
        let delivery = try ScheduleClient.decode(Delivery.self, from: await client.send(.direct(name), body))
        guard delivery.id > 0, delivery.thread == nil || delivery.thread?.key == request.key else {
            throw ScheduleError.unexpectedReply
        }
        return delivery
    }

    private func change(_ action: ScheduleUpdate.Action, _ task: ScheduledTask) async {
        let name = task.name
        guard canChange, busy.insert(name).inserted else { return }
        defer { busy.remove(name) }
        do {
            let changed: ScheduledTask
            if let token = task.controlId {
                changed = try await client.manage(name, ScheduleUpdate(action: action, controlId: token))
            } else {
                // Older hosts advertised only the three original actions.
                switch action {
                case .run: changed = try await client.change(.run(name))
                case .enable: changed = try await client.change(.enable(name))
                case .disable: changed = try await client.change(.disable(name))
                default: throw ScheduleError.unexpectedReply
                }
            }
            settle(tasks.map { $0.name == name ? changed : $0 })
        } catch { fail(name, error) }
    }

    private func fail(_ name: String, _ error: Error) {
        // A read that started before this must not clear the message.
        asked += 1
        isLoading = false
        message = "\(name): \(error)"
    }

    private func settle(_ fresh: [ScheduledTask]) {
        asked += 1
        // Only a full refresh can clear another task's error or advance the list timestamp.
        tasks = fresh
        isLoading = false
        if readAt == nil { readAt = Date() }
    }
}
