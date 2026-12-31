import AppKit

/// Maps control requests to store operations and enforces who may do what.
///
/// The caller comes from the kernel (`CallerIdentity`), never from the request. Fail closed:
/// - The user is a process outside Sandtrout, or one traced to a shell the user opened
///   (`LaunchSpec.countsAsUser`, an allow-list).
/// - Agents (traced to an agent terminal) may message other agents, read agents and servers,
///   restart servers, start servers with the user's OK, and rename only themselves. Waiting on,
///   diffing and reading the logs of a terminal follow read's rules; team-board posts and claims
///   act as the calling agent (ControlHandler+AgentTools).
/// - Anything else from inside Sandtrout (servers, browsers, a project's own commands, detached,
///   unknown) gets read-only access: code an agent wrote runs there.
/// Only the user may press keys, answer prompts, close terminals, or type raw text: those would
/// let one agent answer another's permission prompts or run commands outside its own checks.
/// Naib (the agent behind the sidebar's box) also starts agents in any folder, arranges
/// the view, and closes terminals once the user confirms. It answers permission prompts only
/// for sessions the user handed it, never "always", and never past the risky-request guard.
@MainActor
struct ControlHandler {
    /// Most browsers one agent keeps open, its main one included.
    static let agentTabCap = 4

    let store: SessionStore
    let caller: CallerIdentity

    var callerSession: TerminalSession? {
        guard case .session(let id) = caller else { return nil }
        return store.session(forEnvironmentID: id)
    }

    var callerAgent: TerminalSession? {
        guard let session = callerSession, session.kind.isAgent else { return nil }
        return session
    }

    var callerNaib: TerminalSession? {
        guard let agent = callerAgent, agent.isNaib else { return nil }
        return agent
    }

    var isUser: Bool {
        switch caller {
        case .external: return true
        case .session: return callerSession?.spec.countsAsUser ?? false
        case .detachedInside, .unknown: return false
        }
    }

    /// What a caller with read-only rights hears when it asks for more.
    private var readOnlyRefusal: String {
        guard let session = callerSession, !session.kind.isAgent else { return "not allowed from a detached process" }
        return "not allowed from @\(session.label): only a shell you opened yourself, or a terminal outside Sandtrout, can do that"
    }

    /// An agent's browser tools ask this before acting: Chromium is started, the caller's own
    /// browser exists (created on first use), and every page is tagged with its session label so
    /// the tools can tell browsers apart. Replies with the caller's browser label.
    private func handleBrowser(_ request: ControlRequest, reply: @escaping ControlServer.Reply) {
        // The reply opens every page Sandtrout shows, so a server or a detached process gets none.
        guard callerAgent != nil || isUser else { reply(.failure(readOnlyRefusal)); return }
        guard AgentBrowser.shared.start() else {
            reply(.failure("browser unavailable: \(AgentBrowser.shared.startError ?? "Chromium didn't start")"))
            return
        }
        if let agent = callerAgent, request.text == "new_tab" || request.text == "close_tab" {
            handleBrowserTab(request, agent: agent, reply: reply)
            return
        }
        let target: TerminalSession
        if let agent = callerAgent {
            target = store.browser(for: agent)
        } else if let selected = store.selected, selected.kind == .browser {
            target = selected
        } else {
            target = store.looseBrowsers.first ?? store.openBrowser()
        }
        var page: URL?
        if let raw = request.url {
            switch openable(raw) {
            case .success(let url): page = url
            case .failure(let error): return reply(.failure(error.message))
            }
            store.select(target)
        }
        if let tool = request.text, tool != "mark", let agent = callerAgent {
            AgentBrowser.shared.noteActivity(agent: agent.label, browser: target.label, tool: tool)
        }
        store.wakeBrowser(target)
        // The tab the agent's tools act on counts as in use too, so it isn't put to sleep under it.
        if let agent = callerAgent, let tab = request.target?.trimmingCharacters(in: CharacterSet(charactersIn: "@")),
           let owned = store.browsers(ownedBy: agent).first(where: { $0.label == tab }) {
            store.wakeBrowser(owned)
        }
        let store = self.store
        // Already up, with nothing to load: each page re-tags itself on every load, so there is
        // nothing to wait for. This is most calls.
        if page == nil, request.text != "mark", store.isBrowserReady(target) {
            var response = ControlResponse.success(text: target.label)
            response.endpoint = AgentBrowser.endpoint
            reply(response)
            return
        }
        AgentBrowser.waitUntilReady({ store.isBrowserReady(target) }) { ready in
            guard ready else { reply(.failure("browser unavailable: Chromium didn't come up")); return }
            if let page, let surface = target.surface as? BrowserSurfaceView {
                surface.open(page) { load in
                    var response = load.report(in: target.label)
                    response.endpoint = AgentBrowser.endpoint
                    reply(response)
                }
                return
            }
            if request.text == "mark" { store.markBrowsers() } else { (target.surface as? BrowserSurfaceView)?.mark() }
            // Tags land asynchronously in each page's renderer.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                var response = ControlResponse.success(text: target.label)
                response.endpoint = AgentBrowser.endpoint
                reply(response)
            }
        }
    }

    /// An agent's extra tabs are more browsers it owns (they show under it in the sidebar and tile
    /// like any browser). `new_tab` opens one on `request.command`; `close_tab` closes one of the
    /// agent's own, never its first browser or anyone else's.
    private func handleBrowserTab(_ request: ControlRequest, agent: TerminalSession, reply: @escaping ControlServer.Reply) {
        let primary = store.browser(for: agent)
        if request.text == "close_tab" {
            let owned = store.browsers(ownedBy: agent)
            guard let tab = owned.first(where: { $0.label == request.target?.trimmingCharacters(in: CharacterSet(charactersIn: "@")) }) else {
                reply(.failure("that page isn't a tab you opened"))
                return
            }
            guard tab.id != primary.id else { reply(.failure("@\(tab.label) is your main browser; it stays open")); return }
            store.close(tab)
            reply(.success(text: "closed @\(tab.label)"))
            return
        }
        var spec = LaunchSpec(label: "", kind: .browser, cwd: agent.spec.cwd)
        spec.owner = agent.id
        // The same allow-list as `browser`: no javascript:, data: or custom schemes.
        if let raw = request.command, !raw.isEmpty {
            // A local file (relative to the agent's folder), about:blank, or a web address.
            switch openable(raw) {
            case .success(let url): spec.url = url.absoluteString
            case .failure(let error): return reply(.failure(error.message))
            }
        }
        var note: String?
        // Each tab is a Chromium renderer: past the cap, the oldest extra tab the agent opened goes.
        let extras = store.browsers(ownedBy: agent).filter { $0.id != primary.id }
        if extras.count >= Self.agentTabCap - 1, let oldest = extras.min(by: { $0.createdAt < $1.createdAt }) {
            store.close(oldest)
            note = "Closed your oldest tab @\(oldest.label): a maker keeps at most \(Self.agentTabCap) browsers."
            agent.record(.note, "Closed browser @\(oldest.label) (tab limit \(Self.agentTabCap))")
        }
        let tab = store.create(spec, select: false)
        agent.record(.note, "Opened browser @\(tab.label)")
        store.wakeBrowser(tab)
        let store = self.store
        AgentBrowser.waitUntilReady({ store.isBrowserReady(tab) }) { ready in
            guard ready else { reply(.failure("browser unavailable: Chromium didn't come up")); return }
            (tab.surface as? BrowserSurfaceView)?.mark()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                var response = ControlResponse.success(text: tab.label)
                response.note = note
                response.endpoint = AgentBrowser.endpoint
                reply(response)
            }
        }
    }

    /// The page behind what was asked for. An agent gets that page or an error; only the user's own
    /// `ht browser` may fall back to a search, as the address bar does.
    private func openable(_ raw: String) -> Result<URL, MCPToolError> {
        var address = raw
        if let agent = callerAgent {
            switch BrowserTarget.resolve(raw, cwd: agent.spec.workPath) {
            case .success(let found): address = found
            case .failure(let error): return .failure(error)
            }
        }
        let url = address.lowercased().hasPrefix("about:") ? URL(string: address) : resolveAddress(address)
        guard let url, BrowserTarget.isAllowed(url) else {
            return .failure(MCPToolError(message: "can't open \(raw): pass an http(s) address or a path to a file"))
        }
        return .success(url)
    }

    func handle(_ request: ControlRequest, reply: @escaping ControlServer.Reply) {
        switch request.cmd {
        case .permission:
            handlePermission(request, reply: reply)
        case .browser:
            handleBrowser(request, reply: reply)
        case .subscribe:
            guard let agent = callerAgent, agent.kind == .claude else { reply(.success()); return }
            store.subscribeChannel(agent, acks: request.acks, reply: reply)
        case .new where callerNaib != nil && Self.isAgentKind(request.kind):
            startAgentForNaib(request, reply: reply)
        case .close where callerNaib != nil:
            closeForNaib(request, reply: reply)
        case .close where callerAgent != nil && request.kind == SessionKind.server.rawValue:
            reply(stopServerForAgent(request))
        case .close where callerAgent != nil && ownHelper(request) != nil:
            reply(closeOwnHelper(request))
        case .restart where callerAgent != nil:
            restartServerForAgent(request, reply: reply)
        case .new where callerAgent != nil && request.kind == SessionKind.server.rawValue:
            startServerForAgent(request, reply: reply)
        case .new where callerAgent != nil && Self.isAgentKind(request.kind):
            startAgentForAgent(request, reply: reply)
        case .new:
            create(request, reply: reply)
        case .act:
            actForNaib(request, reply: reply)
        case .naib where isUser && request.text == "start":
            // `ht naib`: the same as clicking Naib's button, for scripts (scripts/link-smoke.sh).
            store.startNaib()
            reply(.success(text: store.naib.map { "Naib is \($0.isExitedProcess ? "restarting" : "running")" } ?? "starting Naib"))
        case .naib:
            guard callerNaib != nil else { reply(.failure("only Naib keeps the board and its memory")); return }
            handleNaib(request, reply: reply)
        case .history where request.text == "reopen" || request.text == "resume":
            guard callerNaib != nil else { reply(.failure("only Naib reopens past sessions")); return }
            Task { @MainActor in reply(request.text == "reopen" ? await reopenClosed(request) : await resumeConversation(request)) }
        case .history where request.text == "list" && request.pattern?.isEmpty == false:
            guard callerNaib != nil else { reply(.failure("only Naib reopens past sessions")); return }
            searchHistory(request, reply: reply)
        case .send where callerAgent != nil:
            sendFromAgent(request, reply: reply)
        case .read:
            read(request, reply: reply)
        case .orphans:
            orphans(request, reply: reply)
        case .wait:
            waitFor(request, reply: reply)
        case .changes:
            changes(request, reply: reply)
        case .quit:
            // The user's own `ht quit` and the installer; an agent quitting Sandtrout would end every other one.
            guard isUser else { reply(.failure("only the user quits Sandtrout")); return }
            quit(now: request.submit == true, reply: reply)
        case .logs:
            logs(request, reply: reply)
        case .doctor:
            // Read-only, but it names every agent and reads Claude's config: the user's and Naib's.
            guard isUser || callerNaib != nil else { reply(.failure("trout doctor is for the user or Naib")); return }
            store.doctor { reply(.success(text: $0)) }
        default:
            reply(handle(request))
        }
    }

    private func handle(_ request: ControlRequest) -> ControlResponse {
        switch request.cmd {
        case .list:
            var response = ControlResponse.success()
            response.sessions = store.orderedSessions.filter(mayReach).map(listedInfo)
            if let agent = callerAgent, !agent.spec.isCloud {
                let steward = Steward.shared
                response.text = Self.machineLine(steward) + steward.jobBoard.update(for: agent.id)
            }
            return response
        case .hook:
            // Hook events only count when the kernel traces them to the session they describe.
            guard let session = callerSession else { return .success() }
            store.handleHook(source: request.source ?? "", session: session, payload: request.payload ?? "{}", sentAt: request.sentAt)
            // The socket already answered `ht hook`, with any advice for the edit (ControlServer).
            return .success()
        case .statusline:
            guard let session = callerSession else { return .success() }
            store.handleStatusLine(session: session, payload: request.payload ?? "{}")
            return .success()
        case .key:
            guard isUser else { return .failure("only the user can press keys in terminals") }
            guard let target = resolve(request.target) else { return notFound(request.target) }
            let unknown = (request.keys ?? []).filter { !target.surface.pressKey(named: $0) }
            return unknown.isEmpty ? .success() : .failure("unknown key names: \(unknown.joined(separator: ", "))")
        case .layout:
            guard isUser else { return .failure("only the user can change the layout") }
            guard let mode = LayoutMode(rawValue: request.text ?? "") else { return .failure("layout must be focus, split, or grid") }
            store.setLayout(mode)
            return .success()
        case .new:
            // Answered by `create(_:reply:)` in the asynchronous dispatch above.
            return .failure("new is handled asynchronously")
        case .status:
            let target = callerAgent ?? (isUser ? resolve(request.target) : nil)
            guard let me = target else { return .failure("set_status works from inside a maker terminal") }
            var estimate = ""
            if request.jobRef != nil || request.minutesLeft != nil {
                guard callerAgent?.id == me.id, !me.spec.isCloud, let minutes = request.minutesLeft,
                      let ref = request.jobRef.flatMap(UUID.init(uuidString:)),
                      Steward.shared.estimateJob(session: me.id, reference: ref, minutes: minutes) else {
                    return .failure("Use your own running local job_ref from list_terminals and minutes_left from 0 to 1440.")
                }
                estimate = minutes == 0 ? ". Job estimate cleared." : ". Job estimate shared with the queue."
            }
            let text = sanitizeMessage(request.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let kept = String(text.prefix(140))
            me.agentStatus = text.isEmpty ? nil : kept
            if text.isEmpty { return .success(text: "status cleared on @\(me.label)" + estimate) }
            let result = kept == text ? "status set on @\(me.label)" : "status set on @\(me.label), cut to 140 characters: \(kept)"
            return .success(text: result + estimate)
        case .approve where callerNaib != nil:
            return answerForNaib(request)
        case .approve:
            guard isUser else { return .failure("only the user can answer prompts") }
            guard let target = resolve(request.target) else { return notFound(request.target) }
            guard let answer = PromptAnswer(rawValue: request.text ?? "") else {
                return .failure("answer must be approve, always, or deny")
            }
            switch store.answer(target, answer, reason: request.label) {
            case .success(let text): return .success(text: "\(text) @\(target.label)")
            case .failure(let error): return .failure(error.description)
            }
        case .send:
            return send(request)
        case .focus:
            guard isUser else { return .failure("only the user can change focus") }
            guard let target = resolve(request.target) else { return notFound(request.target) }
            store.select(target)
            NSApp.activate(ignoringOtherApps: true)
            return .success()
        case .close:
            guard isUser else { return .failure("only the user can close terminals") }
            guard let target = resolve(request.target) else { return notFound(request.target) }
            store.close(target)
            return .success()
        case .restart:
            return restart(request)
        case .arrange:
            guard callerNaib != nil else { return .failure("only Naib arranges the view") }
            return arrange(request)
        case .layouts:
            guard callerNaib != nil else { return .failure("only Naib keeps layouts") }
            return layouts(request)
        case .watch:
            guard callerNaib != nil else { return .failure("only Naib watches terminals") }
            return watch(request)
        case .history:
            guard callerNaib != nil else { return .failure("only Naib reopens past sessions") }
            return history(request)
        case .machine:
            guard callerNaib != nil else { return .failure("only Naib reads the steward") }
            return machine(request)
        case .detach:
            guard callerNaib != nil || isUser else { return .failure("only Naib moves tiles into windows") }
            return detach(request)
        case .delegate:
            // Only Naib takes sessions over (when the user asks it to); the user may also stop or list.
            guard callerNaib != nil || (isUser && request.text != "handle") else {
                return .failure("only Naib handles waiting sessions, when the user asks")
            }
            return delegate(request)
        case .phoneMode:
            guard callerNaib != nil || isUser else { return .failure("only the user or Naib turns Phone Mode on or off") }
            return phoneMode(request)
        case .rename:
            return rename(request)
        case .notify where callerAgent != nil:
            return notifyUser(request)
        case .board:
            return board(request)
        case .result:
            return taskResult(request)
        case .notify:
            guard isUser else { return .failure(readOnlyRefusal) }
            guard let target = callerSession ?? resolve(request.target) else { return notFound(request.target) }
            store.sessionWantsAttention(target, title: "@\(target.label)", body: sanitizeMessage(request.text ?? ""))
            return .success()
        case .link:
            guard isUser else { return .failure("only the user controls Sandtrout Link") }
            return link(request)
        case .read, .permission, .subscribe, .browser, .heavy, .act, .naib, .wait, .changes, .logs, .orphans, .doctor, .quit:
            return .success()
        }
    }

    /// A kind name for an agent CLI ("claude", "codex", "agy").
    static func isAgentKind(_ name: String?) -> Bool {
        name.flatMap(SessionKind.init(rawValue:))?.isAgent ?? false
    }

    func resolve(_ target: String?) -> TerminalSession? {
        guard let target, !target.isEmpty else { return nil }
        guard let session = store.find(target), mayReach(session) else { return nil }
        return session
    }

    func notFound(_ target: String?) -> ControlResponse {
        let known = store.sessions.filter(mayReach).map { "@" + $0.label }.joined(separator: ", ")
        let listed = "Known: \(known.isEmpty ? "none" : known)"
        guard let target, !target.trimmingCharacters(in: .whitespaces).isEmpty else {
            return .failure("say which terminal: pass terminal, e.g. \"@api\". \(listed)")
        }
        let returning = store.restoration.waiting.count
        let late = returning == 0 ? "" : ". \(returning) more \(returning == 1 ? "is" : "are") still coming back after Sandtrout's restart; try again in a moment"
        return .failure("no terminal named \(target). \(listed)\(late)")
    }

    // MARK: - Commands

    /// `ht new`. Git (the project's settings, `git worktree add`) runs off the main thread, so
    /// the window stays responsive.
    private func create(_ request: ControlRequest, reply: @escaping ControlServer.Reply) {
        guard let kind = SessionKind(rawValue: request.kind ?? "shell") else {
            return reply(.failure("kind must be one of: claude, codex, agy, shell, server, browser"))
        }
        if !isUser {
            guard callerAgent != nil else { return reply(.failure(readOnlyRefusal)) }
            if kind == .shell { return reply(.failure("makers can't open shells; ask the user")) }
            // Raw flags would let an agent start a sibling with weaker permissions.
            if request.command?.isEmpty == false { return reply(.failure("makers can't pass extra arguments to new makers")) }
        }
        let cwd = request.cwd ?? callerSession?.spec.cwd ?? NSHomeDirectory()
        var spec = LaunchSpec(label: request.label ?? "", kind: kind, cwd: cwd, command: request.command)
        if callerAgent != nil && spec.labelSource == .user { spec.labelSource = .agent }
        if let account = request.account {
            guard AccountStore.shared.account(account, kind: kind) != nil else {
                return reply(.failure("no \(kind.displayName) account named \(account); add it in Accounts"))
            }
            spec.account = account
        } else if let parent = callerAgent, parent.kind == kind {
            // An agent's helpers bill the same subscription it does.
            spec.account = parent.spec.account ?? AgentAccount.defaultID
        }
        let (store, select, isUser) = (self.store, isUser, isUser)
        withModel(request, for: spec, reply: reply) { spec, _ in
            Task { @MainActor in
                reply(await store.answerOnceHeld { onHeld in
                    let session = await store.launch(spec, select: select, worktree: request.worktree ?? false, task: request.text, onHeld: onHeld)
                    if session.spec.neverStarted == true {
                        return .failure("@\(session.label) wasn't started: \(session.state.detail ?? "the server didn't say why"). Its card in Sandtrout keeps the task, and Restart there tries again")
                    }
                    let left = session.isOnBrain && !isUser ? await Task.detached { LocalState.reply(folder: cwd) }.value : nil
                    var response = ControlResponse.success(text: ["@\(session.label)", left].compactMap { $0 }.joined(separator: ". "))
                    response.session = session.info()
                    return response
                })
            }
        }
    }

    /// An agent delegating a subtask. Each new agent costs usage and works outside its parent's
    /// view, so the user confirms it. The child inherits the parent's account and permission
    /// choices (never more), gets its own worktree by default, and its result goes back by itself.
    private func startAgentForAgent(_ request: ControlRequest, reply: @escaping ControlServer.Reply) {
        guard let parent = callerAgent, let kind = SessionKind(rawValue: request.kind ?? ""), kind.isAgent else {
            reply(.failure("kind must be claude, codex or agy"))
            return
        }
        guard Delegator.depth(of: parent.spec) < Delegator.deepest else {
            return reply(.failure("helpers can go only \(Delegator.deepest) levels deep. Do the work yourself or ask your parent"))
        }
        guard (request.helpers ?? 1) > 0 else { return reply(.failure("helpers must be at least 1")) }
        if request.command?.isEmpty == false {
            return reply(.failure("makers can't pass extra arguments to new makers"))
        }
        let task = sanitizeMessage(request.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !task.isEmpty else {
            reply(.failure("a new maker needs a task"))
            return
        }
        if let refusal = MessageLimit.refusal(task, what: "task") { return reply(.failure(refusal)) }
        // In a led group every helper counts, named or not: its limit would mean nothing otherwise.
        var request = request
        request.group = request.group ?? store.groupOfHelpers(startedBy: parent)?.name
        if let group = request.group {
            if let refusal = store.leadRefusal(group, for: parent) { return reply(.failure(refusal)) }
            guard request.show != HelperPresentation.terminal.rawValue else { return reply(.failure("helpers in a ring show under their lead. Leave out show")) }
        }
        if let base = request.base, !CloudTransport.isSafeRef(base) || base.hasPrefix("-") {
            return reply(.failure("base must be a branch or commit on GitHub"))
        }
        let kinds: HelperKinds?
        switch HelperKinds.read(request, kind: kind) {
        case .success(let read): kinds = read
        case .failure(let refusal): return reply(.failure(refusal.description))
        }
        let whereTo: HelperPlace?
        switch HelperPlace.read(request.place) {
        case .success(let place): whereTo = place
        case .failure(let refusal): return reply(.failure(refusal.description))
        }
        guard let spec = parent.helperSpec(request, kind: kind, task: task, whereTo: whereTo) else {
            return reply(.failure("show must be subagent or terminal"))
        }
        let worktree = request.worktree ?? true
        withServerCLI(kind, for: parent, reply: reply) { [self, request] in withModel(request, for: spec, reply: reply) { [store] spec, _ in
            let terms = LocalHelperTerms(parent: parent, spec: spec, worktree: worktree)
            let place = terms.place
            let ask = HelperStart(parent: parent, title: "@\(parent.label) wants to start a \(kind.displayName) maker",
                                  place: place, task: task, folder: spec.cwd,
                                  key: terms.key + [spec.show?.rawValue ?? "", request.label ?? "", task].description,
                                  call: request.call, whereTo: whereTo, helpers: request.helpers, localTerms: terms,
                                  kind: kind, kinds: kinds, group: request.group.map { store.groupTerms($0, of: parent) })
            store.askToStartHelper(ask, reply: { reply($0) }) { permit, respond in
                var spec = spec
                permit.apply(to: &spec)
                // Made only now, so a no leaves no empty group behind.
                if let name = request.group {
                    // Paused, or its name taken, while the question was up.
                    guard let group = store.groupLed(by: parent, named: name) else {
                        SwarmBook.shared.giveBack(permit.swarm, kind: spec.kind)
                        return respond(.failure(store.leadRefusal(name, for: parent) ?? "the ring couldn't be made"))
                    }
                    spec.group = group.id
                }
                launchForAgent(spec, task: Self.delegatedBrief(task, parent: parent.label), worktree: worktree, parent: parent,
                               permit: permit, reply: respond)
            }
        } }
    }

    /// Goes on once the server is known to run `kind`. Only an agent there that asks for another
    /// kind than its own needs the look: its own runs already.
    private func withServerCLI(_ kind: SessionKind, for parent: TerminalSession, reply: @escaping ControlServer.Reply,
                               then: @escaping @MainActor () -> Void) {
        guard parent.spec.isCloud, kind != parent.kind else { return then() }
        let accounts = AccountStore.shared
        let id = accounts.startingID(chosen: nil, project: ProjectAccounts.account(folder: parent.spec.cwd, kind: kind), kind: kind)
        Task { @MainActor in
            guard let account = accounts.account(id, kind: kind), let found = await Self.serverCLI(kind, account, parent.id) else {
                return reply(.failure("Sandtrout couldn't check whether \(kind.displayName) works on the user's server. Try again in a minute, or start a helper of your own kind"))
            }
            if let refusal = found.refusal(kind) { return reply(.failure(refusal)) }
            then()
        }
    }

    /// Tests answer for the server.
    nonisolated(unsafe) static var serverCLI: @MainActor (SessionKind, AgentAccount, UUID) async -> HelperCLI? = { kind, account, parent in
        await CloudSessions.active?.helperCLI(kind, account: account, near: parent)
    }

    /// The child's last reply goes back by itself (SessionStore+DelegatedResult), so it is told to
    /// write that well instead of being asked to remember a message.
    private static func delegatedBrief(_ task: String, parent: String) -> String {
        task + "\n\n(Delegated by @\(parent) through Sandtrout. When you finish, Sandtrout sends @\(parent) your final reply with your branch and "
            + "changed files, so end with what you did, where, and what is left. Use send_message to @\(parent) only for a question or news it needs before that.)"
    }

    /// Whether start_agent was already answered, with "queued".
    @MainActor private final class LaunchAnswer { var sent = false }

    /// Through the steward, like Naib's launches: the agent cap and the memory check hold however
    /// an agent is started, and in Phone Mode, where nobody confirms it, too.
    private func launchForAgent(_ spec: LaunchSpec, task: String, worktree: Bool, parent: TerminalSession, permit: StartPermit,
                                reply: @escaping (ControlResponse) -> Void) {
        let store = self.store
        let answer = LaunchAnswer()
        if spec.isSubagent { store.queuedHelpers.append(spec) }
        admit(permit, label: spec.label) { Task { @MainActor in
            defer { if spec.isSubagent { store.queuedHelpers.removeAll { $0.id == spec.id } } }
            // Held back for a while, it may start after the agent that wanted it is gone.
            guard store.sessions.contains(where: { $0 === parent }) else {
                SwarmBook.shared.giveBack(permit.swarm, kind: spec.kind)
                if !answer.sent { reply(.failure("@\(parent.label) closed before the maker could start")) }
                return
            }
            // The board holds this Mac's agents' notes, which one on a box has no business relaying.
            let briefed = parent.spec.isCloud ? task : await store.withTeamBoard(task, folder: spec.cwd)
            guard store.sessions.contains(where: { $0 === parent }),
                  // Taken off the list by "Stop All".
                  !spec.isSubagent || store.queuedHelpers.contains(where: { $0.id == spec.id }),
                  spec.options?.mode?.allowsMore(than: parent.helperMode) != true else {
                SwarmBook.shared.giveBack(permit.swarm, kind: spec.kind)
                let reason = "helper cancelled because it was stopped, its parent closed or its permissions changed"
                if answer.sent { parent.postLater(sandtroutNotePrefix + reason, from: nil) } else { reply(.failure(reason)) }
                return
            }
            let child = await store.launch(spec, select: false, worktree: worktree, task: briefed, admitted: true)
            SwarmBook.shared.joined(child.id, permit.swarm)
            child.record(.note, "Started by @\(parent.label)")
            parent.record(.note, "Delegated to @\(child.label)")
            store.addressBook.known[parent.id, default: [:]][child.label] = child.id
            guard !answer.sent else {
                parent.postLater(sandtroutNotePrefix + "the maker you asked for has started as @\(child.label).", from: nil)
                return
            }
            let place = child.spec.isCloud ? " on the project's cloud box" : ""
            let from = child.spec.isCloud ? await Self.beginning(of: child) : ""
            var response = ControlResponse.success(text: "started @\(child.label)\(place)\(from); its result comes to you by itself when it's done (or wait_for it)")
            response.session = child.info()
            reply(response)
        } }
        // The launch runs after this returns, so `sent` is set before it can read it.
        if permit.swarm == nil, Steward.shared.queuedLaunches > 0 {
            answer.sent = true
            let why = Steward.shared.launchBlocker() ?? "memory is short"
            let text = "queued: \(why), so it starts when there's room. You'll be told its label then, and get its result when it's done"
            withCloudHint(permit) { reply(.success(text: text + $0)) }
        }
    }

    /// ", from origin/main 1a2b3c4": waited for a moment, as only the server knows what it had.
    private static func beginning(of child: TerminalSession) async -> String {
        // Without a cloud there is nobody who could answer.
        for _ in 0..<50 where child.beganFrom == nil && CloudSessions.active != nil {
            if case .exited = child.state { break }
            try? await Task.sleep(for: .milliseconds(500))
        }
        return beginningText(child.beganFrom, asked: child.spec.baseBranch)
    }

    static func beginningText(_ began: String?, asked: String?) -> String {
        guard let began else { return ", still being set up, so what its branch starts from isn't known yet" }
        // "carried": the Mac's work was put on top, which is what was meant.
        guard let asked, !began.hasPrefix("origin/\(asked) "), !began.hasPrefix("\(asked) "), !began.hasPrefix("carried ") else { return ", from \(began)" }
        return ", from \(began) and NOT from \(asked), which isn't on GitHub: if it needs that work, push it and tell it to fetch"
    }

    /// Through the steward, which holds a launch back while this Mac is short of memory. Helpers
    /// the user let start in the cloud take next to none here, and their number was agreed to.
    private func admit(_ permit: StartPermit, label: String, _ launch: @escaping () -> Void) {
        if permit.swarm != nil { launch() } else { Steward.shared.enqueueLaunch(label: label, launch) }
    }

    /// For a local start that has to wait: that the cloud wouldn't, where it is set up. Nothing
    /// moves there by itself.
    private func withCloudHint(_ permit: StartPermit, _ then: @escaping @MainActor (String) -> Void) {
        guard !permit.cloud else { return then("") }
        Task { @MainActor in
            let hasKey = await Task.detached { CloudStart.hasKey() }.value
            then(hasKey ? ". This Mac is short of room: more helpers can start at once with where cloud, on the user's own server, once the user says yes" : "")
        }
    }

    // MARK: - Closing one's own helpers

    /// Local terminals, including helpers the user promoted, stay the user's to close. One that only
    /// got its tile with its ring is still its lead's.
    private func ownHelper(_ request: ControlRequest) -> TerminalSession? {
        guard let me = callerAgent, request.targets?.isEmpty ?? true, let target = resolve(request.target),
              target.spec.isCloud || target.spec.isUnderLead, target.spec.delegatedBy?.session == me.id else { return nil }
        return target
    }

    private func closeOwnHelper(_ request: ControlRequest) -> ControlResponse {
        guard let me = callerAgent, let helper = ownHelper(request) else { return .failure("only the user can close terminals") }
        if request.flag == true { return helper.stopSubagent() }
        guard store.busyHelpers(of: helper).isEmpty else { return .failure("that helper still has helpers running") }
        let path = helper.spec.workPath
        let branch = helper.git?.branch ?? helper.spec.worktreeBranch
        // Its parent knows: no report that it was closed.
        helper.spec.delegatedBy?.reported = true
        helper.record(.note, "Closed by @\(me.label), which started it")
        store.close(helper)
        if !helper.spec.isCloud {
            return .success(text: "closed @\(helper.label). Work stays in \(path)" + (branch.map { " on branch \($0)" } ?? ""))
        }
        return .success(text: "closed @\(helper.label)" + (helper.spec.worktreeBranch.map { ". What it left is on the box, on branch \($0)" } ?? ""))
    }

    // MARK: - Naib

    /// The user asked Naib for these agents, so they start without a second prompt, in
    /// whatever folder it names, isolated in a worktree where the folder is a repo.
    private func startAgentForNaib(_ request: ControlRequest, reply: @escaping ControlServer.Reply) {
        guard let kind = SessionKind(rawValue: request.kind ?? ""), kind.isAgent else {
            reply(.failure("kind must be claude, codex or agy"))
            return
        }
        if request.command?.isEmpty == false {
            reply(.failure("makers can't pass extra arguments to new makers"))
            return
        }
        let task = sanitizeMessage(request.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !task.isEmpty else {
            reply(.failure("a new maker needs a task"))
            return
        }
        if let refusal = MessageLimit.refusal(task, what: "task") { return reply(.failure(refusal)) }
        guard let folder = request.cwd, !folder.isEmpty else {
            reply(.failure("say which project folder the maker works in"))
            return
        }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: expandTilde(folder), isDirectory: &isDirectory), isDirectory.boolValue else {
            reply(.failure("no folder at \(folder)"))
            return
        }
        let count = request.count ?? 1
        guard (1...naibStartCap).contains(count) else {
            reply(.failure("count must be 1–\(naibStartCap)"))
            return
        }
        let path = expandTilde(folder)
        let whereTo: HelperPlace?
        switch HelperPlace.read(request.place) {
        case .success(let place): whereTo = place
        case .failure(let refusal): return reply(.failure(refusal.description))
        }
        var spec = LaunchSpec(label: "", kind: kind, cwd: path)
        spec.cloud = HelperPlace.isCloud(whereTo)
        spec.options = AppSettings.defaultMode.map { AgentOptions(mode: $0) }
        withModel(request, for: spec, reply: reply) { spec, _ in
            startForNaib(request, options: spec.options, kind: kind, task: task, path: path, whereTo: whereTo, count: count, reply: reply)
        }
    }

    private func startForNaib(_ request: ControlRequest, options: AgentOptions?, kind: SessionKind, task: String, path: String,
                              whereTo: HelperPlace?, count: Int, reply: @escaping ControlServer.Reply) {
        let store = self.store
        let launch = { [self] (autoTrust: Bool) in
            store.permitNaibHelpers(request, in: path, whereTo: whereTo, count: count) { answer in
                switch answer {
                case .success(let permit):
                    launchForNaib(request, options: options, kind: kind, task: task, folder: path, count: count,
                                  autoTrust: autoTrust, permit: permit, reply: reply)
                case .failure(let refusal): reply(.failure(refusal.description))
                }
            }
        }
        // A folder the CLI doesn't trust stops every agent at its trust prompt before any hook
        // runs: ask the user once for the folder, however many start calls name it, then let
        // Sandtrout answer each agent's prompt.
        let account = AccountStore.shared.startingID(chosen: nil, project: ProjectAccounts.account(folder: path, kind: kind), kind: kind)
        let trusted = FolderTrust.isTrusted(path, kind: kind, account: account) ?? true
        if trusted { return launch(false) }
        if store.startupGate.isApproved(path) { return launch(true) }
        let place = abbreviateHome(path)
        // On the Mac the user answers a sheet themselves; the flag is for a yes given on the phone.
        if request.userApproved == true || store.isPhoneModeOn {
            let ask = SessionStore.trustAsk(folder: path, for: "Naib's \(kind.displayName) makers",
                                            then: "start_agent again with user_approved true")
            guard let refusal = store.consentRefusal(ask, userApproved: request.userApproved == true) else {
                store.startupGate.approve(path)
                return launch(true)
            }
            if store.isPhoneModeOn {
                return reply(.failure("\(kind.displayName) hasn't been told to trust \(place) yet, so the maker would stop at its "
                    + "trust prompt. " + refusal.description))
            }
        }
        store.askUserForEach("Trust \(place) for Naib's makers?",
                             "Naib is starting \(kind.displayName) makers in \(place), a folder \(kind.displayName) hasn't been told to trust. "
                                 + "Trusting lets them read, edit and run files there; Sandtrout answers each maker's trust prompt for you.",
                             key: SessionStore.trustKey(path), call: request.call,
                             declined: "the user didn't trust \(place), so nothing was started") { refusal in
            if let refusal { return reply(.failure(refusal.description)) }
            store.startupGate.approve(path)
            launch(true)
        }
    }

    /// Starts the agents, then waits (bounded, `request.wait` seconds) until each reaches its
    /// prompt, stops on a screen, or exits, so Naib hears "exited" now instead of finding the
    /// terminal gone later.
    private func launchForNaib(_ request: ControlRequest, options: AgentOptions?, kind: SessionKind, task: String, folder: String, count: Int,
                               autoTrust: Bool, permit: StartPermit, reply: @escaping ControlServer.Reply) {
        let base = normalizeLabel(request.label ?? "")
        let isolate = request.worktree ?? true
        let store = self.store
        let waitSeconds = min(max(request.wait ?? SessionStore.startWaitDefault, 0), SessionStore.startWaitMax)
        // One queued launch per agent: each takes its own steward reservation, so the cap holds
        // for a batch. When anything is held back Naib hears so right away.
        let batch = LaunchBatch()
        for index in 1...count {
            let label = base.isEmpty || count == 1 ? base : "\(base)-\(index)"
            admit(permit, label: label) { Task { @MainActor in
                var spec = LaunchSpec(label: label, kind: kind, cwd: folder)
                permit.apply(to: &spec)
                if spec.labelSource == .user { spec.labelSource = .agent }
                spec.options = options
                let briefed = await store.withTeamBoard(task, folder: folder)
                let child = await store.launch(spec, select: false, isolateIfPossible: isolate, task: briefed, admitted: true)
                SwarmBook.shared.joined(child.id, permit.swarm)
                if autoTrust { store.startupGate.trustOnStart(child.id) }
                child.record(.note, "Started by Naib")
                batch.started[index] = child
                // The user asked for them, so each shows as soon as it's up: one is selected, several
                // starting together land side by side like a project window opened for them.
                store.showOpenedByNaib([child])
                guard batch.started.count == count, !batch.replied else { return }
                batch.replied = true
                let ordered = batch.started.sorted { $0.key < $1.key }.map(\.value)
                let labels = ordered.map { "@" + $0.label }.joined(separator: ", ")
                let head = "started \(labels) in \(abbreviateHome(folder))"
                let brief = store.projectBrief(for: folder)
                @MainActor func answer(_ text: String, ok: Bool) {
                    var response = ok ? ControlResponse.success(text: text) : ControlResponse.failure(text)
                    response.session = ordered.first?.info()
                    reply(response)
                }
                @MainActor func send(_ text: String, ok: Bool) {
                    guard ok, permit.cloud else { return answer(text, ok: ok) }
                    // Naib has to know which work the agents on the box don't have.
                    Task { @MainActor in
                        let stays = await Task.detached { LocalState.reply(folder: folder) }.value
                        answer([text, stays].compactMap { $0 }.joined(separator: "\n"), ok: true)
                    }
                }
                guard waitSeconds > 0 else { return send(head + brief, ok: true) }
                store.awaitStartup(ordered, timeout: TimeInterval(waitSeconds)) { lines in
                    let allExited = lines.allSatisfy { $0.contains(": exited: ") }
                    send(head + "\n" + lines.joined(separator: "\n") + brief, ok: !allExited)
                }
            } }
        }
        // The launch tasks run after this returns, so `replied` is set before any can read it.
        if permit.swarm == nil, Steward.shared.queuedLaunches > 0 {
            batch.replied = true
            let why = Steward.shared.launchBlocker() ?? "memory is short"
            withCloudHint(permit) { reply(.success(text: "queued: \(why), so the steward starts \(count == 1 ? "it" : "them") when there's room" + $0)) }
        }
    }

    /// The agents of one naib start request; the reply waits for the last to be up.
    @MainActor private final class LaunchBatch {
        var started: [Int: TerminalSession] = [:]
        var replied = false
    }

    /// Quits Sandtrout through its own path: the list is saved, then every agent and server is
    /// stopped. Without `now` it refuses while an agent is in the middle of something.
    private func quit(now: Bool, reply: @escaping ControlServer.Reply) {
        let busy = store.sessions.filter { $0.kind.isAgent && ($0.state == .working || $0.state.needsAttention) && !$0.isAsleep }
        guard now || busy.isEmpty else {
            let names = busy.map { "@" + $0.label }.joined(separator: ", ")
            return reply(.failure("\(names) \(busy.count == 1 ? "is" : "are") in the middle of something, so Sandtrout stays open. trout quit --now quits anyway"))
        }
        guard let quit = store.onQuit else { return reply(.failure("Sandtrout is still starting; try again in a moment")) }
        reply(.success(text: "quitting"))
        // After the reply has gone out: quitting closes the socket.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { quit() }
    }

    /// Closed agents: list them, or reopen some and show them, resuming each conversation.
    private func history(_ request: ControlRequest) -> ControlResponse {
        switch request.text {
        case "list":
            let closed = store.closedSessions(in: request.cwd)
            guard !closed.isEmpty else {
                let place = request.cwd.map { " in " + abbreviateHome(expandTilde($0)) } ?? ""
                return .success(text: "No recently closed sessions\(place).")
            }
            let shown = Array(closed.prefix(max(request.lines ?? 15, 1)))
            return .success(text: "Recently closed, newest first:\n" + SessionStore.describeHistory(shown))
        default:
            return .failure("history takes list, reopen or resume")
        }
    }

    private func reopenClosed(_ request: ControlRequest) async -> ControlResponse {
        let names = request.targets ?? request.target.map { [$0] } ?? []
        guard !names.isEmpty else { return .failure("say which session to reopen") }
        // An unknown name reopens nothing, so a retry doesn't open the rest twice.
        var specs: [LaunchSpec] = []
        for name in names {
            guard let spec = store.closedSession(named: name) else {
                let known = store.closedSessions().map { "@" + $0.label }.joined(separator: ", ")
                return .failure("no closed session named \(name). Closed: \(known.isEmpty ? "none" : known)")
            }
            if !specs.contains(where: { $0.id == spec.id }) { specs.append(spec) }
        }
        return await store.answerOnceHeld { [store] onHeld in await Self.reopen(specs, in: store, onHeld: onHeld) }
    }

    private static func reopen(_ specs: [LaunchSpec], in store: SessionStore, onHeld: @escaping (String) -> Void) async -> ControlResponse {
        var reopened: [TerminalSession] = []
        var lines: [String] = []
        for spec in specs {
            if spec.isCloud { CloudSessions.startsNoBox(spec.id) }
            let (opened, note) = await store.reopenExplained(spec, onHeld: onHeld)
            guard let session = opened else {
                // The detail names the agent and why; the headline would only repeat it.
                lines.append(note ?? store.lastError?.detail ?? "@\(spec.label) couldn't be reopened")
                continue
            }
            reopened.append(session)
            let renamed = session.label == spec.label ? "" : " (was @\(spec.label))"
            lines.append("@\(session.label)\(renamed) " + (session.spec.agentSessionId == nil ? "started fresh" : "resumed its conversation")
                         + (note.map { ". " + $0 } ?? ""))
            if session.spec.isCloud { lines.append("It runs on a cloud box; if that is stopped, it waits for the user to press Return in its pane") }
        }
        store.showOpenedByNaib(reopened)
        let text = lines.joined(separator: "\n")
        guard !reopened.isEmpty else { return .failure(text) }
        var response = ControlResponse.success(text: text)
        response.session = reopened.first?.info()
        return response
    }

    /// A Claude, Codex or agy conversation Sandtrout never ran (say from the CLI on its own), resumed as
    /// a proper agent: hooks, state, sleep and messages all work, unlike a bare process.
    private func resumeConversation(_ request: ControlRequest) async -> ControlResponse {
        guard let kind = SessionKind(rawValue: request.kind ?? "claude"), kind.isAgent else {
            return .failure("kind must be claude, codex or agy")
        }
        guard let id = request.target, isSafeIdentifier(id) else { return .failure("give the conversation id") }
        if let open = store.sessions.first(where: { $0.spec.agentSessionId == id }) {
            store.select(open)
            return .success(text: "@\(open.label) already has that conversation open; it's on screen")
        }
        if let returning = store.restoration.waiting.values.first(where: { $0.agentSessionId == id }) {
            return .failure("@\(returning.label) has that conversation and is still coming back after Sandtrout's restart; try again in a moment")
        }
        guard let folder = request.cwd.map(expandTilde), !folder.isEmpty else {
            return .failure("say which folder the conversation ran in")
        }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: folder, isDirectory: &isDirectory), isDirectory.boolValue else {
            return .failure("no folder at \(folder)")
        }
        var spec = LaunchSpec(label: normalizeLabel(request.label ?? ""), kind: kind, cwd: folder)
        if spec.labelSource == .user { spec.labelSource = .agent }
        spec.agentSessionId = id
        spec.options = AppSettings.defaultMode.map { AgentOptions(mode: $0) }
        guard store.resuming.insert(id).inserted else { return .failure("that conversation is already being resumed") }
        return await store.answerOnceHeld { [store, spec] onHeld in
            defer { store.resuming.remove(id) }
            let session = await store.launch(spec, resume: true, select: false, onHeld: onHeld)
            session.record(.note, "Resumed by Naib")
            store.showOpenedByNaib([session])
            var response = ControlResponse.success(text: "resumed @\(session.label) in \(abbreviateHome(folder))")
            response.session = session.info()
            return response
        }
    }

    /// Pops terminals out of the canvas into their own windows, or puts them back.
    private func detach(_ request: ControlRequest) -> ControlResponse {
        let back = request.text == "back"
        let names = request.targets ?? request.target.map { [$0] } ?? []
        guard !names.isEmpty else { return .failure("say which terminals") }
        var moved: [String] = []
        for name in names {
            guard let session = resolve(name) else { return notFound(name) }
            guard !session.spec.isSubagent else { return .failure("open its terminal first") }
            guard !session.isNaib else { return .failure("Naib has its own panel") }
            if back {
                guard session.isDetached else { continue }
                store.onReattach?(session)
            } else {
                guard !session.isDetached else { continue }
                store.wake(session)
                store.onDetach?(session)
            }
            moved.append("@" + session.label)
        }
        guard !moved.isEmpty else { return .success(text: back ? "already in the canvas" : "already in their own windows") }
        return .success(text: (back ? "put back in the canvas: " : "in their own windows: ") + moved.joined(separator: ", "))
    }

    /// The steward's view of the machine, or a change to its policy.
    private func machine(_ request: ControlRequest) -> ControlResponse {
        let steward = Steward.shared
        if request.text == "policy" {
            var policy = steward.policy
            if let cap = request.count { policy.maxActiveAgents = cap > 0 ? cap : nil }
            if let pinned = request.targets { policy.pinned = Set(pinned.map(normalizeLabel).filter { !$0.isEmpty }) }
            steward.policy = policy
            let cap = policy.maxActiveAgents.map { "at most \($0) makers at once" } ?? "no maker cap"
            let pinned = policy.pinned.isEmpty ? "nothing pinned" : "pinned " + policy.pinned.sorted().map { "@" + $0 }.joined(separator: ", ")
            return .success(text: "Policy: \(cap), \(pinned).")
        }
        return .success(text: Self.describe(steward.status()))
    }

    static func describe(_ status: MachineStatus) -> String {
        func gb(_ bytes: UInt64) -> String { String(format: "%.1f GB", Double(bytes) / 1_073_741_824) }
        let power = status.lowPower ? ", Low Power Mode" : ""
        var lines = ["Memory pressure \(status.pressure.rawValue), heat \(status.thermal.rawValue)\(power); \(gb(status.freeBytes)) free of \(gb(status.totalBytes))."]
        let queued = status.queuedLaunches > 0 ? ", \(status.queuedLaunches) queued" : ""
        let waiting = status.heavyWaiting > 0 ? ", \(status.heavyWaiting) waiting" : ""
        lines.append("New makers \(status.admissionOK ? "can start now" : "wait for memory")\(queued). Heavy jobs: \(status.heavySlotsUsed)/\(status.heavySlotsTotal) slots\(waiting).")
        for session in status.sessions.sorted(by: { $0.footprintBytes > $1.footprintBytes }) {
            var line = "@\(session.label) \(session.band.rawValue) · \(gb(session.footprintBytes))"
            if let cpu = session.cpuPercent { line += String(format: " · %.0f%% CPU", cpu) }
            if session.lowered { line += " · lowered" }
            if let warning = session.escalation { line += " · warning: " + warning.message }
            lines.append(line)
        }
        if status.browserProcesses > 0 {
            lines.append("Browsers (Sandtrout's Chromium, all tiles) · \(gb(status.browserBytes)) in \(status.browserProcesses) processes; hidden idle pages close on their own")
        }
        if status.takoBytes > 0 {
            let high = status.takoBytes >= SandtroutFootprint.warnBytes ? " · high: restart Sandtrout when nothing is mid-task" : ""
            lines.append("Sandtrout itself · \(gb(status.takoBytes))\(high)")
        }
        if let disk = status.diskWarning { lines.append("Disk · " + disk) }
        return lines.joined(separator: "\n")
    }

    /// Named layouts: save the window as it is, put one back, or list them.
    private func layouts(_ request: ControlRequest) -> ControlResponse {
        let name = (request.label ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        switch request.text {
        case "save":
            guard !name.isEmpty else { return .failure("give the layout a name") }
            store.saveLayout(name)
            return .success(text: "saved \"\(name)\"")
        case "restore":
            guard store.savedLayouts[name] != nil else {
                let known = store.savedLayouts.keys.sorted().map { "\"\($0)\"" }.joined(separator: ", ")
                return .failure("no layout named \"\(name)\". Saved: \(known.isEmpty ? "none" : known)")
            }
            guard let shown = store.restoreLayout(name) else { return .failure("every terminal in \"\(name)\" has been closed") }
            return .success(text: "restored \"\(name)\"" + (shown.isEmpty ? "" : ": " + shown.map { "@" + $0 }.joined(separator: ", ")))
        default:
            let all = store.savedLayouts
            guard !all.isEmpty else { return .success(text: "No saved layouts.") }
            return .success(text: all.keys.sorted().map { name in
                let saved = all[name]!
                return "\"\(name)\": \(saved.layout.rawValue)" + (saved.focus.map { ", focus @\($0)" } ?? "")
            }.joined(separator: "\n"))
        }
    }

    /// One report per watch: Naib hears when the terminal ends its next turn.
    private func watch(_ request: ControlRequest) -> ControlResponse {
        guard let target = resolve(request.target) else { return notFound(request.target) }
        guard target.kind.isAgent, !target.isNaib else { return .failure("only other makers can be watched") }
        let note = sanitizeMessage(request.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        store.naibWatches[target.id] = String(note.prefix(1000))
        let repeats = request.label == "repeat"
        store.naibBrain.repeatWatches[target.id] = repeats ? String(note.prefix(1000)) : nil
        return .success(text: "you'll get a message when @\(target.label) finishes " + (repeats ? "each turn, until it closes" : "its turn")
            + store.watchCaveat(target))
    }

    /// The user handed a session's waits to Naib: take them over, stop, or list.
    private func delegate(_ request: ControlRequest) -> ControlResponse {
        if request.text == "list" {
            let handled = store.sessions.compactMap { session in
                session.delegation.map { "@\(session.label): \($0.scopePhrase)" + ($0.note.map { " (note: \($0))" } ?? "") }
            }
            return .success(text: handled.isEmpty ? "No sessions are handed to Naib." : handled.joined(separator: "\n"))
        }
        guard let target = resolve(request.target) else { return notFound(request.target) }
        switch request.text {
        case "handle":
            guard target.kind.isAgent, !target.isNaib else { return .failure("only other makers' waits can be handed over") }
            let scope: Delegation.Scope
            switch request.label {
            case "turn":
                scope = .turn
            case "count":
                guard let count = request.count, (1...50).contains(count) else { return .failure("count must be 1–50") }
                scope = .count(count)
            case "minutes":
                guard let minutes = request.count, (1...1440).contains(minutes) else { return .failure("minutes must be 1–1440") }
                scope = .until(Date().addingTimeInterval(TimeInterval(minutes * 60)))
            default:
                return .failure("scope must be turn, count, or minutes")
            }
            let note = String(sanitizeMessage(request.note ?? "").trimmingCharacters(in: .whitespacesAndNewlines).prefix(500))
            let waiting = store.delegate(target, scope: scope, note: note.isEmpty ? nil : note)
            var text = "handling @\(target.label)'s waits \(target.delegation?.scopePhrase ?? ""). Sandtrout messages you when it waits; "
                + "the user is notified if you don't answer within \(Int(Delegation.fallback)) s."
            if let waiting { text += " It is waiting now: \(waiting). read_terminal it, then answer." }
            return .success(text: text)
        case "stop":
            guard target.delegation != nil else { return .failure("@\(target.label) isn't handed to Naib") }
            store.stopDelegating(target, why: isUser ? "the user stopped it" : "Naib stopped", tellNaib: isUser)
            return .success(text: "stopped handling @\(target.label)")
        default:
            return .failure("delegate takes handle, stop, or list")
        }
    }

    /// Phone Mode: Naib turns it on when the user, away from the Mac, asks it to. It lets every
    /// agent's ordinary requests through, so another agent's word that they left isn't enough.
    private func phoneMode(_ request: ControlRequest) -> ControlResponse {
        switch request.text {
        case "on":
            if callerNaib != nil, !store.isPhoneModeOn, store.userRequestRefusal(true) != nil {
                return .failure("Phone Mode stays off: only the user turns it on, and this turn began with, or was joined by, "
                    + "a message from a maker or Sandtrout. Ask the user; if they say yes, call phone_mode on in the turn their answer starts")
            }
            store.setPhoneMode(true)
            return .success(text: "Phone Mode on: Sandtrout approves makers' ordinary requests; every maker's questions and risky requests come to you.")
        case "off":
            store.setPhoneMode(false)
            return .success(text: "Phone Mode off: makers' waits go to the user again.")
        case "status":
            return .success(text: store.phoneModeSince.map { "Phone Mode on since \($0.formatted(date: .omitted, time: .shortened))" } ?? "Phone Mode off")
        default:
            return .failure("phone mode takes on, off, or status")
        }
    }

    /// answer_prompt: approve or deny a permission request of a session handed to Naib.
    private func answerForNaib(_ request: ControlRequest) -> ControlResponse {
        guard let target = resolve(request.target) else { return notFound(request.target) }
        guard let answer = PromptAnswer(rawValue: request.text ?? "") else {
            return .failure("answer must be approve, always, or deny")
        }
        let reason = request.label.map(sanitizeMessage).flatMap { $0.isEmpty ? nil : $0 }
        if let mismatch = store.requestMismatch(target, request.requestID) { return .failure(mismatch.description) }
        switch store.answerForNaib(target, answer, reason: reason, userApproved: request.userApproved == true) {
        case .success(let text): return .success(text: text)
        case .failure(let error): return .failure(error.description)
        }
    }

    /// Naib's hands on an agent: pick a question's option, trust its folder, sign it in, or stop
    /// its turn. Only Naib, and only where the store allows (Phone Mode, a handed-over session,
    /// or what the user just asked for). Restart, interrupt and choose also take several
    /// terminals or a pattern (`targets`), each answered on its own line.
    private func actForNaib(_ request: ControlRequest, reply: @escaping ControlServer.Reply) {
        guard callerNaib != nil else { reply(.failure("only Naib acts on makers")); return }
        if request.targets?.isEmpty == false { actOnMany(request, reply: reply); return }
        guard let target = resolve(request.target) else { reply(notFound(request.target)); return }
        actForNaib(on: target, request) { result in
            switch result {
            case .success(let text): reply(.success(text: text))
            case .failure(let error): reply(.failure(error.description))
            }
        }
    }

    func actForNaib(on target: TerminalSession, _ request: ControlRequest,
                    completion send: @escaping (Result<String, DelegationError>) -> Void) {
        let userApproved = request.userApproved == true
        let userRequested = request.userRequested == true
        switch request.text {
        case "choose":
            let options = request.options ?? request.count.map { [$0] } ?? []
            store.chooseForNaib(target, options: options, userApproved: userApproved, userRequested: userRequested, completion: send)
        case "trust":
            send(store.trustForNaib(target, userApproved: userApproved, userRequested: userRequested))
        case "signin":
            store.signInForNaib(target, userRequested: userRequested, completion: send)
        case "interrupt":
            store.interruptForNaib(target, hard: request.hard == true, userRequested: userRequested, completion: send)
        case "keys":
            store.pressKeysForNaib(target, keys: request.keys ?? [], userApproved: userApproved, userRequested: userRequested, completion: send)
        case "type":
            store.typeForNaib(target, text: request.label ?? "", submit: request.submit ?? true, userApproved: userApproved,
                               userRequested: userRequested, completion: send)
        case "restart":
            send(store.restartForNaib(target, userRequested: userRequested))
        case "mode":
            guard let mode = request.mode.flatMap(PermissionMode.init(rawValue:)) else {
                send(.failure(DelegationError("mode must be one of: " + PermissionMode.allCases.map(\.rawValue).joined(separator: ", "))))
                return
            }
            store.setModeForNaib(target, mode: mode, userApproved: userApproved, userRequested: userRequested, completion: send)
        default:
            send(.failure(DelegationError("act must be choose, trust, signin, interrupt, keys, type, restart or mode")))
        }
    }

    /// Closing ends a process and whatever it hadn't saved. The user confirms each close in Sandtrout,
    /// unless they asked Naib for it directly (`userRequested`). Either way, an agent that is still
    /// busy, or whose work isn't known to be safe, stays open until the user, told exactly that,
    /// says to close it anyway (`force`). Phone Mode changes none of this.
    private func closeForNaib(_ request: ControlRequest, reply: @escaping ControlServer.Reply) {
        if request.targets?.isEmpty == false { closeMany(request, reply: reply); return }
        guard let target = resolve(request.target) else { reply(notFound(request.target)); return }
        closeForNaib(target, request) { result in
            switch result {
            case .success(let text): reply(.success(text: text))
            case .failure(let error): reply(.failure(error.description))
            }
        }
    }

    func closeForNaib(_ target: TerminalSession, _ request: ControlRequest,
                      completion: @escaping (Result<String, DelegationError>) -> Void) {
        guard !target.isNaib else { return completion(.failure(DelegationError("Naib can't close itself"))) }
        let userRequested = request.userRequested == true
        if let refusal = store.userRequestRefusal(userRequested, .close, on: target) { return completion(.failure(refusal)) }
        let spec = target.spec
        guard spec.kind.isAgent else { return close(target, request, completion: completion) }
        DispatchQueue.global(qos: .userInitiated).async {
            let work = CloseRisk.Work.check(spec)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    let risk = CloseRisk.of(target, work: work)
                    if !risk.isEmpty, let refusal = closeRefusal(target, risk, force: userRequested && request.force == true) {
                        return completion(.failure(refusal))
                    }
                    close(target, request, completion: completion)
                }
            }
        }
    }

    /// Nil when the user, knowing these risks, said to close it anyway.
    private func closeRefusal(_ target: TerminalSession, _ risk: CloseRisk, force: Bool) -> DelegationError? {
        // A yes covers what it was told of, in this turn of the agent's, and one close. Anything
        // else at risk by now is asked about, and what is no longer at risk is forgotten.
        let prefix = "\(target.id)|close|"
        let keys = risk.things.map { "\(prefix)\(target.turnLog.number)|\($0)" }
        store.naibConsent.forget(prefix: prefix, except: Set(keys))
        let ask = NaibAsk(key: keys[0], alsoNeeds: Array(keys.dropFirst()),
                          what: "closing it anyway (\(risk.text))",
                          question: "Close @\(target.label) anyway? \(risk.text.prefix(1).uppercased() + risk.text.dropFirst()).",
                          then: "close_terminal again with user_requested and force true")
        if let refusal = store.consentRefusal(ask, userApproved: force, session: target) {
            return DelegationError("@\(target.label) left open: \(risk.text). \(refusal.description)")
        }
        store.naibConsent.forget(prefix: prefix)
        return nil
    }

    private func close(_ target: TerminalSession, _ request: ControlRequest, completion: @escaping (Result<String, DelegationError>) -> Void) {
        if request.userRequested == true { return closeNow(target, completion: completion) }
        // Nobody is at the Mac to answer the sheet, and Phone Mode is no yes to a close.
        guard !store.isPhoneModeOn else {
            return completion(.failure(DelegationError("@\(target.label) left open: closing is the user's call. "
                + "Ask them; if they say yes, call close_terminal again with user_requested true")))
        }
        confirmClose(target, call: request.call, completion: completion)
    }

    private func closeNow(_ target: TerminalSession, completion: @escaping (Result<String, DelegationError>) -> Void) {
        guard store.sessions.contains(where: { $0.id == target.id }) else {
            return completion(.success("@\(target.label) was already closed"))
        }
        target.record(.note, "Closed by Naib at the user's request")
        store.close(target)
        completion(.success("closed @\(target.label)"))
    }

    private func confirmClose(_ target: TerminalSession, call: String?, completion: @escaping (Result<String, DelegationError>) -> Void) {
        store.askUserForEach("Naib wants to close @\(target.label)", abbreviateHome(target.spec.workPath),
                             key: "close|\(target.id)", call: call, declined: "the user kept @\(target.label) open",
                             unanswered: "@\(target.label) stays open") { [store] refusal in
            if let refusal { return completion(.failure(refusal)) }
            // It may have been closed while the sheet was up.
            guard store.sessions.contains(where: { $0.id == target.id }) else {
                return completion(.success("@\(target.label) was already closed"))
            }
            store.close(target)
            completion(.success("closed @\(target.label)"))
        }
    }

    /// Any of: a layout, a terminal to bring to the front, and the grid's exact tiles.
    private func arrange(_ request: ControlRequest) -> ControlResponse {
        var layout: LayoutMode?
        if let text = request.text, !text.isEmpty {
            guard let mode = LayoutMode(rawValue: text) else { return .failure("layout must be focus, split, or grid") }
            layout = mode
        }
        var focus: TerminalSession?
        if let target = request.target, !target.isEmpty {
            guard let session = resolve(target) else { return notFound(target) }
            guard !session.spec.isSubagent else { return .failure("open its terminal first") }
            guard !session.isNaib else { return .failure("Naib stays in the sidebar; focus another terminal") }
            focus = session
        }
        var tiles: LayoutNode?
        if let spec = request.tiles {
            if let layout, layout != .grid { return .failure("tiles arrange the grid; leave layout out or pass grid") }
            var seen = Set<UUID>()
            switch tileNode(spec, seen: &seen) {
            case .success(let node): tiles = node
            case .failure(let error): return .failure(error.message)
            }
            if let focus, !seen.contains(focus.id) { return .failure("@\(focus.label) isn't one of the tiles") }
            layout = .grid
        }
        guard layout != nil || focus != nil || tiles != nil else { return .failure("pass a layout, a terminal to focus, or tiles") }
        if let focus { store.wake(focus) }
        store.arrange(layout: layout, focus: focus, tiles: tiles)
        return .success(text: "arranged")
    }

    private struct TileError: Error { let message: String }

    /// Labels resolve to sessions; each may appear once, and Naib never takes a tile.
    private func tileNode(_ spec: TileSpec, seen: inout Set<UUID>) -> Result<LayoutNode, TileError> {
        if let label = spec.terminal {
            guard let session = resolve(label) else { return .failure(TileError(message: notFound(label).error ?? "unknown terminal")) }
            guard !session.spec.isSubagent else { return .failure(TileError(message: "open its terminal first")) }
            guard !session.isNaib else { return .failure(TileError(message: "Naib stays in the sidebar; leave it out of the tiles")) }
            guard !session.isDetached else { return .failure(TileError(message: "@\(session.label) is in its own window; detach_terminals back first")) }
            guard seen.insert(session.id).inserted else { return .failure(TileError(message: "@\(session.label) appears twice")) }
            return .success(.leaf(session.id))
        }
        let axis: LayoutAxis
        switch spec.split {
        case "row": axis = .horizontal
        case "column": axis = .vertical
        default: return .failure(TileError(message: "each tile is a terminal label or a split of \"row\" or \"column\""))
        }
        let children = spec.children ?? []
        let sizes = spec.sizes ?? Array(repeating: 1, count: children.count)
        guard sizes.count == children.count, sizes.allSatisfy({ $0 > 0 }) else {
            return .failure(TileError(message: "sizes needs one positive number per child"))
        }
        var pairs: [(weight: Double, node: LayoutNode)] = []
        for (size, child) in zip(sizes, children) {
            switch tileNode(child, seen: &seen) {
            case .success(let node): pairs.append((size, node))
            case .failure(let error): return .failure(error)
            }
        }
        guard let node = LayoutNode.split(axis, pairs) else { return .failure(TileError(message: "a split needs children")) }
        return .success(node)
    }

    private func send(_ request: ControlRequest) -> ControlResponse {
        if isUser, let group = request.target.flatMap(addressedGroup) {
            guard let missed = store.sayToGroup(group.id, request.text ?? "") else { return .failure("message is empty") }
            let left = missed.map { "@" + $0 }.joined(separator: ", ")
            if missed.count == store.everyone(in: group).count { return .failure("not sent: \(left) can't take messages now") }
            return .success(text: "sent to \(group.address)" + (left.isEmpty ? "" : ", but not to \(left)"))
        }
        guard let target = resolve(request.target) else { return notFound(request.target) }
        let text = sanitizeMessage(request.text ?? "")
        guard !text.isEmpty else { return .failure("message is empty") }
        guard isUser else { return .failure(readOnlyRefusal) }
        let delivery = target.post(text, submit: request.submit ?? true, from: nil)
        return delivery.accepted ? .success(text: delivery.reply) : .failure(delivery.reply)
    }

    /// send_message. The answer waits for Return to be pressed (a moment), so "delivered" is true
    /// when it is said.
    private func sendFromAgent(_ request: ControlRequest, reply: @escaping ControlServer.Reply) {
        guard let sender = callerAgent else { return reply(.failure("not allowed from a detached process")) }
        if request.target?.hasPrefix("#") == true { return reply(sendToGroup(request, from: sender)) }
        guard let target = resolve(request.target) else { return reply(notFound(request.target)) }
        let text = sanitizeMessage(request.text ?? "")
        if let refusal = sendRefusal(text, label: request.target, from: sender, to: target) { return reply(.failure(refusal)) }
        let delivery = post(text, from: sender, to: target)
        guard delivery.accepted else { return reply(.failure(delivery.reply)) }
        guard delivery.outcome == .delivered else {
            return reply(.success(text: delivery.reply + (sender.isNaib && delivery.outcome == .queued ? dialogHint(target) : "")))
        }
        let label = target.label
        target.whenReturned(delivery.id) { result in
            switch result {
            case .submitted:
                reply(.success(text: delivery.reply))
            case .waiting(let why):
                reply(.success(text: "Queued (message \(delivery.id)): NOT delivered yet; \(why). You'll be told when it lands, or if it can't."))
            case .uncertain:
                reply(.success(text: "Delivery of \(delivery.id) to @\(label) is unknown. Check the conversation before resending. Sandtrout won't retry it."))
            }
        }
    }

    /// The group "#name" means, if it is an address of one.
    private func addressedGroup(_ target: String) -> SessionGroup? {
        target.hasPrefix("#") ? store.group(named: target) : nil
    }

    /// send_message to "#research": every other member gets it, each as a message of its own. Only
    /// the group's agents and Naib write to it.
    private func sendToGroup(_ request: ControlRequest, from sender: TerminalSession) -> ControlResponse {
        let mine = store.group(of: sender)
        guard let group = request.target.flatMap(addressedGroup), sender.isNaib || group.id == mine?.id else {
            return .failure("not sent: " + (mine.map { "you can write to your own ring, \($0.address)" } ?? (sender.isNaib
                ? "no such ring; the group tool lists them" : "you're in no ring. Send to a terminal by its label")))
        }
        let text = sanitizeMessage(request.text ?? "")
        // Being in the group is what lets a helper write to one it wasn't started by.
        let others = store.everyone(in: group).filter { $0.id != sender.id }
        guard !others.isEmpty else { return .failure("not sent: nobody else is in \(group.address)") }
        var lines: [String] = [], missed: [String] = []
        var deliveries: [GroupDeliveries.Recipient] = []
        for target in others {
            let refusal = sendRefusal(text, label: nil, from: sender, to: target)
            let delivery = refusal == nil ? post(text, from: sender, to: target, group: group) : nil
            if let delivery, delivery.accepted { deliveries.append(.init(target, delivery)) }
            else { missed.append(target.label) }
            // An agent on the server isn't told who runs on the Mac.
            let isSeen = !sender.spec.isCloud || target.spec.isCloud && CloudRegistry.project(of: target.id) == CloudRegistry.project(of: sender.id)
            lines.append(isSeen ? refusal ?? delivery?.reply ?? "" : delivery?.accepted == true ? "sent to another member" : "another member can't take messages now")
        }
        guard missed.count < others.count else { return .failure(lines.joined(separator: "; ")) }
        let message = GroupMessage(from: sender.label, text: text, missed: missed.isEmpty ? nil : missed)
        store.groupDeliveries.record(deliveries, for: message)
        store.note(message, in: group.id)
        return .success(text: "\(group.address): " + lines.joined(separator: "; "))
    }

    private func post(_ text: String, from sender: TerminalSession, to target: TerminalSession, group: SessionGroup? = nil) -> Delivery {
        let place = group.map { ", to all of ring \($0.address)" } ?? ""
        let framed = agentMessagePrefix + "\(sender.label) (\(sender.kind.displayName), via Sandtrout\(place)): \(singleLine(text))"
        let midTurn = target.state == .working
        let delivery = target.post(framed, from: MessageSender(sender))
        guard delivery.accepted else { return delivery }
        // An answer goes to whoever wrote, also if another terminal takes the label meanwhile.
        store.addressBook.known[target.id, default: [:]][sender.label] = sender.id
        if sender.spec.delegatedBy?.session == target.id { sender.delegatedReport.messagedParent(delivery.id) }
        // Naib hears the reply to what it sent, without having to ask for a watch.
        if sender.isNaib, !target.isNaib, store.naibWatches[target.id] == nil {
            store.naibWatches[target.id] = ""
        }
        if sender.isNaib, midTurn { store.naibBrain.sentMidTurn.insert(target.id) }
        return delivery
    }

    /// Why this message doesn't go out at all, or nil.
    private func sendRefusal(_ text: String, label: String?, from sender: TerminalSession, to target: TerminalSession) -> String? {
        if text.isEmpty { return "message is empty" }
        if sender.id == target.id { return "that's this terminal" }
        guard target.kind.isAgent else {
            return "@\(target.label) is a \(target.kind.displayName.lowercased()); makers can read it or restart it, not type into it"
        }
        if let refusal = MessageLimit.refusal(text) { return refusal }
        if let label, UUID(uuidString: label) == nil,
           let refusal = store.reusedLabelRefusal(label, from: sender, to: target) { return refusal }
        // Naib writes for the user.
        if !sender.isNaib, let wait = store.addressBook.secondsToWait(from: sender.id, to: target.id) {
            return "not sent: that's over \(AddressBook.perMinute) messages to @\(target.label) in a minute. "
                + "Wait \(wait) s, and put what's left in one message"
        }
        return nil
    }

    /// Queued behind a dialog, the message waits on whoever answers it: say so, with the choices,
    /// so Naib answers the dialog instead of assuming the message went through.
    private func dialogHint(_ target: TerminalSession) -> String {
        guard target.dialogOnScreen else { return "" }
        let menu = PromptScreen.menu(target.surface.readViewport(), kind: target.kind)
        let choices = menu.isEmpty ? "" : " Its choices: " + menu.map { "\($0.number). \($0.text)" }.joined(separator: "; ") + "."
        return ". @\(target.label) is showing a dialog, so the message waits until it's answered."
            + choices + " Answer it with choose_option or press_keys, or read_terminal to see it."
    }

    /// Agents can read agents and servers. Shell scrollback can hold secrets, so only the user
    /// reads shells.
    private func read(_ request: ControlRequest, reply: @escaping ControlServer.Reply) {
        if let group = request.target.flatMap(addressedGroup),
           isUser || callerNaib != nil || callerAgent.flatMap(store.group(of:))?.id == group.id {
            return reply(.success(text: store.groupFeed(group, last: max(1, min(request.lines ?? 40, SessionGroup.messagesKept)))))
        }
        guard let target = resolve(request.target) else { return reply(notFound(request.target)) }
        if !isUser && target.kind == .shell && target.id != callerSession?.id {
            return reply(.failure("@\(target.label) is a shell; makers can't read shells"))
        }
        if callerNaib != nil { store.naibSaw(store.consentKeys(target)) }
        if !isUser { return readForAgent(target, request, reply: reply) }
        let lines = max(1, min(request.lines ?? 60, 2000))
        let screen = shown(target, lines: lines)
        // Fullscreen agents hold one screenful; a read asking for more gets the conversation's
        // tail from the transcript above the screen.
        answerRead(conversationSource(of: target), reply: reply) { source in
            AgentTranscript.compose(conversation: source?.conversation(beside: screen, lines: lines) ?? [], screen: screen, lines: lines)
        }
    }

    /// The last lines a terminal shows. Asleep, it holds a bare shell; the agent's last screen is
    /// what was asked for.
    func shown(_ target: TerminalSession, lines: Int) -> String {
        guard let kept = target.asleepScreen else { return target.surface.readText(lastLines: lines) }
        return kept.split(separator: "\n", omittingEmptySubsequences: false).suffix(lines).joined(separator: "\n")
    }

    /// Where an agent's transcript is to be found; nil when it has none on this Mac.
    func conversationSource(of target: TerminalSession) -> ConversationSource? {
        guard !target.spec.isCloud, target.kind.adapter != nil, let id = target.spec.agentSessionId else { return nil }
        let root = AccountStore.shared.given(target.spec.account, kind: target.kind).homeDirectory
        return ConversationSource(kind: target.kind, id: id, cwds: [target.spec.workPath, expandTilde(target.spec.cwd)], root: root)
    }

    /// Replies with `text`, made off the main thread when there is a transcript to read. It works on
    /// copies only, so the terminal may close meanwhile and the caller still gets what it showed.
    func answerRead(_ source: ConversationSource?, reply: @escaping ControlServer.Reply,
                    text: @escaping @Sendable (ConversationSource?) -> String) {
        guard let source else { return reply(.success(text: text(nil))) }
        DispatchQueue.global(qos: .userInitiated).async { reply(.success(text: text(source))) }
    }

    /// Agents rename only themselves, never over a name the user chose, and never onto a label
    /// someone else answers to.
    private func rename(_ request: ControlRequest) -> ControlResponse {
        guard let label = request.label, !normalizeLabel(label).isEmpty else {
            return .failure("pass label: the new short kebab-case name, e.g. \"auth-refactor\"")
        }
        if let me = callerAgent {
            if let target = request.target, !target.isEmpty, resolve(target)?.id != me.id {
                return .failure("makers can only rename their own terminal")
            }
            guard me.spec.agentMayRename else { return .failure("the user named this terminal @\(me.label); keep it") }
            guard me.isNaib || !NaibName.isMeant(by: label) else { return .failure("@\(normalizeLabel(label)) is the user's organizer; take another name") }
            if let holder = store.find(label), holder.id != me.id {
                return .failure("@\(normalizeLabel(label)) is taken by another terminal")
            }
            if store.isReserved(normalizeLabel(label)) { return .failure("@\(normalizeLabel(label)) was recently used by another terminal") }
            let old = me.label
            let new = store.rename(me, to: label, source: .agent) ?? old
            return .success(text: new == old ? "already @\(new)" : "renamed @\(old) → @\(new). Other terminals can still reach you at @\(old).")
        }
        guard isUser else { return .failure(readOnlyRefusal) }
        guard let target = resolve(request.target) else { return notFound(request.target) }
        let new = store.rename(target, to: label, source: .user)
        return .success(text: "@\(new ?? target.label)")
    }

    private func restart(_ request: ControlRequest) -> ControlResponse {
        guard let target = resolve(request.target) else { return notFound(request.target) }
        guard isUser else { return .failure(readOnlyRefusal) }
        target.restart()
        return .success(text: "restarted @\(target.label)")
    }

    // MARK: - Approvals

    /// PermissionRequest hook: hold the hook open until the user decides in Sandtrout, the agent
    /// moves on (answered in its own terminal), or the hook times out.
    private func handlePermission(_ request: ControlRequest, reply: @escaping ControlServer.Reply) {
        guard let agent = callerAgent else {
            reply(.success())   // no decision: the CLI's own prompt handles it
            return
        }
        store.registerApproval(for: agent, source: request.source ?? "claude", payload: request.payload ?? "{}", reply: reply)
    }

}

/// Newlines would submit early in most TUIs; flatten so one message is one prompt.
func singleLine(_ text: String) -> String {
    text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.joined(separator: " ⏎ ")
}

/// Strips control characters (ESC, bracketed-paste markers, C0/C1) and bidi overrides from text
/// that will be typed into a terminal or shown in the UI. Newlines and tabs survive. Never shortens
/// it: where there is a limit, the caller refuses what is over it (`MessageLimit`).
func sanitizeMessage(_ text: String) -> String {
    let bidi: ClosedRange<UInt32> = 0x202A...0x202E
    let isolates: ClosedRange<UInt32> = 0x2066...0x2069
    let scalars = text.unicodeScalars.filter { scalar in
        let value = scalar.value
        if value == 0x0A || value == 0x09 { return true }
        if value < 0x20 || (0x7F...0x9F).contains(value) { return false }
        return !bidi.contains(value) && !isolates.contains(value)
    }
    return String(String.UnicodeScalarView(scalars))
}

/// How Sandtrout starts a message it types into an agent on another agent's behalf.
let agentMessagePrefix = "Message from @"
/// How Sandtrout starts a note of its own to an agent (a receipt, a digest).
let sandtroutNotePrefix = "Sandtrout: "

func isAgentMessage(_ prompt: String) -> Bool {
    prompt.hasPrefix(agentMessagePrefix)
}
