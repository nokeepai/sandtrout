import Foundation
@testable import Sandtrout

// Opt in with a disposable guest and a test identity. Never use the user's Keychain.
enum SmokeError: Error { case failed(String) }

func checkVM() async throws {
    guard CommandLine.arguments.count == 3, let scratch = ProcessInfo.processInfo.environment["HT_HOME"] else {
        throw SmokeError.failed("Pass a pinned host file and a test SSH key with HT_HOME set to a temporary folder")
    }
    let key = BoxSSHKey(path: CommandLine.arguments[2])
    let directory = URL(fileURLWithPath: scratch).appendingPathComponent("dedicated")
    let line = try String(contentsOfFile: CommandLine.arguments[1], encoding: .utf8)
    let host = try await DedicatedHost.register(line, in: directory, key: key)
    let server = DedicatedProvider(directory: directory, key: key)
    let boxes = BoxManager(provider: server, directory: directory, publicKey: { key.publicKey })
    let project = CloudProject(root: "/test/a", name: "a")
    let other = CloudProject(root: "/test/b", name: "b")
    let a = try await boxes.ensureRunning(project, .start)
    let b = try await boxes.ensureRunning(other, .start)
    guard a == b, a.boxID == host.id else { throw SmokeError.failed("Projects did not share the VM") }
    let text = String(repeating: "it's literal: $HOME 🎏\n", count: 50000)
    let answer = try await server.run(host.id, command: #"printf '%s' "$TEST_VALUE"; cat"#,
                                      env: ["TEST_VALUE": "test"], stdin: text, timeoutSeconds: 30)
    guard answer.succeeded, answer.stdout == "test" + text else { throw SmokeError.failed("SSH data mismatch") }
    let session = "test-" + UUID().uuidString.lowercased()
    let started = try await server.run(host.id, command: "tmux new-session -d -s \(session) 'sleep 60'",
                                       env: [:], stdin: nil, timeoutSeconds: 10)
    guard started.succeeded else { throw SmokeError.failed("tmux start failed") }
    let result = try await server.run(host.id, command: "tmux has-session -t =\(session) && tmux kill-session -t =\(session)",
                                      env: [:], stdin: nil, timeoutSeconds: 10)
    guard result.succeeded else { throw SmokeError.failed("No session after SSH disconnected") }
    let report = await boxes.heartbeat([:])
    guard report.stopped.isEmpty else { throw SmokeError.failed("Unexpected shutdown") }
    print("PASS pinned login, shared guest, stdin, tmux persistence and idle handling")
    if ProcessInfo.processInfo.environment["TAKO_DISPOSABLE_GUEST"] == "1" {
        try await checkBootstrap(server, host.id)
    }
    if let config = ProcessInfo.processInfo.environment["TAKO_TEST_SCHEDULE_CONFIG"] {
        try await checkScheduler(config)
    }
}

// Full bootstrap writes the guest's tmux and Git settings. Only run on a throwaway VM.
func checkBootstrap(_ server: DedicatedProvider, _ id: String) async throws {
    let name = "smoke-" + UUID().uuidString.lowercased()
    let source = "/home/user/" + name
    let repo = """
    set -e
    git init -q -b main \(source)
    cd \(source)
    git -c user.name=Test -c user.email=test@example.org commit --allow-empty -qm test
    """
    let setup = BoxSetup(provider: server, boxID: id)
    _ = try await setup.run(repo, env: [:], stdin: "", isSetUp: false)
    let plan = CloudSessionPlan(sessionID: UUID().uuidString, tmuxSession: name, projectRoot: source,
                                projectName: name, repoURL: source, remoteDir: "", command: "echo ready; sleep 90")
    let env = BoxBootstrap.environment(for: plan, secrets: [:], home: BoxStart.home)
    let files = RemoteAgentConfig(port: ControlLink.boxPort, home: BoxStart.home).files()
    for light in [false, true] {
        let launch = try await setup.run(BoxBootstrap.script(files: files, light: light), env: env,
                                         stdin: BoxBootstrap.launcher(for: plan), isSetUp: light)
        guard BoxBootstrap.said(light ? "attached" : "created", in: launch.stdout) else {
            throw SmokeError.failed("Unexpected bootstrap outcome")
        }
    }
    _ = try await setup.run("tmux kill-session -t =\(name)", env: [:], stdin: "", isSetUp: true)
    print("PASS clone, full setup, launcher, reconnect to the original session")
}

func checkScheduler(_ config: String) async throws {
    let client = ScheduleClient { command, input in
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        process.arguments = ["-F", config] + (try ScheduleClient.arguments(for: command))
        let result = try ChildProcess.run(process, input: input, capturesErrors: true, timeout: 30)
        return try ScheduleClient.output(of: result, for: command)
    }
    let name = "smoke-" + UUID().uuidString.lowercased()
    let job = ScheduleDefinition(name: name, everyMinutes: 60, cwd: ".", argv: ["cat"], timeoutSeconds: 10, stdin: "test")
    let saved = try await client.create(job)
    guard !saved.enabled else { throw SmokeError.failed("Created enabled") }
    _ = try await client.change(.run(name))
    for _ in 0..<12 {
        try await Task.sleep(nanoseconds: 500_000_000)
        if try await client.list().first(where: { $0.name == name })?.lastRun?.state == .succeeded {
            guard try await client.log(of: name).log == "test" else { throw SmokeError.failed("Missing output") }
            print("PASS scheduler over SSH, run and read logs")
            return
        }
    }
    throw SmokeError.failed("Job never completed")
}

do { try await checkVM() } catch {
    print("VM check failed: \(error)")
    exit(1)
}
