import Foundation

/// Gets the numbers for pages. The key goes to the source's own host and no further.
enum DataFetch {
    static let patience: TimeInterval = 10
    static let mostBytes = 256 * 1024
    static let mostRows = 400
    static let longestText = 80

    /// In plain words, and never with an address, a key or what the source wrote.
    enum Problem: Error, Equatable {
        case noKey, badSource, redirect, tooLarge, tooSlow, unreachable, status(Int), notJSON, keyInAnswer, nothingLeft

        var words: String {
            switch self {
            case .noKey: return "the key can't be read from the Keychain"
            case .badSource: return "the source isn't set up right"
            case .redirect: return "the source sent Sandtrout to another address, which it doesn't follow"
            case .tooLarge: return "the source sent more than 256 KB"
            case .tooSlow: return "the source didn't answer within 10 seconds"
            case .unreachable: return "the source can't be reached"
            case .status(401), .status(403): return "the source didn't accept the key"
            case .status(let code): return "the source answered with error \(code)"
            case .notJSON: return "the source didn't send JSON"
            case .keyInAnswer: return "the source sent the key back, so its answer was thrown away"
            case .nothingLeft: return "the source sent none of the fields you allowed"
            }
        }
    }

    typealias Get = @Sendable (URLRequest) async throws -> Data

    static func fetch(_ read: DataRead, of source: DataSource, key: String?, get: Get) async -> Result<BrainJSON, Problem> {
        guard let key, !key.isEmpty else { return .failure(.noKey) }
        guard let request = source.request(read, key: key) else { return .failure(.badSource) }
        do {
            let data = try await get(request)
            guard data.count <= mostBytes else { return .failure(.tooLarge) }
            guard data.range(of: Data(key.utf8)) == nil else { return .failure(.keyInAnswer) }
            guard let json = try? JSONDecoder().decode(BrainJSON.self, from: data) else { return .failure(.notJSON) }
            guard let kept = keep(read.fields, of: json) else { return .failure(.nothingLeft) }
            // It may have been written with escapes, which only shows once it is read.
            guard !holds(key, kept) else { return .failure(.keyInAnswer) }
            return .success(kept)
        } catch let problem as Problem {
            return .failure(problem)
        } catch {
            return .failure((error as? URLError)?.code == .timedOut ? .tooSlow : .unreachable)
        }
    }

    private static func holds(_ key: String, _ json: BrainJSON) -> Bool {
        switch json {
        case .string(let text): return text.contains(key)
        case .array(let values): return values.contains { holds(key, $0) }
        case .object(let fields): return fields.values.contains { holds(key, $0) }
        default: return false
        }
    }

    // MARK: - What passes

    /// Only the listed fields, and of them only numbers, yes or no, and short text. Nil: nothing was left.
    static func keep(_ fields: [String], of json: BrainJSON) -> BrainJSON? {
        keep(fields.map { $0.split(separator: ".").map(String.init)[...] }, of: json)
    }

    private static func keep(_ paths: [ArraySlice<String>], of json: BrainJSON) -> BrainJSON? {
        switch json {
        case .array(let values):
            let kept = values.prefix(mostRows).compactMap { keep(paths, of: $0) }
            return kept.isEmpty && !values.isEmpty ? nil : .array(kept)
        case .object(let fields):
            var kept: [String: BrainJSON] = [:]
            for (name, inside) in Dictionary(grouping: paths.filter { !$0.isEmpty }, by: { $0.first ?? "" }) {
                kept[name] = fields[name].flatMap { keep(inside.map { $0.dropFirst() }, of: $0) }
            }
            return kept.isEmpty ? nil : .object(kept)
        default:
            // Only the end of a path is a value: `days` alone doesn't let through what is in it.
            return paths.contains(where: \.isEmpty) && isPlain(json) ? json : nil
        }
    }

    /// Nothing about a single person: an address of one doesn't pass even in a listed field.
    static func isPlain(_ json: BrainJSON) -> Bool {
        guard case .string(let text) = json else { return json.fields == nil && json.list == nil }
        return text.count <= longestText && text.range(of: "[^\\s@]@[^\\s@]", options: .regularExpression) == nil && SecretScan.reason(text) == nil
    }
}

/// One GET without cookies, cache or stored sign-ins. It follows no redirect, and stops reading at the limit.
final class DataLink: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var body = Data()
    private var problem: DataFetch.Problem?
    private var asker: CheckedContinuation<Data, Error>?

    static let get: DataFetch.Get = { request in try await DataLink().get(request) }

    static func settings(patience: TimeInterval = DataFetch.patience) -> URLSessionConfiguration {
        let settings = URLSessionConfiguration.ephemeral
        settings.httpCookieStorage = nil
        settings.urlCache = nil
        settings.urlCredentialStorage = nil
        settings.httpShouldSetCookies = false
        settings.timeoutIntervalForRequest = patience
        settings.timeoutIntervalForResource = patience
        return settings
    }

    func get(_ request: URLRequest, settings: URLSessionConfiguration = DataLink.settings()) async throws -> Data {
        let session = URLSession(configuration: settings, delegate: self, delegateQueue: nil)
        // It holds its delegate until then.
        defer { session.finishTasksAndInvalidate() }
        let task = session.dataTask(with: request)
        // The session's own limits start again with every byte, or are kept loosely: a source that
        // drips must end too.
        let deadline = Task { [patience = settings.timeoutIntervalForResource] in
            try await Task.sleep(for: .seconds(patience))
            stop(task, .tooSlow)
        }
        defer { deadline.cancel() }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { asker in
                lock.withLock { self.asker = asker }
                task.resume()
            }
        } onCancel: { task.cancel() }
    }

    private func stop(_ task: URLSessionTask, _ why: DataFetch.Problem) {
        lock.withLock { problem = problem ?? why }
        task.cancel()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        // Not even to the same host: the owner named one path.
        completionHandler(nil)
        stop(task, .redirect)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse, completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if (300..<400).contains(status) { stop(dataTask, .redirect) }
        else if status != 200 { stop(dataTask, .status(status)) }
        else if response.expectedContentLength > Int64(DataFetch.mostBytes) { stop(dataTask, .tooLarge) }
        else { return completionHandler(.allow) }
        completionHandler(.cancel)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let isTooMuch = lock.withLock {
            body.append(data)
            return body.count > DataFetch.mostBytes
        }
        if isTooMuch { stop(dataTask, .tooLarge) }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let (asker, problem, body) = lock.withLock {
            defer { self.asker = nil }
            return (self.asker, self.problem, self.body)
        }
        if let failure: Error = problem ?? error { asker?.resume(throwing: failure) } else { asker?.resume(returning: body) }
    }
}
