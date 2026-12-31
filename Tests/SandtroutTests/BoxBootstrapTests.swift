import Foundation
import XCTest
@testable import Sandtrout

/// Runs the real bootstrap script under /bin/sh in a fake home, with stub `sudo`, `ufw`, `git`
/// and `tmux` that log what they were asked, to check each step happens once.
final class BoxBootstrapTests: XCTestCase {
    private var root: URL!
    private var home: URL { root.appendingPathComponent("home") }
    private var shm: URL { root.appendingPathComponent("shm") }
    private var bin: URL { root.appendingPathComponent("bin") }
    private var log: URL { root.appendingPathComponent("calls.log") }

    private let plan = CloudSessionPlan(sessionID: "S", tmuxSession: "tako-1a2b3c4d", projectRoot: "/Users/me/Code/web",
                                        projectName: "web", repoURL: "https://github.com/me/web.git", remoteDir: ".tako/worktrees/w",
                                        worktreePath: ".tako/worktrees/w", worktreeBranch: "ht/w", worktreeBase: "main",
                                        command: "exec codex", firstCommand: "exec codex -- 'go'")

    override func setUp() {
        super.setUp()
        root = FileManager.default.temporaryDirectory.appendingPathComponent("bootstrap-\(UUID().uuidString)")
        for dir in [home, shm, bin] { try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true) }
        stub("sudo", #"echo "sudo $*" >> "$LOG"; case "$*" in *" install "*) printf '#!/bin/sh\n' > "$BIN/mosh-server"; chmod +x "$BIN/mosh-server" ;; esac; [ "$1" = -n ] && shift; [ "$1" = ufw ] && "$BIN/ufw" "$@" ; exit 0"#)
        stub("sleep", #"echo "sleep $*" >> "$LOG""#)
        FlockStub.install(in: bin)
        stub("ufw", #"echo "ufw $*" >> "$LOG""#)
        stub("git", #"""
        echo "git $*" >> "$LOG"
        case "$1" in
          clone) mkdir -p "$4/.git" ;;
          rev-parse) case "$*" in *origin/main) exit 0 ;; esac; exit 1 ;;
          worktree) if [ "$4" = -b ]; then mkdir -p "$6"; else mkdir -p "$4"; fi ;;
        esac
        exit 0
        """#)
        stub("tmux", #"""
        echo "tmux $*" >> "$LOG"
        case "$1" in
          has-session) [ -f "$ROOT/tmux-session$3" ] ;;
          new-session) env > "$ROOT/tmux-env"; touch "$ROOT/tmux-session=$4" ;;
          *) exit 0 ;;
        esac
        """#)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: root)
        super.tearDown()
    }

    func testEachStepRunsOnceAcrossAttaches() throws {
        let env = BoxBootstrap.environment(for: plan, secrets: ["GH_TOKEN": "gho_abc123", "CLAUDE_CODE_OAUTH_TOKEN": "sk-ant-oat01-xyz"])
        let first = try run(env: env, stdin: BoxBootstrap.launcher(for: plan))
        XCTAssertEqual(first.status, 0, first.output)
        // Whether mosh is there yet is up to its own job.
        let said = first.output.split(separator: "\n").filter {
            $0 != "no-mosh" && !$0.hasPrefix("note: this pane starts over ssh") && !$0.hasPrefix("took: ") && !$0.hasPrefix("clone-tries: ")
        }
        XCTAssertEqual(said, ["bootstrapped", "step: Cloning the project", "cloned", "box-ready", "step: Making the maker's worktree", "worktree", "created"])
        let timed = Set(BoxBootstrap.times(in: first.output).keys)
        XCTAssertEqual(timed.subtracting([.ssh]), [.prepare, .queue, .basics, .clone, .firewall, .worktree, .carry, .launch], first.output)
        XCTAssertEqual(BoxBootstrap.cloneTries(in: first.output), 1)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: shm.path).filter { $0.contains("step") || $0.contains("clone-") || $0.contains("root") }, [])
        try waitForMosh()
        let calls = try String(contentsOf: log, encoding: .utf8)
        XCTAssertTrue(calls.contains("install -y -qq mosh"), calls)
        XCTAssertTrue(calls.contains("ufw allow 60000:60100/udp"), calls)
        XCTAssertTrue(calls.contains("git clone -q https://github.com/me/web.git \(home.path)/work/web.tako-clone"), calls)
        XCTAssertTrue(calls.contains("git worktree add -q -b ht/w .tako/worktrees/w origin/main"), calls)
        XCTAssertTrue(calls.contains("tmux new-session -d -s tako-1a2b3c4d -x 200 -y 50 sh \(home.path)/.tako/sessions/tako-1a2b3c4d.sh"), calls)
        XCTAssertEqual(try String(contentsOf: home.appendingPathComponent(".tmux.conf"), encoding: .utf8), BoxBootstrap.tmuxConf + "\n")
        XCTAssertTrue(FileManager.default.fileExists(atPath: home.appendingPathComponent(".tako/bootstrap-v\(BoxBootstrap.version)").path))
        XCTAssertEqual(try String(contentsOf: home.appendingPathComponent(".tako/sessions/tako-1a2b3c4d.sh"), encoding: .utf8),
                       BoxBootstrap.launcher(for: plan))

        // Secrets: in a 0600 RAM file for the launcher, and not in tmux's own environment.
        let secrets = shm.appendingPathComponent("tako-tako-1a2b3c4d.env")
        XCTAssertEqual(try String(contentsOf: secrets, encoding: .utf8),
                       "export CLAUDE_CODE_OAUTH_TOKEN='sk-ant-oat01-xyz'\nexport GH_TOKEN='gho_abc123'\n")
        let mode = try FileManager.default.attributesOfItem(atPath: secrets.path)[.posixPermissions] as? Int
        XCTAssertEqual(mode, 0o600)
        let tmuxEnv = try String(contentsOf: root.appendingPathComponent("tmux-env"), encoding: .utf8)
        XCTAssertFalse(tmuxEnv.contains("gho_abc123"))
        XCTAssertFalse(tmuxEnv.contains("sk-ant-oat01-xyz"))

        try FileManager.default.removeItem(at: log)
        let second = try run(env: env, stdin: BoxBootstrap.launcher(for: plan))
        XCTAssertEqual(second.status, 0, second.output)
        XCTAssertEqual(second.output, "attached\n")
        let again = try String(contentsOf: log, encoding: .utf8)
        XCTAssertEqual(again, "tmux has-session -t =tako-1a2b3c4d\n", "nothing is redone on a reattach")
    }

    func testTheFirewallOpensOncePerBoot() throws {
        let env = BoxBootstrap.environment(for: plan, secrets: [:])
        _ = try run(env: env, stdin: "")
        try waitForMosh()
        try FileManager.default.removeItem(at: shm.appendingPathComponent("tako-firewall"))
        try FileManager.default.removeItem(at: root.appendingPathComponent("tmux-session=tako-1a2b3c4d"))
        try FileManager.default.removeItem(at: log)
        _ = try run(env: env, stdin: "")
        let calls = try String(contentsOf: log, encoding: .utf8)
        XCTAssertTrue(calls.contains("ufw allow 60000:60100/udp"), "a resumed box lost its RAM marker, so the rule is applied again")
        XCTAssertFalse(calls.contains("apt-get"))
        XCTAssertFalse(calls.contains("fetch"), "the clone is seconds old")
    }

    func testFailuresAreReported() throws {
        stub("git", #"echo "git $*" >> "$LOG"; [ "$1" = clone ] && exit 128; exit 0"#)
        let result = try run(env: BoxBootstrap.environment(for: plan, secrets: [:]), stdin: "")
        XCTAssertNotEqual(result.status, 0)
        XCTAssertTrue(result.output.contains("git clone https://github.com/me/web.git failed"), result.output)
        XCTAssertFalse(FileManager.default.fileExists(atPath: home.appendingPathComponent("work/web").path))
    }

    // MARK: - Two at once, and steps cut off half way

    /// Agents started together on a new box: one sets it up, the others wait for it.
    func testAgentsStartedTogetherSetTheBoxUpOnce() throws {
        // The clone takes a moment, so without the lock the others would start their own.
        stub("git", #"""
        echo "git $*" >> "$LOG"
        case "$1" in
          clone) /bin/sleep 0.5; mkdir -p "$4/.git" ;;
          rev-parse) exit 1 ;;
          worktree) mkdir -p "$6" ;;
        esac
        exit 0
        """#)
        let plans = ["a", "b", "c"].map { name -> CloudSessionPlan in
            var plan = self.plan
            plan.tmuxSession = "tako-" + name
            plan.worktreePath = ".tako/worktrees/" + name
            plan.worktreeBranch = "ht/" + name
            return plan
        }
        let results = Results()
        DispatchQueue.concurrentPerform(iterations: plans.count) { index in
            let env = BoxBootstrap.environment(for: plans[index], secrets: [:])
            results.add((try? run(env: env, stdin: "", name: "script-\(index).sh")) ?? (1, "didn't run"))
        }
        XCTAssertEqual(results.all.map(\.status), [0, 0, 0], "\(results.all)")
        let outputs = results.all.map(\.output)
        XCTAssertEqual(outputs.filter { $0.contains("cloned") }.count, 1)
        XCTAssertEqual(outputs.filter { $0.contains("created") }.count, 3)
        try waitForMosh()
        let calls = try String(contentsOf: log, encoding: .utf8)
        XCTAssertEqual(calls.components(separatedBy: "git clone").count - 1, 1)
        XCTAssertEqual(calls.components(separatedBy: "install -y -qq mosh").count - 1, 1)
    }

    private final class Results: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [(status: Int32, output: String)] = []
        func add(_ item: (status: Int32, output: String)) { lock.withLock { items.append(item) } }
        var all: [(status: Int32, output: String)] { lock.withLock { items } }
    }

    /// The box stopped in the middle of a clone: what is left is not a repository to work in.
    func testAnUnfinishedCloneIsMadeAgainAndKeptAside() throws {
        let repo = home.appendingPathComponent("work/web")
        try FileManager.default.createDirectory(at: repo.appendingPathComponent(".git"), withIntermediateDirectories: true)
        try "mine".write(to: repo.appendingPathComponent("notes"), atomically: true, encoding: .utf8)
        stub("git", #"case "$*" in *fsck*) exit 1 ;; clone*) mkdir -p "$4/.git" ;; rev-parse*) exit 1 ;; worktree*) mkdir -p "$6" ;; esac; exit 0"#)
        let result = try run(env: BoxBootstrap.environment(for: plan, secrets: [:]), stdin: "")
        XCTAssertEqual(result.status, 0, result.output)
        XCTAssertTrue(result.output.contains("cloned"), result.output)
        XCTAssertEqual(BoxBootstrap.notes(in: result.output).filter { $0.contains("was incomplete") }.count, 1)
        let kept = try FileManager.default.contentsOfDirectory(atPath: home.appendingPathComponent("work").path).filter { $0.contains(".broken-") }
        let aside = try XCTUnwrap(kept.first, "nothing on the box is deleted")
        XCTAssertTrue(FileManager.default.fileExists(atPath: home.appendingPathComponent("work/\(aside)/notes").path))
        // A whole clone from before the marker existed is kept as it is.
        try FileManager.default.removeItem(at: repo.appendingPathComponent(".git/tako-complete"))
        try FileManager.default.removeItem(at: root.appendingPathComponent("tmux-session=tako-1a2b3c4d"))
        stub("git", #"case "$*" in rev-parse*) exit 1 ;; clone*) exit 1 ;; worktree*) mkdir -p "$6" ;; esac; exit 0"#)
        let again = try run(env: BoxBootstrap.environment(for: plan, secrets: [:]), stdin: "")
        XCTAssertEqual(again.status, 0, again.output)
        XCTAssertFalse(again.output.contains("incomplete"), again.output)
    }

    func testACloneThatFailsOnceIsTriedAgainAndARefusalIsNot() throws {
        let git = { (said: String) in #"""
        echo "git $*" >> "$LOG"
        if [ "$1" = clone ]; then
          [ -f "$ROOT/tried" ] || { touch "$ROOT/tried"; mkdir -p "$4/.git"; echo "fatal: \#(said)" >&2; exit 128; }
          mkdir -p "$4/.git"
        fi
        [ "$1" = rev-parse ] && exit 1
        exit 0
        """# }
        stub("git", git("Could not resolve host: github.com"))
        let second = try run(env: BoxBootstrap.environment(for: plan, secrets: [:]), stdin: "")
        XCTAssertEqual(second.status, 0, second.output)
        XCTAssertTrue(second.output.contains("cloned"), second.output)
        XCTAssertTrue(second.output.contains("step: The clone failed, trying again (2 of 4)\nclone-tries: 2\n"), second.output)

        try FileManager.default.removeItem(at: root.appendingPathComponent("tried"))
        try FileManager.default.removeItem(at: home.appendingPathComponent("work/web"))
        try FileManager.default.removeItem(at: root.appendingPathComponent("tmux-session=tako-1a2b3c4d"))
        stub("git", git("repository 'https://github.com/me/web.git/' not found"))
        let refused = try run(env: BoxBootstrap.environment(for: plan, secrets: [:]), stdin: "")
        XCTAssertNotEqual(refused.status, 0)
        XCTAssertTrue(refused.output.contains("not found"), refused.output)
        XCTAssertFalse(refused.output.contains("trying again"), refused.output)
        XCTAssertTrue(refused.output.contains(CloudSettings.githubTitle), refused.output)
    }

    /// git would wait minutes for a server that never answers. Its helper goes with it: left behind
    /// it would keep the setup's lock.
    func testACloneThatHearsNothingIsEndedAndTriedAgain() throws {
        stubClock()
        stub("git", #"""
        if [ "$1" = clone ]; then
          cat "$TAKO_SHM_DIR/tako-step-tako-1a2b3c4d" >> "$ROOT/looks"
          if [ ! -f "$ROOT/helper" ]; then
            /bin/sleep 60 & echo $! > "$ROOT/helper"
            wait
          fi
          mkdir -p "$4/.git"
        fi
        [ "$1" = rev-parse ] && exit 1
        exit 0
        """#)
        let began = Date()
        let result = try run(env: BoxBootstrap.environment(for: plan, secrets: [:]), stdin: "")
        XCTAssertEqual(result.status, 0, result.output)
        XCTAssertEqual(BoxBootstrap.cloneTries(in: result.output), 2, result.output)
        XCTAssertLessThan(Date().timeIntervalSince(began), 30)
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("looks"), encoding: .utf8),
                       "step: Cloning the project\nstep: The clone failed, trying again (2 of 4)\n", "a look beside the script finds what it is busy with")
        let helper = try XCTUnwrap(Int32(try String(contentsOf: root.appendingPathComponent("helper"), encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)))
        for _ in 0..<100 where kill(helper, 0) == 0 { Thread.sleep(forTimeInterval: 0.02) }
        XCTAssertNotEqual(kill(helper, 0), 0, "it still runs")
    }

    func testACloneThatNeverHearsAnythingSaysSo() throws {
        stubClock()
        stub("git", #"[ "$1" = clone ] && exec /bin/sleep 60; exit 0"#)
        let result = try run(env: BoxBootstrap.environment(for: plan, secrets: [:]), stdin: "")
        XCTAssertNotEqual(result.status, 0)
        XCTAssertTrue(result.output.contains("trying again (4 of 4)"), result.output)
        XCTAssertTrue(result.output.contains("web.git failed: no answer within 10 seconds"), result.output)
    }

    /// Slow is not stuck: once the server has answered, a clone may take as long as it takes.
    func testAClonePastItsFirstAnswerIsLeftAlone() throws {
        stubClock()
        stub("git", #"""
        if [ "$1" = clone ]; then echo "clone< version 2" > "$GIT_TRACE_PACKET"; /bin/sleep 1; mkdir -p "$4/.git"; fi
        [ "$1" = rev-parse ] && exit 1
        exit 0
        """#)
        let result = try run(env: BoxBootstrap.environment(for: plan, secrets: [:]), stdin: "")
        XCTAssertEqual(result.status, 0, result.output)
        XCTAssertEqual(BoxBootstrap.cloneTries(in: result.output), 1, result.output)
    }

    /// A box where root's programs hang still gets its agent, and the pane is told what is missing.
    func testAStuckFirewallOrSshReloadIsLeftBehindAndSaid() throws {
        stubClock()
        stub("sudo", #"case "$*" in *systemctl*|*ufw*) exec /bin/sleep 20 ;; esac; exit 0"#)
        let began = Date()
        let result = try run(env: BoxBootstrap.environment(for: plan, secrets: [:]), stdin: "")
        XCTAssertEqual(result.status, 0, result.output)
        XCTAssertLessThan(Date().timeIntervalSince(began), 15)
        XCTAssertTrue(BoxBootstrap.said("created", in: result.output), result.output)
        let notes = BoxBootstrap.notes(in: result.output)
        XCTAssertTrue(notes.contains { $0.contains("firewall didn't open") }, "\(notes)")
        if FileManager.default.fileExists(atPath: "/etc/ssh/sshd_config.d") {
            XCTAssertTrue(notes.contains { $0.contains("didn't load Sandtrout's settings within 10 seconds") }, "\(notes)")
        }
    }

    func testRootsProgramsAreEndedByRoot() throws {
        stub("timeout", "exit 0")
        _ = try run(env: BoxBootstrap.environment(for: plan, secrets: [:]), stdin: "")
        XCTAssertTrue(try String(contentsOf: log, encoding: .utf8).contains("sudo -n \(bin.path)/timeout -k 2 10 ufw allow"))
    }

    func testOnlyTheScriptsOwnTimesAreRead() {
        let times = BoxBootstrap.times(in: "took: clone 1200\ntook: /Users/me 5\ntook: fetch -3\ntook: ssh 99999999999\ntook: carry\n")
        XCTAssertEqual(times, [.clone: 1200])
        XCTAssertNil(BoxBootstrap.cloneTries(in: "clone-tries: 900\n"))
    }

    /// ssh works without mosh, so a box that can't have it is still a box.
    func testNoMoshIsNotedAndNotFatal() throws {
        stub("sudo", "exit 1")
        _ = try run(env: BoxBootstrap.environment(for: plan, secrets: [:]), stdin: "")
        try waitForMosh()
        var next = plan
        next.tmuxSession = "tako-next"
        next.worktreePath = ".tako/worktrees/next"
        let result = try run(env: BoxBootstrap.environment(for: next, secrets: [:]), stdin: "")
        XCTAssertEqual(result.status, 0, result.output)
        XCTAssertTrue(BoxBootstrap.said("no-mosh", in: result.output))
        XCTAssertTrue(BoxBootstrap.said("created", in: result.output))
        XCTAssertTrue(BoxBootstrap.notes(in: result.output).contains { $0.contains("couldn't be installed") }, result.output)
    }

    /// The link can drop while mosh is still being installed. A pane that is offered mosh then sees
    /// it fail, and stays on ssh for good.
    func testAReattachSaysWhetherMoshIsThereYet() throws {
        let env = BoxBootstrap.environment(for: plan, secrets: [:])
        XCTAssertEqual(try run(env: env, stdin: "").status, 0)
        try waitForMosh()
        let server = bin.appendingPathComponent("mosh-server"), tried = shm.appendingPathComponent("tako-mosh-tried")
        try FileManager.default.removeItem(at: server)
        try FileManager.default.removeItem(at: tried)
        try FileManager.default.removeItem(at: log)
        for light in [false, true] {
            let early = try run(env: env, stdin: "", light: light)
            XCTAssertEqual(early.status, 0, early.output)
            XCTAssertTrue(BoxBootstrap.said("attached", in: early.output) && BoxBootstrap.said("no-mosh", in: early.output), early.output)
            XCTAssertTrue(BoxBootstrap.notes(in: early.output).contains { $0.contains("the next time it connects") }, early.output)
        }
        XCTAssertFalse(try String(contentsOf: log, encoding: .utf8).contains("apt-get"), "one install is enough")

        stub("mosh-server", "exit 0")
        try "".write(to: tried, atomically: true, encoding: .utf8)
        for light in [false, true] {
            XCTAssertEqual(try run(env: env, stdin: "", light: light).output, "attached\n")
        }
    }

    func testAMissingBranchAndAFailedFetchAreSaid() throws {
        _ = try run(env: BoxBootstrap.environment(for: plan, secrets: [:]), stdin: "")
        stub("git", #"echo "git $*" >> "$LOG"; case "$*" in *fetch*) exit 1 ;; "rev-parse --abbrev-ref HEAD") echo trunk ;; rev-parse*) exit 1 ;; worktree*) mkdir -p "$6" ;; esac; exit 0"#)
        var next = plan
        next.tmuxSession = "tako-next"
        next.worktreePath = ".tako/worktrees/next"
        next.worktreeBase = "feature/x"
        try "0".write(to: shm.appendingPathComponent("tako-fetched-web"), atomically: true, encoding: .utf8)
        // Whether GitHub has that branch isn't known, so nothing stands in for it.
        let unknown = try run(env: BoxBootstrap.environment(for: next, secrets: [:]), stdin: "")
        XCTAssertNotEqual(unknown.status, 0)
        XCTAssertTrue(unknown.output.contains("asked to start from feature/x, which the box doesn't have and couldn't get from GitHub"), unknown.output)
        XCTAssertFalse(BoxBootstrap.said("created", in: unknown.output))

        stub("git", #"case "$*" in "rev-parse --abbrev-ref HEAD") echo trunk ;; rev-parse*) exit 1 ;; worktree*) mkdir -p "$6" ;; esac; exit 0"#)
        let notes = BoxBootstrap.notes(in: try run(env: BoxBootstrap.environment(for: next, secrets: [:]), stdin: "").output)
        XCTAssertTrue(notes.contains("branch feature/x isn't on GitHub, so the maker starts from the box's own copy of trunk, which may be old."), "\(notes)")
    }

    /// GitHub is away: an agent starts from the box's copy and is told so, but never from other code
    /// than the commit it was asked for.
    func testWithoutGitHubAnAgentStartsFromTheBoxsCopyAndIsToldHowOldItIs() throws {
        let origin = root.appendingPathComponent("origin")
        let make = """
        git init -q -b main "$1" && cd "$1" && echo hi > file && git add . && git -c user.name=t -c user.email=t@t commit -q -m first && git rev-parse HEAD
        """
        let commit = try execute(["/bin/sh", "-c", make, "sh", origin.path], env: ["HOME": home.path], stdin: "", stubs: false).output
            .trimmingCharacters(in: .whitespacesAndNewlines)
        try FileManager.default.removeItem(at: bin.appendingPathComponent("git"))
        func start(_ name: String, base: String) throws -> (status: Int32, output: String) {
            var next = plan
            (next.repoURL, next.tmuxSession, next.worktreePath, next.worktreeBranch, next.worktreeBase) = (origin.path, "tako-\(name)", ".tako/worktrees/\(name)", "ht/\(name)", base)
            return try run(env: BoxBootstrap.environment(for: next, secrets: [:]), stdin: "")
        }
        let first = try start("a", base: "main")
        XCTAssertEqual(first.status, 0, first.output)

        try FileManager.default.moveItem(at: origin, to: root.appendingPathComponent("away"))
        let fetched = shm.appendingPathComponent("tako-fetched-web"), onDisk = home.appendingPathComponent("work/web/.git/tako-fetched")
        try "0".write(to: fetched, atomically: true, encoding: .utf8)
        try String(Int(Date().timeIntervalSince1970) - 3 * 3600 - 60).write(to: onDisk, atomically: true, encoding: .utf8)
        let old = try start("b", base: "main")
        XCTAssertEqual(old.status, 0, old.output)
        XCTAssertTrue(old.output.contains("step: The fetch failed, trying again (2 of 2)"), old.output)
        let note = BoxBootstrap.notes(in: old.output).first { $0.contains("older copy") } ?? ""
        XCTAssertTrue(note.contains("older copy of main, from 3 hours ago. To update it, ask the maker to run: git pull --rebase origin main"), old.output)

        // One that starts right after it doesn't wait again, and says the same.
        try FileManager.default.removeItem(at: onDisk)
        let next = try start("c", base: "main")
        XCTAssertFalse(next.output.contains("Getting the latest code"), next.output)
        XCTAssertTrue(next.output.contains("older copy of main, whose newest commit is from 20"), next.output)

        let exact = try start("d", base: commit)
        XCTAssertEqual(exact.status, 0, exact.output)
        XCTAssertFalse(exact.output.contains("older copy"), "it is the commit it was asked for: \(exact.output)")
        let missing = try start("e", base: String(repeating: "ab", count: 20))
        XCTAssertNotEqual(missing.status, 0)
        XCTAssertTrue(missing.output.contains("which the box doesn't have and couldn't get from GitHub"), missing.output)
        XCTAssertFalse(FileManager.default.fileExists(atPath: home.appendingPathComponent("work/web/.tako/worktrees/e").path))

        // An agent that goes on in its own folder has no older copy.
        try FileManager.default.removeItem(at: root.appendingPathComponent("tmux-session=tako-b"))
        XCTAssertTrue(try start("b", base: "main").output.contains("goes on with the code in its folder"))

        try FileManager.default.moveItem(at: root.appendingPathComponent("away"), to: origin)
        let gone = try start("f", base: String(repeating: "ab", count: 20))
        XCTAssertNotEqual(gone.status, 0)
        XCTAssertTrue(gone.output.contains("isn't on GitHub. Push it and try again"), gone.output)
    }

    func testAFetchThatHearsNothingIsEndedAndTriedOnce() throws {
        _ = try run(env: BoxBootstrap.environment(for: plan, secrets: [:]), stdin: "")
        stubClock()
        stub("git", #"case "$*" in *fetch*) echo x >> "$ROOT/fetches"; exec /bin/sleep 60 ;; *"--abbrev-ref HEAD") echo main ;; worktree*) mkdir -p "$6" ;; esac; exit 0"#)
        var next = plan
        next.tmuxSession = "tako-next"
        next.worktreePath = ".tako/worktrees/next"
        try "0".write(to: shm.appendingPathComponent("tako-fetched-web"), atomically: true, encoding: .utf8)
        let result = try run(env: BoxBootstrap.environment(for: next, secrets: [:]), stdin: "")
        XCTAssertEqual(result.status, 0, result.output)
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("fetches"), encoding: .utf8), "x\nx\n")
        XCTAssertTrue(result.output.contains("step: The fetch failed, trying again (2 of 2)"), result.output)
        XCTAssertTrue(BoxBootstrap.notes(in: result.output).contains { $0.contains("(no answer within 10 seconds), so the maker starts from the box's older copy of main") }, result.output)
    }

    // MARK: - What a start fetches

    /// An origin with real git behind the box's, whose calls are logged, and a box that has its clone.
    private func realClone() throws -> URL {
        let origin = root.appendingPathComponent("origin")
        try onOrigin("git init -q -b main . && echo hi > file && git add . && git commit -q -m first")
        stub("git", #"echo "git $* signed=${GIT_CONFIG_VALUE_0:+yes} claude=${CLAUDE_CODE_OAUTH_TOKEN:+yes}" >> "$LOG"; exec /usr/bin/git "$@""#)
        XCTAssertEqual(try start("first", origin, base: "main").status, 0)
        return origin
    }

    @discardableResult
    private func onOrigin(_ script: String) throws -> String {
        let origin = root.appendingPathComponent("origin")
        try FileManager.default.createDirectory(at: origin, withIntermediateDirectories: true)
        let env = ["HOME": home.path, "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@t", "GIT_COMMITTER_NAME": "t", "GIT_COMMITTER_EMAIL": "t@t"]
        let result = try execute(["/bin/sh", "-c", "cd \"$1\" && " + script, "sh", origin.path], env: env, stdin: "", stubs: false)
        XCTAssertEqual(result.status, 0, result.output)
        return result.output.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Another agent with a worktree of its own; the log then holds this start's calls alone.
    private func start(_ name: String, _ origin: URL, base: String?, extra: [String: String] = [:]) throws -> (status: Int32, output: String) {
        try? FileManager.default.removeItem(at: log)
        var next = plan
        (next.repoURL, next.tmuxSession, next.worktreePath) = (origin.path, "tako-\(name)", ".tako/worktrees/\(name)")
        (next.worktreeBranch, next.worktreeBase) = ("ht/\(name)", base)
        let secrets = ["GH_TOKEN": "gho_abc123", "CLAUDE_CODE_OAUTH_TOKEN": "sk-ant-oat01-xyz"]
        return try run(env: BoxBootstrap.environment(for: next, secrets: secrets).merging(extra) { $1 }, stdin: "")
    }

    private func fetches() -> [String] {
        ((try? String(contentsOf: log, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init).filter { $0.contains(" fetch ") }
    }

    private var onDisk: URL { home.appendingPathComponent("work/web/.git/tako-fetched") }
    private var inRAM: URL { shm.appendingPathComponent("tako-fetched-web") }
    private func written(_ url: URL) -> Int { (try? String(contentsOf: url, encoding: .utf8)).flatMap { Int($0.trimmingCharacters(in: .whitespacesAndNewlines)) } ?? 0 }

    /// Everything was fetched long ago.
    private func age() throws {
        for url in [onDisk, inRAM] { try "1000\n".write(to: url, atomically: true, encoding: .utf8) }
        try? FileManager.default.removeItem(at: onDisk.appendingPathExtension("of"))
    }

    private func waitForTheRest() throws {
        let deadline = Date().addingTimeInterval(20)
        while written(onDisk) <= 1000 {
            guard Date() < deadline else { return XCTFail("the rest was never fetched: \(fetches())") }
            Thread.sleep(forTimeInterval: 0.05)
        }
    }

    private func inClone(_ arguments: String...) throws -> String {
        try execute(["/usr/bin/git", "-C", home.appendingPathComponent("work/web").path] + arguments, env: ["HOME": home.path], stdin: "", stubs: false)
            .output.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func testAStartWaitsForItsOwnBranchAndTheRestFollows() throws {
        let origin = try realClone()
        let newest = try onOrigin("echo more >> file && git commit -q -a -m second && git branch other && git tag v1 && git rev-parse HEAD")
        try age()
        let result = try start("a", origin, base: "main")
        XCTAssertEqual(result.status, 0, result.output)
        XCTAssertEqual(fetches().first?.contains("fetch -q --no-tags origin +refs/heads/main:refs/remotes/origin/main"), true, "\(fetches())")
        XCTAssertEqual(try inClone("rev-parse", "ht/a"), newest, "it starts from what GitHub has now")
        try waitForTheRest()
        XCTAssertEqual(try inClone("rev-parse", "origin/other"), newest)
        XCTAssertEqual(try inClone("rev-parse", "v1"), newest)
        let calls = fetches()
        XCTAssertEqual(calls.count, 2, "\(calls)")
        XCTAssertTrue(calls[1].contains("fetch -q origin signed=yes claude="), "\(calls)")
        XCTAssertTrue(calls[1].hasSuffix("claude="), "the job that stays has GitHub's sign-in and no other: \(calls)")

        // Within the minute there is nothing to ask for.
        XCTAssertEqual(try start("b", origin, base: "main").status, 0)
        XCTAssertEqual(fetches(), [])
    }

    /// One branch being new says nothing of another.
    func testAnotherBranchIsFetchedAlsoWithinTheMinute() throws {
        let origin = try realClone()
        try onOrigin("git branch other")
        try age()
        // The rest is still being fetched, as far as the next agent can tell.
        stub("setsid", "exit 0")
        XCTAssertEqual(try start("a", origin, base: "main").status, 0)
        XCTAssertEqual(try start("b", origin, base: "main").status, 0)
        XCTAssertEqual(fetches(), [])
        let newest = try onOrigin("git checkout -q other && echo more >> file && git commit -q -a -m second && git rev-parse HEAD")
        XCTAssertEqual(try start("c", origin, base: "other").status, 0)
        XCTAssertEqual(fetches().filter { $0.contains("+refs/heads/other:") }.count, 1, "\(fetches())")
        XCTAssertEqual(try inClone("rev-parse", "ht/c"), newest)
    }

    func testWhatIsNoBranchOnGitHubIsLookedForInAllOfIt() throws {
        let origin = try realClone()
        let commit = try onOrigin("git checkout -q -b topic && echo more >> file && git commit -q -a -m second && git rev-parse HEAD")
        try age()
        let exact = try start("a", origin, base: commit)
        XCTAssertEqual(exact.status, 0, exact.output)
        XCTAssertEqual(try inClone("rev-parse", "ht/a"), commit)
        XCTAssertEqual(fetches().map { $0.contains("fetch -q origin ") }, [true], "\(fetches())")

        try age()
        let missing = try start("b", origin, base: "gone")
        XCTAssertEqual(missing.status, 0, missing.output)
        XCTAssertFalse(missing.output.contains("The fetch failed"), missing.output)
        XCTAssertTrue(BoxBootstrap.notes(in: missing.output).contains { $0.contains("branch gone isn't on GitHub") }, missing.output)
        XCTAssertEqual(fetches().map { $0.contains("fetch -q origin ") }, [false, true], "\(fetches())")

        // A move compares its commits with all that GitHub has.
        try age()
        XCTAssertTrue(BoxBootstrap.said("held", in: try start("c", origin, base: "main", extra: ["TAKO_HOLD": "1"]).output))
        XCTAssertEqual(fetches().map { $0.contains("fetch -q origin ") }, [true], "\(fetches())")
    }

    func testABoxThatCameBackKnowsFromItsDiskWhatItFetched() throws {
        let origin = try realClone()
        try FileManager.default.removeItem(at: inRAM)
        XCTAssertEqual(try start("a", origin, base: "main").status, 0)
        XCTAssertEqual(fetches(), [], "the clone is seconds old")

        // Long ago, or by a clock that was ahead: neither is a reason not to look.
        for time in ["1000", "99999999999"] {
            try? FileManager.default.removeItem(at: inRAM)
            try? FileManager.default.removeItem(at: onDisk.appendingPathExtension("of"))
            stub("setsid", "exit 0")
            try time.write(to: onDisk, atomically: true, encoding: .utf8)
            XCTAssertEqual(try start("b\(time)", origin, base: "main").status, 0)
            XCTAssertEqual(fetches().count, 1, "\(time): \(fetches())")
        }
    }

    func testGitGetsGitHubsSignInWithoutAskingForItAndGoesOnWithoutOneThatIsRefused() throws {
        let origin = try realClone()
        try age()
        stub("setsid", "exit 0")
        stub("git", #"""
        echo "git $* signed=${GIT_CONFIG_VALUE_0:+yes}" >> "$LOG"
        case "$*" in *" fetch "*) [ -z "${GIT_CONFIG_VALUE_0:-}" ] || { echo "fatal: Authentication failed for 'x'" >&2; exit 128; } ;; esac
        exec /usr/bin/git "$@"
        """#)
        let result = try start("a", origin, base: "main")
        XCTAssertEqual(result.status, 0, result.output)
        XCTAssertEqual(fetches().map { $0.hasSuffix("signed=yes") }, [true, false], "\(fetches())")
        XCTAssertFalse(result.output.contains("The fetch failed") || result.output.contains("older copy"), result.output)
        let token = Data("x-access-token:gho_abc123".utf8).base64EncodedString()
        let calls = try String(contentsOf: log, encoding: .utf8)
        XCTAssertFalse(calls.contains("gho_abc123") || calls.contains(token), "no argument has it")
        for folder in [home.appendingPathComponent("work/web/.git"), shm] {
            let found = try execute(["/usr/bin/grep", "-rlF", token, folder.path], env: [:], stdin: "")
            XCTAssertEqual(found.output, "", "no file has it")
        }
    }

    // MARK: - What it really starts from

    /// No fetch moves the clone's own branch, so it is as old as the clone.
    func testWithoutItsBranchAnAgentStartsFromGitHubsDefaultBranchAsItIsNow() throws {
        let origin = try realClone()
        let newest = try onOrigin("echo more >> file && git commit -q -a -m second && git rev-parse HEAD")
        let short = try onOrigin("git rev-parse --short HEAD")
        for (name, base) in [("a", "gone"), ("b", nil)] as [(String, String?)] {
            try age()
            let result = try start(name, origin, base: base)
            XCTAssertEqual(result.status, 0, result.output)
            XCTAssertEqual(try inClone("rev-parse", "ht/\(name)"), newest, result.output)
            XCTAssertEqual(BoxBootstrap.base(in: result.output), "origin/main \(short)", result.output)
        }
        try age()
        XCTAssertTrue(BoxBootstrap.notes(in: try start("c", origin, base: "gone").output).contains("branch gone isn't on GitHub, so the maker starts from main."))

        // GitHub's default branch is another one by now.
        let renamed = try onOrigin("git checkout -q -b trunk && echo again >> file && git commit -q -a -m third && git rev-parse HEAD")
        try age()
        let moved = try start("d", origin, base: "gone")
        XCTAssertEqual(try inClone("rev-parse", "ht/d"), renamed, moved.output)
        XCTAssertTrue(BoxBootstrap.notes(in: moved.output).contains("branch gone isn't on GitHub, so the maker starts from trunk."), moved.output)
    }

    func testTheClonesOwnCopyIsTheLastResortAndIsNamedAsSuch() throws {
        let origin = try realClone()
        // Fetched within the minute, so GitHub isn't asked for its default branch.
        _ = try inClone("symbolic-ref", "--delete", "refs/remotes/origin/HEAD")
        let result = try start("a", origin, base: nil)
        XCTAssertEqual(result.status, 0, result.output)
        XCTAssertTrue(BoxBootstrap.notes(in: result.output).contains {
            $0.hasSuffix("so the maker starts from the box's own copy of main, which may be old.")
        }, result.output)
        XCTAssertEqual(BoxBootstrap.base(in: result.output)?.hasPrefix("main "), true, result.output)
    }

    func testAnAgentThatWasHereBeforeIsntSaidToStartFromMain() throws {
        let origin = try realClone()
        XCTAssertEqual(try start("a", origin, base: "main").status, 0)
        let old = try inClone("rev-parse", "--short", "ht/a")
        try onOrigin("echo more >> file && git commit -q -a -m second")
        _ = try inClone("worktree", "remove", "--force", ".tako/worktrees/a")
        try FileManager.default.removeItem(at: root.appendingPathComponent("tmux-session=tako-a"))
        try age()
        let again = try start("a", origin, base: "gone")
        XCTAssertEqual(again.status, 0, again.output)
        XCTAssertTrue(BoxBootstrap.notes(in: again.output).contains("branch gone isn't on GitHub. The maker goes on with its own branch ht/a."), again.output)
        XCTAssertEqual(BoxBootstrap.base(in: again.output), "ht/a \(old)")
    }

    func testOnlyARefAndACommitAreReadAsTheBase() {
        XCTAssertEqual(BoxBootstrap.base(in: "worktree\nbase: origin/main 1a2b3c4\ncreated\n"), "origin/main 1a2b3c4")
        for line in ["", "base: ", "base: main", "base: main xyz1", "base: a b 1a2b3c4", "base: ma\u{1b}[2J 1a2b3c4"] { XCTAssertNil(BoxBootstrap.base(in: line), line) }
    }

    func testAWorktreeThatCantBeMadeSaysWhyWithoutAddressesOrTokens() throws {
        let origin = try realClone()
        let secret = "ghp_" + String(repeating: "a", count: 36)
        stub("git", #"""
        case "$1 $2" in "worktree add") echo "fatal: 'x' is taken: https://u:p@example.com/r \#(secret) someone@example.com" >&2; echo "hint: try again" >&2; exit 128 ;; esac
        exec /usr/bin/git "$@"
        """#)
        let result = try start("a", origin, base: "main")
        XCTAssertNotEqual(result.status, 0)
        XCTAssertTrue(result.output.contains("git worktree add .tako/worktrees/a failed: fatal: 'x' is taken: (address) (token) (address)"), result.output)
        XCTAssertFalse(result.output.contains("example.com") || result.output.contains(secret), result.output)
    }

    // MARK: - Who commits are by

    func testCommitsAreByTheMacsAuthorUnlessTheBoxKnowsOne() throws {
        let origin = try realClone()
        let name = "Ann \"A'n\" $(touch pwned) `x` \\ Ö", author = GitAuthor.environment(config: "user.name\n\(name)\0user.email\nann@example.com\0")
        let result = try start("a", origin, base: "main", extra: author)
        XCTAssertEqual(result.status, 0, result.output)
        XCTAssertFalse(result.output.contains("example.com") || result.output.contains("Ann"), result.output)
        XCTAssertEqual(try inClone("config", "--local", "user.name"), name)
        XCTAssertEqual(try inClone("config", "--local", "user.email"), "ann@example.com")
        let tmux = try String(contentsOf: root.appendingPathComponent("tmux-env"), encoding: .utf8)
        XCTAssertFalse(tmux.contains("example.com"), "only the clone's config has it")
        let commit = try execute(["/usr/bin/git", "-C", home.appendingPathComponent("work/web/.tako/worktrees/a").path, "commit", "-q", "--allow-empty", "-m", "x"],
                                 env: ["HOME": home.path], stdin: "", stubs: false)
        XCTAssertEqual(commit.status, 0, commit.output)

        // What the user set on the box stays, at whatever level.
        for key in ["user.name", "user.email"] { _ = try inClone("config", "--local", "--unset", key) }
        _ = try inClone("config", "--global", "user.email", "own@example.com")
        XCTAssertEqual(try start("b", origin, base: "main", extra: author).status, 0)
        XCTAssertEqual(try inClone("config", "user.email"), "own@example.com")
        XCTAssertEqual(try inClone("config", "--local", "--get", "user.email"), "")
        XCTAssertEqual(try inClone("config", "user.name"), name)
    }

    func testTheMacsAuthorIsReadAsGitWouldUseIt() throws {
        XCTAssertEqual(GitAuthor.environment(config: "user.name\nOld\0user.name\n Two\nlines\t\0user.email\n-x\0user.other\nz\0"), ["TAKO_GIT_NAME": "Two lines"])
        XCTAssertEqual(GitAuthor.environment(config: ""), [:])
        try onOrigin("git init -q . && git config user.name 'Repo Name' && git config user.email repo@example.com")
        XCTAssertEqual(GitAuthor.environment(folder: root.appendingPathComponent("origin").path), ["TAKO_GIT_NAME": "Repo Name", "TAKO_GIT_EMAIL": "repo@example.com"])
        XCTAssertEqual(GitAuthor.environment(folder: root.appendingPathComponent("none").path), [:])
    }

    // MARK: - The light script

    func testTheLightScriptLeavesABoxThatIsNotSetUpToTheFullOne() throws {
        let config = RemoteAgentConfig(port: 47_830, home: home.path)
        let env = BoxBootstrap.environment(for: plan, secrets: ["GH_TOKEN": "gho_abc123"], home: home.path)
        XCTAssertEqual(try run(env: env, stdin: "", files: config.files(), light: true).status, Int32(BoxBootstrap.notReady))
        XCTAssertFalse(FileManager.default.fileExists(atPath: home.appendingPathComponent("work/web").path), "it touches nothing")
        XCTAssertEqual(try run(env: env, stdin: "", files: config.files()).status, 0)

        try? FileManager.default.removeItem(at: log)
        var next = plan
        next.tmuxSession = "tako-next"
        next.worktreePath = ".tako/worktrees/next"
        let light = try run(env: BoxBootstrap.environment(for: next, secrets: [:], home: home.path), stdin: "", files: config.files(), light: true)
        XCTAssertEqual(light.status, 0, light.output)
        XCTAssertTrue(BoxBootstrap.said("created", in: light.output), light.output)
        let calls = try String(contentsOf: log, encoding: .utf8)
        XCTAssertFalse(calls.contains("clone") || calls.contains("fetch") || calls.contains("apt-get"), calls)
        let short = BoxBootstrap.script(files: config.files(), light: true)
        XCTAssertFalse(config.files().contains { short.contains(Data($0.contents.utf8).base64EncodedString()) }, "it carries no files")

        // Files from another version of Sandtrout: the running agent gets the new ones first.
        try waitForMosh()
        let newer = RemoteAgentConfig(port: 47_831, home: home.path)
        XCTAssertEqual(try run(env: env, stdin: "", files: newer.files(), light: true).status, Int32(BoxBootstrap.notReady))
        XCTAssertEqual(try run(env: env, stdin: "", files: newer.files()).output, "attached\n")
        XCTAssertEqual(try run(env: env, stdin: "", files: newer.files(), light: true).output, "attached\n")
    }

    /// Sent while the Mac still looks at what goes along; the agent's own part follows.
    func testTheBoxsOwnPartMakesTheCloneAndStartsNoAgent() throws {
        let files = RemoteAgentConfig(port: 47_830, home: home.path).files()
        let env = BoxBootstrap.environment(for: plan, secrets: ["GH_TOKEN": "gho_abc123"], home: home.path)
        let box = try run(env: env, stdin: "", files: files, boxOnly: true)
        XCTAssertEqual(box.status, 0, box.output)
        XCTAssertTrue(BoxBootstrap.said("cloned", in: box.output) && BoxBootstrap.said("box-ready", in: box.output), box.output)
        XCTAssertFalse(BoxBootstrap.said("worktree", in: box.output) || BoxBootstrap.said("created", in: box.output), box.output)
        let left = try FileManager.default.contentsOfDirectory(atPath: shm.path)
        XCTAssertFalse(left.contains { $0.hasSuffix(".env") || $0.contains("step") }, "\(left)")
        let agent = try run(env: env, stdin: "", files: files, light: true)
        XCTAssertEqual(agent.status, 0, agent.output)
        XCTAssertTrue(BoxBootstrap.said("worktree", in: agent.output) && BoxBootstrap.said("created", in: agent.output), agent.output)
        XCTAssertFalse(BoxBootstrap.said("cloned", in: agent.output), agent.output)
        try waitForMosh()
    }

    /// Claude calls the channel's server unknown unless its own config names it.
    func testClaudeIsToldOnceOfTheServerItsChannelUses() throws {
        let config = RemoteAgentConfig(port: 47_830, home: home.path)
        stub("claude", #"echo "claude $*" >> "$LOG"; [ "$2" = add ] && echo "{\"url\": \"$8\"}" > "$HOME/.claude.json"; exit 0"#)
        let wrapper = root.appendingPathComponent("claude-wrapper")
        try config.claudeWrapper().write(to: wrapper, atomically: true, encoding: .utf8)
        func claude(_ channels: Bool) throws -> [String] {
            try? FileManager.default.removeItem(at: log)
            var env = ["HOME": home.path, "LOG": log.path, "HT_HOOK_TOKEN": "secret-1", "HT_SESSION_ID": "S"]
            if channels { env["HT_CHANNELS"] = "1" }
            let result = try execute(["/bin/sh", wrapper.path, "--resume", "x"], env: env, stdin: "")
            XCTAssertEqual(result.status, 0, result.output)
            return try String(contentsOf: log, encoding: .utf8).split(separator: "\n").map(String.init)
        }
        XCTAssertEqual(try claude(false).count, 1, "without channels it has nothing to know")
        let first = try claude(true)
        XCTAssertEqual(first.count, 3, "\(first)")
        XCTAssertEqual(first.dropFirst().first, "claude mcp add --scope user --transport http tako http://127.0.0.1:47830/mcp "
            + "--header Authorization: Bearer ${HT_HOOK_TOKEN} --header X-HT-Session: ${HT_SESSION_ID}", "names, no token")
        let second = try claude(true)
        XCTAssertEqual(second.count, 1)
        XCTAssertEqual(second.first?.contains("--dangerously-load-development-channels server:tako --resume x"), true, "\(second)")  // rebrand:keep: names on a box stay
    }

    /// With the real git: the checkout happens outside the lock, and one that was cut off is
    /// finished by the next start instead of leaving the agent an empty folder.
    func testWorktreesAreCheckedOutWholeByRealGit() throws {
        let origin = root.appendingPathComponent("origin")
        let make = """
        git init -q -b main "$1" && cd "$1" && echo hi > file && git add . && git -c user.name=t -c user.email=t@t commit -q -m first
        """
        XCTAssertEqual(try execute(["/bin/sh", "-c", make, "sh", origin.path], env: ["HOME": home.path], stdin: "", stubs: false).status, 0)
        try FileManager.default.removeItem(at: bin.appendingPathComponent("git"))
        var plan = self.plan
        plan.repoURL = origin.path
        let tree = home.appendingPathComponent("work/web/.tako/worktrees/w")
        let first = try run(env: BoxBootstrap.environment(for: plan, secrets: [:]), stdin: "")
        XCTAssertEqual(first.status, 0, first.output)
        XCTAssertEqual(try String(contentsOf: tree.appendingPathComponent("file"), encoding: .utf8), "hi\n")

        try FileManager.default.removeItem(at: root.appendingPathComponent("tmux-session=tako-1a2b3c4d"))
        try FileManager.default.removeItem(at: tree.appendingPathComponent("file"))
        try Data().write(to: home.appendingPathComponent("work/web/.git/tako-pending-tako-1a2b3c4d"))
        XCTAssertEqual(try run(env: BoxBootstrap.environment(for: plan, secrets: [:]), stdin: "").status, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: tree.appendingPathComponent("file").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: home.appendingPathComponent("work/web/.git/tako-pending-tako-1a2b3c4d").path))
    }

    func testTheMoshJobCarriesNoSecret() throws {
        stub("sudo", #"case "$*" in *apt-get*) env >> "$ROOT/job-env" ;; esac; echo "sudo $*" >> "$LOG"; exit 0"#)
        let bridge = BoxBootstrap.bridgeEnvironment(for: plan, token: "tok123", port: 47_830)
        _ = try run(env: BoxBootstrap.environment(for: plan, secrets: ["GH_TOKEN": "gho_abc123"], bridge: bridge), stdin: "")
        try waitForMosh()
        let calls = try String(contentsOf: log, encoding: .utf8)
        XCTAssertTrue(calls.contains("install -y -qq mosh"), calls)
        let job = try String(contentsOf: root.appendingPathComponent("job-env"), encoding: .utf8)
        XCTAssertFalse(job.contains("gho_abc123") || job.contains("tok123"), "it outlives the setup, so its environment holds nothing")
    }

    func testAgentsClosedWhileTheBoxWasAwayAreEnded() throws {
        let env = BoxBootstrap.environment(for: plan, secrets: [:], ended: ["tako-gone", plan.tmuxSession, "bad; name"])
        XCTAssertEqual(env["TAKO_END"], "tako-gone")
        _ = try run(env: env, stdin: "")
        XCTAssertTrue(try String(contentsOf: log, encoding: .utf8).contains("tmux kill-session -t =tako-gone"))
    }

    func testOnlyPlainTokensArePassed() {
        let env = BoxBootstrap.environment(for: plan, secrets: ["GH_TOKEN": "gho_ok", "CLAUDE_CODE_OAUTH_TOKEN": "x'; rm -rf ~; '"])
        XCTAssertEqual(env["GH_TOKEN"], "gho_ok")
        XCTAssertNil(env["CLAUDE_CODE_OAUTH_TOKEN"])
        XCTAssertFalse(BoxBootstrap.script.contains("gho_ok"), "secrets travel as env, never in the script")
    }

    func testLauncherReadsAndDeletesTheSecretFile() throws {
        try FileManager.default.createDirectory(at: home.appendingPathComponent("work/web/sub"), withIntermediateDirectories: true)
        var plan = self.plan
        plan.remoteDir = "sub"
        plan.firstCommand = nil
        plan.command = #"echo "token=$GH_TOKEN dir=$(basename "$PWD")""#
        let secrets = shm.appendingPathComponent("tako-tako-1a2b3c4d.env")
        try "export GH_TOKEN='gho_abc'\n".write(to: secrets, atomically: true, encoding: .utf8)
        let launcher = root.appendingPathComponent("launcher.sh")
        try BoxBootstrap.launcher(for: plan).write(to: launcher, atomically: true, encoding: .utf8)
        let result = try execute(["/bin/sh", launcher.path], env: ["HOME": home.path, "TAKO_SHM_DIR": shm.path], stdin: "")
        XCTAssertEqual(result.output, "token=gho_abc dir=sub\n")
        XCTAssertFalse(FileManager.default.fileExists(atPath: secrets.path))
    }

    // MARK: - Bridge

    func testBridgeFilesAndVariablesReachTheSession() throws {
        let config = RemoteAgentConfig(port: 47_830, home: home.path)
        var plan = self.plan
        plan.label = "it's-api"
        plan.channels = true
        let bridge = BoxBootstrap.bridgeEnvironment(for: plan, token: "tok123", port: 47_830)
        let env = BoxBootstrap.environment(for: plan, secrets: ["GH_TOKEN": "gho_abc123"], bridge: bridge, home: home.path)
        let result = try run(env: env, stdin: BoxBootstrap.launcher(for: plan), files: config.files())
        XCTAssertEqual(result.status, 0, result.output)
        for file in config.files() {
            XCTAssertEqual(try String(contentsOfFile: file.path, encoding: .utf8), file.contents, file.path)
            let mode = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int
            XCTAssertEqual(mode, file.executable ? 0o755 : 0o644, file.path)
        }
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: home.appendingPathComponent(".tako/bin/agy").path))

        // The env file carries the bridge variables, quoted, and tmux's own environment doesn't.
        let envFile = shm.appendingPathComponent("tako-tako-1a2b3c4d.env")
        let sourced = try execute(["/bin/sh", "-c", #". "$1"; printf '%s|%s|%s|%s|%s|%s' "$HT_SESSION_ID" "$HT_HOOK_TOKEN" "$HT_LABEL" "$TAKO_BRIDGE_PORT" "$HT_CHANNELS" "$GH_TOKEN""#, "sh", envFile.path],
                                  env: [:], stdin: "")
        XCTAssertEqual(sourced.output, "S|tok123|it's-api|47830|1|gho_abc123")
        let tmuxEnv = try String(contentsOf: root.appendingPathComponent("tmux-env"), encoding: .utf8)
        XCTAssertFalse(tmuxEnv.contains("tok123"))

        // A second attach rewrites the files (an update reaches running boxes) and nothing else.
        try waitForMosh()
        try "stale".write(toFile: config.htPath, atomically: true, encoding: .utf8)
        let again = try run(env: env, stdin: "", files: config.files())
        XCTAssertEqual(again.output, "attached\n")
        XCTAssertEqual(try String(contentsOfFile: config.htPath, encoding: .utf8), config.htShim())
    }

    func testAgyGetsSandtroutsServerOnlyWhenItIsSetUp() throws {
        let config = RemoteAgentConfig(port: 47_830, home: home.path)
        let gemini = home.appendingPathComponent(".gemini/config/mcp_config.json")
        let env = BoxBootstrap.environment(for: plan, secrets: [:], home: home.path)
        _ = try run(env: env, stdin: "", files: config.files())
        XCTAssertFalse(FileManager.default.fileExists(atPath: gemini.path), "no ~/.gemini: agy isn't set up on this box")

        try FileManager.default.createDirectory(at: gemini.deletingLastPathComponent(), withIntermediateDirectories: true)
        try #"{"mcpServers": {"mine": {"command": "x"}}}"#.write(to: gemini, atomically: true, encoding: .utf8)
        _ = try run(env: env, stdin: "", files: config.files())
        let merged = try JSONSerialization.jsonObject(with: Data(contentsOf: gemini)) as? [String: Any]
        let servers = merged?["mcpServers"] as? [String: Any]
        XCTAssertNotNil(servers?["mine"], "the user's servers stay")
        XCTAssertEqual((servers?["tako"] as? [String: Any])?["command"] as? String, config.htPath)  // rebrand:keep: names on a box stay
        XCTAssertEqual((servers?["browser"] as? [String: Any])?["args"] as? [String], ["mcp", "browser"])
    }

    func testAnUnexpectedHomeFails() throws {
        let env = BoxBootstrap.environment(for: plan, secrets: [:], home: "/home/user")
        let result = try run(env: env, stdin: "")
        XCTAssertNotEqual(result.status, 0)
        XCTAssertTrue(result.output.contains("not /home/user"), result.output)
    }

    // MARK: - Helpers

    private func stub(_ name: String, _ body: String) {
        let url = bin.appendingPathComponent(name)
        try? ("#!/bin/sh\n" + body + "\n").write(to: url, atomically: true, encoding: .utf8)
        try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    }

    /// A second goes by with every look at the clock. The pause between two gives what is waited for
    /// the time to start.
    private func stubClock() {
        stub("sleep", "exec /bin/sleep 0.1")
        stub("date", #"echo x >> "$ROOT/ticks"; echo $((1800000000 + $(wc -l < "$ROOT/ticks")))"#)
    }

    private func run(env: [String: String], stdin: String, files: [RemoteAgentConfig.File] = [],
                     name: String = "bootstrap.sh", light: Bool = false, boxOnly: Bool = false) throws -> (status: Int32, output: String) {
        let script = root.appendingPathComponent(name)
        try BoxBootstrap.script(files: files, light: light, boxOnly: boxOnly).write(to: script, atomically: true, encoding: .utf8)
        var environment = env
        environment["HOME"] = home.path
        environment["TAKO_SHM_DIR"] = shm.path
        environment["LOG"] = log.path
        environment["BIN"] = bin.path
        environment["ROOT"] = root.path
        return try execute(["/bin/sh", script.path], env: environment, stdin: stdin)
    }

    /// mosh is installed by a job nobody waits for, except here.
    private func waitForMosh() throws {
        let deadline = Date().addingTimeInterval(20)
        while !FileManager.default.fileExists(atPath: shm.appendingPathComponent("tako-mosh-tried").path) {
            guard Date() < deadline else { return XCTFail("the mosh job never ended") }
            Thread.sleep(forTimeInterval: 0.05)
        }
    }

    private func execute(_ argv: [String], env: [String: String], stdin: String, stubs: Bool = true) throws -> (status: Int32, output: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: argv[0])
        process.arguments = Array(argv.dropFirst())
        var environment = env
        environment["PATH"] = (stubs ? bin.path + ":" : "") + "/usr/bin:/bin"
        process.environment = environment
        let input = Pipe()
        let out = Pipe()
        process.standardInput = input
        process.standardOutput = out
        process.standardError = out
        try process.run()
        input.fileHandleForWriting.write(Data(stdin.utf8))
        try input.fileHandleForWriting.close()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: data, as: UTF8.self))
    }
}

/// The box's `flock` (util-linux), which macOS lacks: locks the caller's open file, as it does.
enum FlockStub {
    static func install(in bin: URL) {
        let url = bin.appendingPathComponent("flock")
        let script = #"""
        #!/usr/bin/perl
        use Fcntl ':flock';
        my $wait = 0;
        if ($ARGV[0] eq '-w') { shift; $wait = shift; }
        exit 0 if $ARGV[0] eq '-u';
        open(my $file, '>&=', $ARGV[0]) or exit 1;
        $SIG{ALRM} = sub { exit 1 };
        alarm $wait if $wait;
        exit(flock($file, LOCK_EX) ? 0 : 1);
        """#
        try? script.write(to: url, atomically: true, encoding: .utf8)
        try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    }
}
