#if canImport(AppKit)
import AppKit
#endif
import Foundation
import XCTest
@testable import Sandtrout

/// What a server agent prints is never trusted: what each link becomes, and that the program reading
/// files on the server, run here for real in a home of its own, stays in that home.
final class ServerFilesTests: XCTestCase {
    private var root: URL!
    private var home: URL { root.appendingPathComponent("home") }
    private let folders = ServerLink.Folders(home: "/home/user", folder: "/home/user/work/web", onMac: "/Users/me/web")

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("server-files-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    }

    override func tearDown() { try? FileManager.default.removeItem(at: root) }

    private func link(_ text: String) -> ServerLink { ServerLink(text, in: folders) }

    private func write(_ name: String, _ data: Data) throws { try data.write(to: home.appendingPathComponent(name)) }

    private func files() -> ServerFiles {
        let home = home.path
        return ServerFiles { command, input, _ in
            let task = Process()
            task.executableURL = URL(fileURLWithPath: "/bin/bash")
            task.arguments = ["-c", command]
            task.environment = ["HOME": home, "PATH": "/usr/bin:/bin"]
            let result = try ChildProcess.run(task, input: Data(input.utf8), capturesErrors: true, timeout: 20)
            return BoxCommandResult(exitCode: result.exitCode.map(Int.init), stdout: String(decoding: result.output, as: UTF8.self),
                                    stderr: String(decoding: result.errors, as: UTF8.self), timedOut: result.timedOut)
        }
    }

    private func failure(_ work: () async throws -> Void) async -> ServerFiles.Failure? {
        do { try await work(); return nil } catch { return error as? ServerFiles.Failure }
    }

    // MARK: - Links

    func testLocalhostIsTheServersOwn() throws {
        for text in ["http://localhost:5173/a?b=1#c", "HTTP://LOCALHOST:5173", "http://127.0.0.1:5173", "http://0.0.0.0:5173/", "http://[::1]:5173/",
                     "http://app.localhost:5173", "https://localhost:5173", "http://127.1.2.3:5173", "http://localhost.:5173", "localhost:5173/a",
                     "http://127.1:5173", "http://2130706433:5173", "http://0x7f.1:5173", "http://0:5173", "http://[::ffff:127.0.0.1]:5173", "http://[::]:5173"] {
            guard case .port(5173, _) = link(text) else { XCTFail("\(text): \(link(text))"); continue }
        }
        for text in ["http://localhost", "https://localhost/", "http://localhost:22", "http://localhost:\(ControlLink.boxPort)"] {
            XCTAssertEqual(link(text), .refused(.systemPort), text)
        }
    }

    func testOtherPagesOpenAsTheyAre() throws {
        for text in ["https://example.com/a", "http://localhost.example.com:5173", "http://localhost@example.com", "http://127.0.0.1.example.com", "http://10.0.0.4:5173",
                     "http://128.0.0.1:5173", "http://[::2]:5173", "http://[2001:db8::1]:5173"] {
            XCTAssertEqual(link(text), .page(try XCTUnwrap(URL(string: text))), text)
        }
    }

    func testPathsAreTheServersAndStayInItsHome() {
        let paths = ["src/a.ts": "/home/user/work/web/src/a.ts", "./a.ts:12:5": "/home/user/work/web/a.ts:12:5", "../api/x": "/home/user/work/api/x", "~/x": "/home/user/x",
                     "~": "/home/user", "/home/user/out/r.html": "/home/user/out/r.html", "file:///home/user/my%20file.pdf": "/home/user/my file.pdf",
                     "file://devbox/home/user/a.png": "/home/user/a.png", "/Users/me/web/a.ts": "/home/user/work/web/a.ts", "Makefile:12": "/home/user/work/web/Makefile:12"]
        for (text, path) in paths { XCTAssertEqual(link(text), .file(path), text) }
        for text in ["/etc/passwd", "../../../../etc/passwd", "/home/user/../other/x", "/home/username/x", "~root/x", "file:///etc/passwd", "file:///home/user/%2e%2e/other/x",
                     "/Applications/Calculator.app", "file:///Applications/Calculator.app", "/Users/me/webs/a", "/Users/me/web/../../../../etc/x", "/../../.."] {
            XCTAssertEqual(link(text), .refused(.outside), text)
        }
    }

    func testNothingStartsAnApp() {
        for text in ["vscode://file/x", "mailto:a@example.com", "javascript:alert(1)", "data:text/html,x", "x-apple.systempreferences:x", "ssh://host", "smb://host/x", "tel:123",
                     "file:a", "file:///home/user/a%00b", "http://", "", " ", "a\u{1B}b", String(repeating: "a", count: 5000)] {
            switch link(text) {
            case .refused: break
            // A name with a dot before its colon is a file of the server at most.
            case .file(let path): XCTAssertTrue(path.hasPrefix("/home/user/"), text)
            default: XCTFail("\(text.prefix(40)): \(link(text))")
            }
        }
    }

    @MainActor func testAPageKeepsItsPathOnTheMacsPort() {
        let page = URL(string: "http://0.0.0.0:5173/a%20b?c=d#e")!
        XCTAssertEqual(ServerLinkOpener.address(page, on: 5174)?.absoluteString, "http://localhost:5174/a%20b?c=d#e")
    }

    // MARK: - On the server

    func testAPathIsLookedAtOnTheServer() async throws {
        try write("a.py", Data("print(1)\n".utf8))
        try write("p.png", Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]))
        try write("page.html", Data("<b>".utf8))
        try write("doc.pdf", Data("%PDF-1.4".utf8))
        try write("fake.png", Data("text".utf8))
        try write("x.bin", Data([0, 1]))
        for (name, kind) in [("a.py", ServerFiles.Kind.text), ("a.py:12:5", .text), ("p.png", .image), ("page.html", .html), ("doc.pdf", .pdf), ("fake.png", .text), ("x.bin", .other)] {
            let item = try await files().look(at: home.path + "/" + name)
            XCTAssertEqual(item.kind, kind, name)
        }
        let folder = try await files().look(at: home.path)
        XCTAssertEqual(folder.entries?.map(\.name), ["a.py", "doc.pdf", "fake.png", "p.png", "page.html", "x.bin"])
        let missing = await failure { _ = try await self.files().look(at: self.home.path + "/no") }
        XCTAssertEqual(missing, .missing)
    }

    func testNothingLeadsOutOfTheHome() async throws {
        let secret = root.appendingPathComponent("secret")
        try Data("s".utf8).write(to: secret)
        try FileManager.default.createSymbolicLink(at: home.appendingPathComponent("link"), withDestinationURL: secret)
        try FileManager.default.createSymbolicLink(at: home.appendingPathComponent("folder"), withDestinationURL: root)
        for path in [home.path + "/link", home.path + "/folder/secret", home.path + "/../secret", secret.path, "/etc/passwd"] {
            let answer = await failure { _ = try await self.files().look(at: path) }
            XCTAssertEqual(answer, .outside, path)
            let item = ServerFiles.Item(path: path, kind: .text, mime: "", size: 1, stamp: "1-1-1")
            let read = await failure { try await self.files().read(item, limit: 1) { _ in XCTFail("read \(path)") } }
            XCTAssertEqual(read, .outside, path)
        }
        XCTAssertEqual(mkfifo(home.path + "/pipe", 0o600), 0)
        let pipe = await failure { _ = try await self.files().look(at: self.home.path + "/pipe") }
        XCTAssertEqual(pipe, .unreadable, "and it doesn't hang")
    }

    func testALargeFileArrivesWhole() async throws {
        let data = Data((0..<(ServerFiles.part + 1000)).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        try write("big.bin", data)
        let files = files(), item = try await files.look(at: home.path + "/big.bin")
        let folder = root.appendingPathComponent("Downloads")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let first = try await ServerDownload.save(item, files, into: folder) { _ in }
        let second = try await ServerDownload.save(item, files, into: folder) { _ in }
        XCTAssertEqual(try Data(contentsOf: first), data)
        XCTAssertEqual([first, second].map(\.lastPathComponent), ["big.bin", "big 2.bin"], "never over a file that is there")
        try write("big.bin", Data("new".utf8))
        let changed = await failure { _ = try await ServerDownload.save(item, files, into: folder) { _ in } }
        XCTAssertEqual(changed, .changed)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted(), ["big 2.bin", "big.bin"], "no half file is left")
    }

    func testAFileOfTheMacGetsAPathOnTheServer() async throws {
        let data = Data((0..<(ServerFiles.part + 5)).map { UInt8(truncatingIfNeeded: $0) }), file = root.appendingPathComponent("shot.png")
        try data.write(to: file)
        let path = try await files().send(file, as: "shot.png")
        // The program gives the real path, and Foundation leaves out macOS's /private in front of /var.
        let plain = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        XCTAssertTrue(plain.hasPrefix(home.path + "/.tako/attachments/") && plain.hasSuffix("/shot.png"), path)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: path)), data)
        try Data().write(to: file)
        let empty = try await files().send(file, as: "empty")
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: empty)), Data())
        for name in ["../x", ".ssh", "a/b", ""] {
            let refused = await failure { _ = try await self.files().send(file, as: name) }
            XCTAssertEqual(refused, .server("bad name"), name)
        }
    }

    func testNames() {
        XCTAssertEqual(ServerUploads.safeName("Screenshot 2026-12-30 at 10.11.12\u{202F}PM.png"), "Screenshot-2026-12-30-at-10.11.12-PM.png")
        for (name, safe) in [("-rf", "rf"), (".env", "env"), ("été.txt", "t-.txt"), ("…", "file"), ("a'; rm.sh", "a---rm.sh")] { XCTAssertEqual(ServerUploads.safeName(name), safe) }
        for (name, kept) in [("../../x", "-..-x"), (".zshrc", "zshrc"), ("a\nb.txt", "a b.txt"), ("...", "file")] { XCTAssertEqual(ServerDownload.name(name), kept) }
    }

    #if canImport(AppKit)
    func testWhatAPasteboardHolds() throws {
        let board = NSPasteboard(name: NSPasteboard.Name("dev.tako.test.\(UUID().uuidString)"))
        defer { board.releaseGlobally() }
        func count(_ fill: (NSPasteboard) -> Void) -> Int? {
            board.clearContents()
            fill(board)
            return ServerUploads.items(on: board)?.count
        }
        let link = try XCTUnwrap(URL(string: "https://example.com/a.png")), file = root.appendingPathComponent("a.txt")
        XCTAssertNil(count { $0.setString("text", forType: .string) })
        XCTAssertEqual(count { $0.writeObjects([file as NSURL, file as NSURL]) }, 2)
        XCTAssertEqual(count { $0.setData(Data([1]), forType: .png) }, 1)
        XCTAssertNil(count { $0.setData(Data([1]), forType: .png); $0.setString("a cell", forType: .string) }, "a picture of copied text")
        XCTAssertEqual(count { $0.setString(link.absoluteString, forType: .URL); $0.setData(Data([1]), forType: .tiff) }, 1, "copied in Safari")
    }
    #endif

    // MARK: - The editor

    func testTheEditorsAddressAndSSHLine() throws {
        XCTAssertEqual(ServerEditor.address(scheme: "vscode-remote", host: "ssh-remote+tako-vm-1-4", path: "/home/user/work/a b?c")?.absoluteString,
                       "vscode-remote://ssh-remote+tako-vm-1-4/home/user/work/a%20b%3Fc")
        let line = ServerEditor.line, old = "Host a\n  User b\n"
        let changed = try XCTUnwrap(ServerEditor.adding(line, to: old))
        XCTAssertTrue(changed.hasSuffix("\n" + old), "the owner's own lines stay as they are")
        XCTAssertNil(ServerEditor.adding(line, to: changed), "once is enough")
        XCTAssertNotNil(ServerEditor.adding(line, to: old + line + "\n"), "below a host it counts for that one only")
    }

    func testTheSSHFileKeepsItsMode() throws {
        let config = root.appendingPathComponent("ssh/config")
        try ServerEditor.save("a", to: config)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: config.path)[.posixPermissions] as? Int, 0o600)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: config.path)
        try ServerEditor.save("b", to: config)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: config.path)[.posixPermissions] as? Int, 0o644)
        XCTAssertEqual(try String(contentsOf: config, encoding: .utf8), "b")
    }
}
