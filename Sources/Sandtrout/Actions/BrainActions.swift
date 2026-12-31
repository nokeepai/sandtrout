import Combine
import Foundation

/// What the service can do besides looking after agents: load, settings, tasks, pages.
/// Its owner turns it on there, once, with `"actions": true`.
struct ActionsOff: LocalizedError {
    static let howTo = "The service on your server has its actions turned off. In its folder on the server, put \"actions\": true in config.json and restart the service."
    var errorDescription: String? { Self.howTo }
}

struct ActionProblem: LocalizedError {
    let errorDescription: String?
    init(_ why: String) { errorDescription = why }
}

extension BrainService {
    static let actionsCapability = "actions"
    var canAct: Bool { session.isLive && session.capabilities.contains(Self.actionsCapability) }

    /// The owner's own click, so the service shows no card for it. Throws the reason in plain words.
    func run(_ action: String, _ fields: [String: BrainJSON] = [:]) async throws -> BrainJSON {
        guard session.isLive else { throw ActionProblem(BrainWords.unreachable(status)) }
        guard canAct else { throw ActionsOff() }
        switch await ask(.run(action: action, fields: fields)) {
        case .gave(let json): return json
        case .refused(let why): throw ActionProblem("your server said no: " + BrainWords.clean(why))
        case nil: throw ActionProblem(BrainWords.unreachable(status))
        default: throw ActionProblem("your server didn't say what came of it")
        }
    }

    func serverLoad() async throws -> BrainJSON {
        guard let load = try await run("server.load")["load"] else { throw ActionProblem("the service sent no numbers") }
        return load
    }
}

/// Tells the service which settings agents may ask to change, and their values now.
@MainActor
final class SettingsReporter {
    private let service: BrainService
    private let settings: @MainActor () -> [BrainJSON]
    private let sources: @MainActor () -> [BrainJSON]
    /// The service's memory it went to, and what it said.
    private var told: (epoch: String, settings: [BrainJSON], sources: [BrainJSON])?
    private var isTelling = false
    private var watch: AnyCancellable?

    init(_ service: BrainService, settings: @escaping @MainActor () -> [BrainJSON] = { SettingsTable.report },
         sources: @escaping @MainActor () -> [BrainJSON] = { DataSources.report }) {
        (self.service, self.settings, self.sources) = (service, settings, sources)
        // It comes for every key anybody writes, often many at once.
        watch = NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)
            .debounce(for: .seconds(1), scheduler: RunLoop.main)
            .sink { [weak self] _ in MainActor.assumeIsolated { self?.settingsChanged() } }
    }

    /// Called after every event, so it only looks at the settings when this memory has none yet.
    func serviceChanged() {
        guard service.canAct, told?.epoch != service.session.state.epoch else { return }
        tell()
    }

    func settingsChanged() {
        guard service.canAct, told?.epoch != service.session.state.epoch || told?.settings != settings() || told?.sources != sources() else { return }
        tell()
    }

    private func tell() {
        guard !isTelling, let epoch = service.session.state.epoch else { return }
        let now = settings(), from = sources()
        isTelling = true
        Task {
            let answer = await service.ask(.reportSettings(now, sources: from))
            isTelling = false
            // Refused: the same again would be too. Not connected: the next connection tells it.
            guard answer != nil, answer != .unknown else { return }
            told = (epoch, now, from)
            if settings() != now || sources() != from { settingsChanged() }
        }
    }
}
