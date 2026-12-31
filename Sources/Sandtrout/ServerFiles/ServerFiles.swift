import Foundation

/// Files on an agent's server: looked at, read and put there by one small program that runs there.
/// The server decides again what may be read: a path is only followed when what it leads to is in
/// the login's home, links included. Paths and contents travel on stdin, never in arguments.
struct ServerFiles: Sendable {
    /// Runs a command on the server with this as its input.
    typealias Run = @Sendable (_ command: String, _ input: String, _ seconds: Int) async throws -> BoxCommandResult

    let run: Run

    enum Kind: String, Decodable, Sendable { case folder, image, pdf, html, text, other }

    struct Entry: Decodable, Equatable, Sendable {
        var name: String
        var isFolder: Bool
        var size: Int
    }

    /// What a path leads to.
    struct Item: Decodable, Equatable, Sendable {
        var path: String
        var kind: Kind
        var mime: String
        var size: Int
        /// Changes with the file, so parts read one after another belong together.
        var stamp: String
        var entries: [Entry]?
        /// The folder holds more than was listed.
        var isCut: Bool?

        var name: String { (path as NSString).lastPathComponent }
    }

    enum Failure: Error, Equatable {
        case missing, outside, unreadable, changed, tooLarge(Int), server(String)
    }

    private struct Request: Encodable {
        var op: String
        var path: String?
        var stamp: String?
        var offset: Int?
        var count: Int?
        var id: String?
        var name: String?
        var data: String?
        var last: Bool?
    }

    private struct Reply: Decodable {
        var error: String?
        var item: Item?
        var data: String?
        var path: String?
    }

    /// One part per command: ssh carries text here, and a slow line gets through a part in time.
    static let part = 4 * 1024 * 1024
    static let mostToSave = 1024 * 1024 * 1024
    static let mostToSend = 200 * 1024 * 1024

    func look(at path: String) async throws -> Item {
        guard let item = try await ask(Request(op: "look", path: path)).item else { throw Failure.server("no answer") }
        return item
    }

    /// The file from its start, `limit` bytes at most, handed over part by part.
    func read(_ item: Item, limit: Int, each: (Data) throws -> Void) async throws {
        let end = min(item.size, limit)
        var offset = 0
        while offset < end {
            try Task.checkCancellation()
            let request = Request(op: "read", path: item.path, stamp: item.stamp, offset: offset, count: min(Self.part, end - offset))
            guard let data = try await ask(request).data.flatMap({ Data(base64Encoded: $0) }), !data.isEmpty else { throw Failure.changed }
            try each(data)
            offset += data.count
        }
    }

    /// Puts a file of this Mac into the login's own folder for attachments and returns its path there.
    func send(_ file: URL, as name: String, id: String = UUID().uuidString.lowercased()) async throws -> String {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        let size = Int(try handle.seekToEnd())
        guard size <= Self.mostToSend else { throw Failure.tooLarge(Self.mostToSend) }
        try handle.seek(toOffset: 0)
        var offset = 0
        while true {
            try Task.checkCancellation()
            let data = try handle.read(upToCount: Self.part) ?? Data()
            let isLast = offset + data.count >= size || data.isEmpty
            let reply = try await ask(Request(op: "put", offset: offset, id: id, name: name, data: data.base64EncodedString(), last: isLast))
            offset += data.count
            guard isLast else { continue }
            guard let path = reply.path else { throw Failure.server("no path") }
            return path
        }
    }

    private func ask(_ request: Request) async throws -> Reply {
        let input = String(decoding: try JSONEncoder().encode(request), as: UTF8.self)
        let result = try await run(Self.command, input, 120)
        guard result.succeeded, let reply = try? JSONDecoder().decode(Reply.self, from: Data(result.stdout.utf8)) else {
            throw Failure.server(result.timedOut ? "The server took too long." : BoxText.printable(String(result.stderr.suffix(200))))
        }
        switch reply.error {
        case nil: return reply
        case "missing"?: throw Failure.missing
        case "outside"?: throw Failure.outside
        case "unreadable"?: throw Failure.unreadable
        case "changed"?: throw Failure.changed
        case let other?: throw Failure.server(BoxText.printable(String(other.prefix(200))))
        }
    }

    static let command = "exec /usr/bin/python3 -I -c " + shellQuote(script)

    /// A file is opened first and judged by what was opened, so nothing can be swapped in between.
    static let script = #"""
    import base64, json, os, re, stat, sys
    home = os.path.realpath(os.environ["HOME"])

    class Refused(Exception): pass

    def inside(path): return path == home or path.startswith(home + "/")

    def real(fd, path):
        try: return os.readlink("/proc/self/fd/%d" % fd)
        except OSError: return os.path.realpath(path)

    def opened(path):
        # Asked before it is opened too: opening a device or a pipe can do something by itself.
        if not inside(os.path.realpath(path)): raise Refused("outside")
        try: fd = os.open(path, os.O_RDONLY | os.O_NONBLOCK | os.O_CLOEXEC | os.O_NOCTTY)
        except FileNotFoundError: raise Refused("missing")
        except NotADirectoryError: raise Refused("missing")
        except OSError: raise Refused("unreadable")
        where, info = real(fd, path), os.fstat(fd)
        if not inside(where): raise Refused("outside")
        if not (stat.S_ISREG(info.st_mode) or stat.S_ISDIR(info.st_mode)): raise Refused("unreadable")
        return fd, where, info

    def stamp(info): return "%d-%d-%d" % (info.st_ino, info.st_size, info.st_mtime_ns)

    def names(path):
        # "main.py:12:5" names a line, and a sentence may end right behind a path.
        yield path
        for end in (r"(:\d+){1,2}:?$", r"[.,;:)\]'\"]+$"):
            shorter = re.sub(end, "", path)
            if shorter != path: yield shorter

    def find(path):
        for name in names(path):
            if os.path.lexists(name): return opened(name)
        return opened(path)

    IMAGES = ((b"\x89PNG\r\n\x1a\n", "image/png"), (b"\xff\xd8\xff", "image/jpeg"), (b"GIF8", "image/gif"))

    def kind(name, head):
        for magic, mime in IMAGES:
            if head.startswith(magic): return "image", mime
        if head[:4] == b"RIFF" and head[8:12] == b"WEBP": return "image", "image/webp"
        if head.startswith(b"%PDF-"): return "pdf", "application/pdf"
        if b"\0" in head: return "other", "application/octet-stream"
        try: head.decode("utf-8")
        except UnicodeDecodeError as error:
            # A letter may be cut in half at the end of what was read.
            if error.start < len(head) - 3: return "other", "application/octet-stream"
        end = os.path.splitext(name)[1].lower()
        if end == ".svg": return "image", "image/svg+xml"
        if end in (".html", ".htm"): return "html", "text/html"
        return "text", "text/plain"

    def listed(fd, where):
        entries = []
        for name in os.listdir(fd):
            try: info = os.stat(name, dir_fd=fd)
            except OSError: continue
            entries.append({"name": name.encode("utf-8", "replace").decode(), "isFolder": stat.S_ISDIR(info.st_mode), "size": info.st_size})
        entries.sort(key=lambda e: (not e["isFolder"], e["name"].lower()))
        return entries

    def look(request):
        fd, where, info = find(request["path"])
        try: where.encode()
        except UnicodeEncodeError: raise Refused("Its name isn't UTF-8 text, so Sandtrout can't ask for it.")
        item = {"path": where, "size": info.st_size, "stamp": stamp(info), "kind": "folder", "mime": ""}
        if stat.S_ISDIR(info.st_mode):
            entries = listed(fd, where)
            item["entries"], item["isCut"] = entries[:2000], len(entries) > 2000
        else: item["kind"], item["mime"] = kind(where, os.pread(fd, 8192, 0))
        return {"item": item}

    def read(request):
        fd, where, info = opened(request["path"])
        if not stat.S_ISREG(info.st_mode): raise Refused("unreadable")
        if stamp(info) != request["stamp"]: raise Refused("changed")
        data = os.pread(fd, request["count"], request["offset"])
        if stamp(os.fstat(fd)) != request["stamp"]: raise Refused("changed")
        return {"data": base64.b64encode(data).decode()}

    def put(request):
        if not re.fullmatch(r"[a-f0-9-]{8,36}", request["id"]) or not re.fullmatch(r"[A-Za-z0-9_][A-Za-z0-9._-]{0,99}", request["name"]): raise Refused("bad name")
        folder = home + "/.tako/attachments/" + request["id"]
        # Asked before anything is made: a link there would have it made elsewhere.
        if os.path.realpath(folder) != folder: raise Refused("outside")
        os.makedirs(folder, mode=0o700, exist_ok=True)
        path = folder + "/" + request["name"]
        fd = os.open(path + ".part", os.O_WRONLY | os.O_CREAT | os.O_NOFOLLOW | os.O_CLOEXEC, 0o600)
        with os.fdopen(fd, "wb") as file:
            if os.fstat(fd).st_size != request["offset"]: raise Refused("changed")
            file.seek(request["offset"])
            file.write(base64.b64decode(request["data"]))
        if not request["last"]: return {}
        os.rename(path + ".part", path)
        return {"path": path}

    try: reply = {"look": look, "read": read, "put": put}[(request := json.load(sys.stdin))["op"]](request)
    except Refused as error: reply = {"error": str(error)}
    except OSError as error: reply = {"error": error.strerror or "failed"}
    print(json.dumps(reply))
    """#
}
