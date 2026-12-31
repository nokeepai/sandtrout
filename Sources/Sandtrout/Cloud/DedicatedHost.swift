import Foundation
import CryptoKit

/// A single personal guest. Its Ed25519 key comes from the administrator's console,
/// never from the untrusted first connection. A new host has its own state directory.
struct DedicatedHost: Equatable, Sendable {
    /// Reserved for a Mac paired through a relay host, with its ssh profile in ~/.ssh/tako-vm. Nothing here makes
    /// such a profile any more; one that exists keeps working. The relay's forced command connects each key to only its own workspace.
    static let workspace = "tako-workspace.invalid"
    static var profile: String { expandTilde("~/.ssh/tako-vm/config") }
    static let workspaceProxy = #"/usr/bin/ssh -F "$HOME/.ssh/tako-vm/config" -T tako-relay workspace"#

    let host: String
    let port: Int
    let pin: String
    var address: String { "\(host):\(port)" }
    var line: String { "\(address) \(pin)" }
    var id: String {
        "vm-" + SHA256.hash(data: Data(pin.utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
    }

    static func validKey(_ line: String) -> Bool {
        guard let key = BoxText.hostKey(line), key.hasPrefix("ssh-ed25519 "),
              let bytes = Data(base64Encoded: String(key.dropFirst("ssh-ed25519 ".count))) else { return false }
        let prefix = Data([0, 0, 0, 11]) + Data("ssh-ed25519".utf8) + Data([0, 0, 0, 32])
        return bytes.count == prefix.count + 32 && bytes.starts(with: prefix)
    }

    init(_ line: String) throws {
        let fields = line.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: " ", maxSplits: 1)
        guard fields.count == 2, !fields[0].contains(where: \.isWhitespace),
              Self.validKey(String(fields[1])), let pin = BoxText.hostKey(String(fields[1])) else {
            throw BoxError.command("Paste the address and SSH host public key from the VM console, together on one line.")
        }
        let parts = fields[0].split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count <= 2, BoxText.isHost(String(parts[0])),
              let port = Int(parts.count == 1 ? "22" : String(parts[1])), (1...65535).contains(port) else {
            throw BoxError.command("Use a hostname or IPv4 address and an optional SSH port, like 127.0.0.1:2201.")
        }
        self.host = String(parts[0])
        self.port = port
        self.pin = pin
    }

    static func configured(in directory: URL = CloudSessions.directory) -> DedicatedHost? {
        try? read(in: directory)
    }

    /// Whether a server is saved in Settings. One that is down, or whose file can't be read, counts: work meant
    /// for it must not start somewhere else.
    static func isSaved(in directory: URL = CloudSessions.directory) -> Bool {
        FileManager.default.fileExists(atPath: directory.appendingPathComponent("host.pub").path)
    }

    static func read(in directory: URL) throws -> DedicatedHost {
        do { return try DedicatedHost(String(contentsOf: directory.appendingPathComponent("host.pub"), encoding: .utf8)) }
        catch CocoaError.fileReadNoSuchFile { throw BoxError.command(BrainWords.unreachable(.noServer) + " " + MacAgents.offer) }
    }

    static func register(_ line: String, in directory: URL, key: BoxSSHKey) async throws -> DedicatedHost {
        let target = try DedicatedHost(line)
        guard key.state == .ready else { throw BoxError.command("Make your SSH key first.") }
        let runner = DedicatedProvider(directory: directory, key: key)
        try await runner.verify(target)
        let file = directory.appendingPathComponent("host.pub")
        try Data((target.line + "\n").utf8).write(to: file, options: .withoutOverwriting)
        return target
    }
}

/// Commands use the same key and pin as the interactive SSH tunnel. Only the fixed relay
/// appears in argv. Task text, shell scripts, secrets and stdin travel over SSH's stdin.
struct DedicatedProvider: BoxProvider {
    let directory: URL
    let key: BoxSSHKey

    init(directory: URL = CloudSessions.directory, key: BoxSSHKey = BoxSSHKey()) {
        self.directory = directory
        self.key = key
    }

    func target(_ id: String? = nil) throws -> DedicatedHost {
        let host = try DedicatedHost.read(in: directory)
        guard id == nil || id == host.id else {
            throw BoxError.command("This project belongs to a different server. No files were sent.")
        }
        return host
    }

    func info(_ id: String) async throws -> BoxInfo {
        let host = try target(id)
        return BoxInfo(id: host.id, name: host.address, state: .running, sshEndpoint: host.address)
    }

    func authorizeSSH(_ id: String, publicKey: String) async throws -> BoxAccess {
        let host = try target(id)
        return BoxAccess(user: "user", sshEndpoint: host.address, hostKey: host.pin)
    }

    func verify(_ host: DedicatedHost) async throws {
        let check = """
        set -e
        test "$HOME" = /home/user && test "$(id -un)" = user || exit 1
        for tool in bash tmux git curl flock; do command -v "$tool" >/dev/null || exit 1; done
        test -w /dev/shm
        echo tako-ready
        """
        let result = try await execute(host, Input(command: check, env: [:], stdin: nil), timeout: 20)
        guard result.succeeded, result.stdout == "tako-ready\n" else {
            throw BoxError.command("Check the VM login (user), Python 3, tmux, git, curl, flock and writable /dev/shm.")
        }
    }

    private struct Input: Encodable, Sendable {
        let command: String
        let env: [String: String]
        let stdin: String?
    }

    static let relay = #"""
    import json,os,subprocess,sys
    data = json.load(sys.stdin)
    env = os.environ.copy()
    home = env["HOME"]
    env["PATH"] = home + "/.local/bin:" + home + "/.local/node/bin:" + env["PATH"]
    env.update(data["env"])
    env["TAKO_DEDICATED"] = "1"
    command = ["/bin/bash","-c",data["command"]]
    process = subprocess.run(command,env=env,input=(data.get("stdin") or "").encode())
    sys.exit(process.returncode if process.returncode >= 0 else 128-process.returncode)
    """#

    func run(_ id: String, command: String, env: [String:String], stdin: String?, timeoutSeconds: Int) async throws -> BoxCommandResult {
        try await execute(target(id), Input(command: command, env: env, stdin: stdin), timeout: timeoutSeconds)
    }

    private func execute(_ host: DedicatedHost, _ request: Input, timeout: Int) async throws -> BoxCommandResult {
        try Task.checkCancellation()
        // Waiting for ssh must not occupy Swift's cooperative threads during a swarm.
        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(with: Result { try self.invoke(host, request, timeout: timeout) })
            }
        }
    }

    /// ssh to the server, ready to start, running `remote` there. Only fixed text belongs in `remote`:
    /// arguments can be read by every program of this user.
    /// `tunnelTo`: a port of this Mac's own address that the server reaches while the connection is open,
    /// on a free port of its own address, which ssh names among its errors. Without one ssh goes on.
    func ssh(to host: DedicatedHost, remote: String, tunnelTo: UInt16? = nil) throws -> Process {
        let ssh = Process()
        ssh.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        let tunnel = tunnelTo.map { ["-R", "127.0.0.1:0:127.0.0.1:\($0)"] } ?? []
        ssh.arguments = try tunnel + arguments(to: host, remote: remote, terminal: false)
        return ssh
    }

    /// The same as one line for a shell, with a terminal at the other end.
    func sshLine(to host: DedicatedHost, remote: String) throws -> String {
        try (["/usr/bin/ssh"] + arguments(to: host, remote: remote, terminal: true)).map(shellQuote).joined(separator: " ")
    }

    private func arguments(to host: DedicatedHost, remote: String, terminal: Bool) throws -> [String] {
        let folder = directory.appendingPathComponent("ssh")
        try CloudSettings.makePrivateFolder(directory)
        try CloudSettings.makePrivateFolder(folder)
        let hosts = folder.appendingPathComponent(host.id + ".pin")
        let alias = "tako-\(host.id)"
        try "\(alias) \(host.pin)\n".write(to: hosts, atomically: true, encoding: .utf8)
        let route = host.host == DedicatedHost.workspace ? ["-oProxyCommand=" + DedicatedHost.workspaceProxy] : []
        return route + ["-F", "/dev/null", terminal ? "-tt" : "-T", "-oBatchMode=yes", "-oIdentitiesOnly=yes",
                         "-oIdentityAgent=none", "-oForwardAgent=no", "-oConnectTimeout=10",
                         "-oServerAliveInterval=15", "-oServerAliveCountMax=3",
                         "-oGlobalKnownHostsFile=/dev/null", "-oStrictHostKeyChecking=yes",
                         "-oUserKnownHostsFile=\"\(hosts.path)\"", "-oHostKeyAlias=\(alias)",
                         "-i", key.path, "-p", String(host.port), "user@" + host.host, remote]
    }

    private func invoke(_ host: DedicatedHost, _ request: Input, timeout: Int) throws -> BoxCommandResult {
        let ssh = try self.ssh(to: host, remote: "/usr/bin/python3 -c " + shellQuote(Self.relay))
        let result = try ChildProcess.run(ssh, input: JSONEncoder().encode(request), capturesErrors: true,
                                          timeout: TimeInterval(timeout), limit: 32 * 1024 * 1024)
        if result.wroteTooMuch { throw BoxError.command("SSH output exceeded 32 MiB.") }
        if result.exitCode == 255 {
            if host.host == DedicatedHost.workspace {
                throw BoxError.transport("Check the relay, host keys and workspace login of the ssh profile in ~/.ssh/tako-vm.")
            }
            throw BoxError.transport("Check the VM tunnel, host key and authorized SSH key for \(host.address).")
        }
        return BoxCommandResult(exitCode: result.exitCode.map(Int.init), stdout: String(decoding: result.output, as: UTF8.self),
                                stderr: String(decoding: result.errors, as: UTF8.self), timedOut: result.timedOut)
    }

    // Lifecycle operations never reach an owned VM. Fail closed if an old action is replayed.
    private var fixed: BoxError { .command("Sandtrout cannot provision, resize or shut down your dedicated VM.") }
    func create(_ request: BoxCreateRequest) async throws -> BoxInfo { throw fixed }
    func fork(_ id: String, _ request: BoxCreateRequest) async throws -> BoxInfo { throw fixed }
    func resume(_ id: String, ttlSeconds: Int, size: BoxSize?) async throws { throw fixed }
    func stop(_ id: String) async throws { throw fixed }
    func extend(_ id: String, ttlSeconds: Int) async throws { throw fixed }
    func delete(_ id: String) async throws { throw fixed }
    func list(label: String, value: String) async throws -> [BoxInfo] { throw fixed }
    func start(_ id: String, command: String, env: [String: String], stdin: String?) async throws -> Int { throw fixed }
    func status(_ id: String, process: Int) async throws -> BoxCommandStatus { throw fixed }
    func cancel(_ id: String, process: Int) async throws { throw fixed }
}
