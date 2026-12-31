import Foundation

/// Carries out what the service can't: it asks, and this window does it while Sandtrout is open. One
/// window takes a request, so nothing happens twice. If Sandtrout quits in between, the service says that
/// nobody knows how it went, and never asks for it again by itself.
@MainActor
final class MacActions {
    struct Result: Equatable, Sendable {
        let worked: Bool
        let text: String
    }

    private let service: BrainService
    private let act: @MainActor (BrainApproval, BrainAction) async -> Result
    /// By the service's memory and the request's id: another window's refusal isn't asked about again.
    private var tried: Set<String> = []
    /// Done while the connection was gone. The service is told once it is back, so nobody has to guess.
    private var untold: [(epoch: String, approval: String, result: Result)] = []

    init(_ service: BrainService, act: @escaping @MainActor (BrainApproval, BrainAction) async -> Result) {
        (self.service, self.act) = (service, act)
    }

    /// After every change. What waited while Sandtrout was closed comes with the snapshot.
    func serviceChanged() {
        guard service.canAct, let epoch = service.session.state.epoch else { return }
        let late = untold
        untold = []
        for (known, approval, result) in late where known == epoch { Task { await tell(approval, result, epoch: epoch) } }
        for request in service.session.state.waitingForMac where tried.insert(epoch + "/" + request.id).inserted {
            Task { await carryOut(request, epoch: epoch) }
        }
    }

    private func carryOut(_ request: BrainApproval, epoch: String) async {
        // Not connected any more: it was never sent, so the next connection may try.
        guard let taken = await service.ask(.takeForMac(approval: request.id)) else {
            tried.remove(epoch + "/" + request.id)
            return
        }
        // Only what came with the taking counts: the yes may have changed the terms since `request`.
        guard case .gave(let json) = taken else { return }
        guard let agreed = json["approval"].flatMap(BrainApproval.init), agreed.id == request.id, agreed.state == .allowed, let action = agreed.action else {
            return await tell(request.id, .init(worked: false, text: "Sandtrout couldn't read what was agreed, so nothing was done."), epoch: epoch)
        }
        await tell(request.id, await act(agreed, action), epoch: epoch)
    }

    private func tell(_ approval: String, _ result: Result, epoch: String) async {
        let told = await service.ask(.finishForMac(approval: approval, worked: result.worked, text: result.text))
        if told == nil { untold.append((epoch, approval, result)) }
    }
}

/// Several notifications of one agent at once, as after Sandtrout was closed: they become one banner, since
/// only one per agent is allowed in a while and the rest would be lost.
@MainActor
final class JoinedNotices {
    private var texts: [String: [String]] = [:]
    private var posts: [String: Task<MacActions.Result, Never>] = [:]

    /// `wait`: seconds until this agent may notify again. What comes in the meantime goes along.
    func add(_ text: String, of agent: String, wait: TimeInterval, post: @escaping @MainActor (String) -> MacActions.Result) async -> MacActions.Result {
        texts[agent, default: []].append(text)
        if let posting = posts[agent] { return await posting.value }
        let posting = Task { @MainActor in
            try? await Task.sleep(for: .seconds(max(0.2, wait)))
            let all = self.texts.removeValue(forKey: agent) ?? []
            self.posts[agent] = nil
            return post(all.joined(separator: " · "))
        }
        posts[agent] = posting
        return await posting.value
    }
}

extension SessionStore {
    /// Looks at each request again itself, whatever the server sent.
    func actForServer(_ request: BrainApproval, _ action: BrainAction, notices: JoinedNotices) async -> MacActions.Result {
        switch action.name {
        case "settings.change":
            guard let key = action.fields["key"]?.text, let value = action.fields["value"]?.text else { return .init(worked: false, text: "The request names no setting.") }
            let change = SettingsTable.change(key, to: value)
            return .init(worked: change.worked, text: change.text)
        case "notify_user":
            guard let agent = request.agentID, let session = brainSession(agent) else { return .init(worked: false, text: "Its card isn't in Sandtrout any more.") }
            let text = BrainWords.clean(action.fields["text"]?.text ?? "").split(whereSeparator: \.isNewline).joined(separator: " ")
            guard !text.isEmpty else { return .init(worked: false, text: "There was nothing to say.") }
            let wait = agentTools.lastNotified[session.id].map { Self.notifyInterval - Date().timeIntervalSince($0) + 0.1 } ?? 0
            return await notices.add(text, of: agent, wait: wait) { [weak self, weak session] all in
                guard let self, let session else { return .init(worked: false, text: "Its card isn't in Sandtrout any more.") }
                switch self.notifyUser(all, from: session) {
                case .success(let reply): return .init(worked: true, text: reply)
                case .failure(let error):
                    session.record(.note, "Couldn't notify the user: \(all)")
                    return .init(worked: false, text: error.description)
                }
            }
        case "mac.chrome":
            return .init(worked: false, text: "This Sandtrout can't hand tasks to the user's Chrome for makers on the server yet. Ask the user to do it.")
        default:
            return .init(worked: false, text: "This version of Sandtrout doesn't know that. The user can update it.")
        }
    }
}
