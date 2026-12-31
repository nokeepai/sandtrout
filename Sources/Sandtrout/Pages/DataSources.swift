import Combine
import CryptoKit
import Foundation

/// One thing pages may ask for by name: a fixed path at a source, and the fields that pass.
struct DataRead: Codable, Equatable, Identifiable, Sendable {
    var name: String
    var path: String
    /// Dots lead into objects, and lists are walked through: `metrics.value` keeps `value` of each metric.
    var fields: [String]
    /// The shortest time between two fetches.
    var seconds: Int
    /// Made up. What agents see, and what a page shows while there is no key.
    var sample: BrainJSON

    var id: String { name }

    static func isName(_ text: String) -> Bool { text.range(of: "\\A[a-z][a-z0-9_]{0,39}\\z", options: .regularExpression) != nil }

    /// What is wrong with it, for the owner. Nil: nothing.
    var problem: String? {
        if !Self.isName(name) { return "“\(name)” can't be a name. Use small letters, digits and _, starting with a letter." }
        if OwnData.names.contains(name) { return "“\(name)” is a name of Sandtrout's own." }
        if path.range(of: "\\A/(?!/)[A-Za-z0-9._~/?&=%:@,+-]{0,500}\\z", options: .regularExpression) == nil || path.contains("..") {
            return "The path of \(name) must start with one / and be a plain address, without spaces."
        }
        if let secret = SecretScan.reason(path) { return "The path of \(name) seems to contain \(secret). The key has its own field." }
        if fields.isEmpty || fields.count > 60 { return "\(name) needs between 1 and 60 fields." }
        if let field = fields.first(where: { $0.range(of: "\\A[A-Za-z0-9_]+(\\.[A-Za-z0-9_]+){0,5}\\z", options: .regularExpression) == nil }) {
            return "“\(field)” can't be a field. Write it like total or days.orders."
        }
        return (30...86_400).contains(seconds) ? nil : "\(name) may be fetched every 30 seconds at the most, and once a day at the least."
    }
}

/// A place numbers come from. Its key is in the Keychain and nowhere else: not here, not in a page,
/// a log or an error.
struct DataSource: Codable, Equatable, Identifiable, Sendable {
    var id = UUID()
    var name: String
    /// `https://` and a host, nothing after it. Empty while the owner hasn't said where it is.
    var address: String
    /// The header that carries the key. For `Authorization` it is sent as a bearer token.
    var header: String
    var reads: [DataRead]

    /// Where the key goes is part of its name in the Keychain: whoever changes the address behind
    /// Sandtrout's back finds no key for it.
    var keyService: String {
        let place = SHA256.hash(data: Data("\(origin ?? "") \(header.lowercased())".utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
        return OurNames.keychainPrefix + "page-data-\(id.uuidString.lowercased())-\(place)"
    }

    /// The address without a path, or nil when it isn't one a key may be sent to.
    var base: URLComponents? {
        guard let parts = URLComponents(string: address.trimmingCharacters(in: .whitespaces)), parts.scheme?.lowercased() == "https",
              let host = parts.host, !host.isEmpty, parts.user == nil, parts.password == nil, ["", "/"].contains(parts.path),
              parts.query == nil, parts.fragment == nil else { return nil }
        var base = URLComponents()
        (base.scheme, base.host, base.port) = ("https", host.lowercased(), parts.port)
        return base
    }

    /// Never the path of a read: only what decides who gets the key.
    var origin: String? { base?.string }

    var problem: String? {
        if name.trimmingCharacters(in: .whitespaces).isEmpty { return "Give it a name." }
        if !address.isEmpty, base == nil { return "The address must be https:// and a host, with nothing after it." }
        if header.range(of: "\\A[A-Za-z][A-Za-z0-9-]{0,59}\\z", options: .regularExpression) == nil
            || ["host", "cookie", "connection", "content-length", "transfer-encoding"].contains(header.lowercased()) {
            return "“\(header)” can't carry a key."
        }
        if Set(reads.map(\.name)).count != reads.count { return "Two of its reads have the same name." }
        return reads.isEmpty ? "It needs at least one thing to read." : reads.lazy.compactMap(\.problem).first
    }

    /// GET and nothing else, to this host and no other.
    func request(_ read: DataRead, key: String) -> URLRequest? {
        guard problem == nil, reads.contains(read), let origin, let url = URL(string: origin + read.path),
              URLComponents(url: url, resolvingAgainstBaseURL: false)?.host?.lowercased() == base?.host, url.scheme == "https", url.user == nil else { return nil }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: DataFetch.patience)
        request.httpMethod = "GET"
        request.httpShouldHandleCookies = false
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(header.lowercased() == "authorization" ? "Bearer " + key : key, forHTTPHeaderField: header)
        return request
    }
}

/// What Sandtrout gives without a key.
enum OwnData {
    static let load = "server_load", schedules = "schedules"
    static let names = [load, schedules]

    static let samples: [String: BrainJSON] = [
        load: .object(["processor_percent": .int(38), "memory_used": .int(21_000_000_000), "memory_total": .int(64_000_000_000),
                       "disk_used": .int(700_000_000_000), "disk_total": .int(1_900_000_000_000)]),
        schedules: .object(["schedules": .array([.object(["name": .string("Nightly tests"), "enabled": .bool(true), "state": .string("succeeded"),
                                                          "finished_at": .int(1_767_171_600), "line": .string("All tests passed.")])])]),
    ]
}

/// The owner's sources, kept without their keys.
@MainActor
final class DataSources: ObservableObject {
    static let shared = DataSources(defaults: .standard)
    static let key = "pageDataSources"
    static let most = 20

    @Published private(set) var sources: [DataSource]
    /// Sources with a key, by id. Asked once, off the main thread, and never read for this.
    @Published private(set) var withKey: Set<UUID> = []
    /// Counts saves by source. A new key alone changes nothing else that can be seen.
    private var saves: [UUID: Int] = [:]
    private let defaults: UserDefaults

    init(defaults: UserDefaults) {
        self.defaults = defaults
        sources = defaults.data(forKey: Self.key).flatMap { try? JSONDecoder().decode([DataSource].self, from: $0) } ?? []
    }

    func lookForKeys() async {
        let known = sources
        let found = await Task.detached { Set(known.filter { Vault.has($0.keyService) }.map(\.id)) }.value
        withKey = found
    }

    struct Found: Equatable, Sendable {
        let source: DataSource
        let read: DataRead
        let saves: Int
    }

    /// Changes when one of these is given a key or another source.
    func turns(_ names: [String]) -> [Int] { names.map { find($0)?.saves ?? 0 } }

    func find(_ name: String) -> Found? {
        for source in sources {
            if let read = source.reads.first(where: { $0.name == name }) { return Found(source: source, read: read, saves: saves[source.id] ?? 0) }
        }
        return nil
    }

    /// `newKey`: nil leaves the one there is. A key stays with the address it was typed for: with
    /// another one it is taken away, so that it can't reach a place the owner didn't mean.
    func save(_ source: DataSource, newKey: String?) throws {
        if let problem = source.problem { throw PageProblem(problem) }
        let others = sources.filter { $0.id != source.id }
        guard others.count < Self.most else { throw PageProblem("There are \(Self.most) sources already.") }
        let taken = Set(others.flatMap(\.reads).map(\.name))
        if let twice = source.reads.first(where: { taken.contains($0.name) }) { throw PageProblem("Another source already gives “\(twice.name)”.") }
        let key = newKey?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let key, !key.isEmpty {
            guard !source.address.isEmpty else { throw PageProblem("Say first which address the key is for.") }
            guard Vault.isPlainToken(key) else { throw PageProblem("That key has characters a header can't carry.") }
        }
        let before = sources.first { $0.id == source.id }
        do {
            let isNew = key?.isEmpty == false
            // The old key goes last: if the Keychain refuses the new one, the source works as before.
            if let key, isNew { try Vault.save(key, service: source.keyService) }
            if let before, before.keyService != source.keyService {
                try Vault.remove(before.keyService)
                withKey.remove(source.id)
            }
            if isNew { withKey.insert(source.id) }
        } catch let error as SecretStoreError { throw PageProblem(error.description) }
        saves[source.id, default: 0] += 1
        store(others + [source])
    }

    /// The key goes first: without it the rest is harmless.
    func remove(_ source: DataSource) throws {
        do { try Vault.remove(source.keyService) } catch let error as SecretStoreError { throw PageProblem(error.description) }
        withKey.remove(source.id)
        store(sources.filter { $0.id != source.id })
    }

    private func store(_ all: [DataSource]) {
        sources = all.sorted { ($0.name.lowercased(), $0.id.uuidString) < ($1.name.lowercased(), $1.id.uuidString) }
        defaults.set(try? JSONEncoder().encode(sources), forKey: Self.key)
    }

    /// The `sources` of `settings.report`: names and made-up samples. Never an address, a path or a value.
    static var report: [BrainJSON] { shared.report }

    var report: [BrainJSON] {
        let own = OwnData.names.compactMap { name in OwnData.samples[name].map { (name, $0) } }
        return (own + sources.flatMap(\.reads).map { ($0.name, $0.sample) }).map { name, sample in
            .object(["name": .string(name), "sample": .string(Self.line(sample))])
        }
    }

    /// The service keeps 300 characters of a sample. One of each list says enough about its shape.
    static func line(_ sample: BrainJSON) -> String {
        func short(_ json: BrainJSON) -> BrainJSON {
            switch json {
            case .array(let values): return .array(values.prefix(1).map(short))
            case .object(let fields): return .object(fields.mapValues(short))
            default: return json
            }
        }
        let coder = JSONEncoder()
        coder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let text = (try? coder.encode(short(sample))).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
        return text.count > 300 ? String(text.prefix(299)) + "…" : text
    }
}
