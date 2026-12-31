import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// A web server on 127.0.0.1 that writes down everything that reaches it, for tests of what must not.
final class TinyServer: @unchecked Sendable {
    struct Answer: Sendable {
        var status = 200
        var headers: [String: String] = [:]
        var body = ""
        var saysLength = true
        /// Keeps the connection open and never finishes.
        var isEndless = false
        static func text(_ body: String) -> Answer { Answer(body: body) }
    }

    private(set) var port: UInt16 = 0
    private let lock = NSLock()
    private var heads: [String] = []
    private var accepted = 0
    private let listener: Int32
    private let reply: @Sendable (String) -> Answer

    /// What each connection said first; empty for one that closed without a word. One that is still
    /// open and silent isn't here yet: `connections` counts it.
    var seen: [String] { lock.withLock { heads } }
    var connections: Int { lock.withLock { accepted } }

    init(_ reply: @escaping @Sendable (String) -> Answer) throws {
        #if canImport(Darwin)
        let opened = socket(AF_INET, SOCK_STREAM, 0)
        #else
        let opened = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
        #endif
        (listener, self.reply) = (opened, reply)
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = UInt32(0x7F00_0001).bigEndian
        var size = socklen_t(MemoryLayout<sockaddr_in>.size)
        let isUp = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(opened, $0, size) == 0 && listen(opened, 16) == 0 && getsockname(opened, $0, &size) == 0 }
        }
        guard isUp else { close(opened); throw CocoaError(.fileReadUnknown) }
        port = UInt16(bigEndian: address.sin_port)
        let door = listener
        Thread.detachNewThread { [weak self] in
            while true {
                let client = accept(door, nil, nil)
                guard client >= 0 else { return }
                guard let self else { close(client); return }
                self.lock.withLock { self.accepted += 1 }
                Thread.detachNewThread { self.serve(client) }
            }
        }
    }

    deinit {
        shutdown(listener, Int32(SHUT_RDWR))
        close(listener)
    }

    private func serve(_ client: Int32) {
        defer { close(client) }
        #if canImport(Darwin)
        var yes: Int32 = 1
        setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))
        #endif
        var bytes = [UInt8](repeating: 0, count: 16_384)
        let count = recv(client, &bytes, bytes.count, 0)
        let head = String(decoding: bytes.prefix(max(0, count)), as: UTF8.self)
        lock.withLock { heads.append(head) }
        guard count > 0 else { return }
        let answer = reply(head)
        var text = "HTTP/1.1 \(answer.status) X\r\nConnection: close\r\n" + answer.headers.map { "\($0): \($1)\r\n" }.joined()
        if answer.saysLength, !answer.isEndless { text += "Content-Length: \(answer.body.utf8.count)\r\n" }
        send(text + "\r\n" + answer.body, to: client)
        while answer.isEndless, send(" ", to: client) { usleep(100_000) }
    }

    @discardableResult private func send(_ text: String, to client: Int32) -> Bool {
        let bytes = Array(text.utf8)
        var sent = 0
        #if canImport(Darwin)
        let flags: Int32 = 0
        #else
        let flags = Int32(MSG_NOSIGNAL)
        #endif
        while sent < bytes.count {
            let count = bytes[sent...].withUnsafeBytes { write in
                #if canImport(Darwin)
                Darwin.send(client, write.baseAddress, write.count, flags)
                #else
                Glibc.send(client, write.baseAddress, write.count, flags)
                #endif
            }
            guard count > 0 else { return false }
            sent += count
        }
        return true
    }
}
