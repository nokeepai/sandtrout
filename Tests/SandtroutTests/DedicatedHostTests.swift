import Foundation
import XCTest
@testable import Sandtrout

final class DedicatedHostTests: XCTestCase {
    private var key: String {
        let bytes = Data([0,0,0,11]) + Data("ssh-ed25519".utf8) + Data([0,0,0,32]) + Data(repeating: 19, count: 32)
        return "ssh-ed25519 " + bytes.base64EncodedString()
    }

    func testRegistrationRequiresTrustedEd25519AndSafeTarget() throws {
        let host = try DedicatedHost("127.0.0.1:2201 \(key) user@vm\n")
        XCTAssertEqual(host.address, "127.0.0.1:2201")
        XCTAssertEqual(host.pin, key)
        XCTAssertEqual(try DedicatedHost("guest.local \(key)").address, "guest.local:22")
        for invalid in ["-oProxyCommand=q", "a:0", "a:65536", "a:22:2", "root@guest", "a\nProxyCommand", "a%h"] {
            XCTAssertThrowsError(try DedicatedHost("\(invalid) \(key)"))
        }
        XCTAssertThrowsError(try DedicatedHost("a ssh-ed25519 AAAA"))
        XCTAssertThrowsError(try DedicatedHost("a \(key)\nb \(key)"))
    }

    func testPrivateProfileRoutesOnlyPairedPanesAndSchedules() throws {
        let host = try DedicatedHost("tako-workspace.invalid:22 \(key)")
        XCTAssertEqual(host.host, DedicatedHost.workspace)
        var endpoint = BoxEndpoint(boxID: host.id, user: "user", host4: host.host, port4: host.port,
                                   hostKeyAlias: "test", knownHostsPath: "/tmp/test")
        let config = CloudTransport.sshConfig(for: endpoint)
        XCTAssertTrue(config.contains("ProxyCommand " + DedicatedHost.workspaceProxy))
        XCTAssertTrue(config.contains("StrictHostKeyChecking yes"))
        XCTAssertTrue(config.contains("HostKeyAlias test"))
        let paired = try ScheduleClient.arguments(for: .list, workspace: host.host)
        XCTAssertEqual(Array(paired.prefix(2)), ["-F", DedicatedHost.profile])
        XCTAssertEqual(Array(paired.suffix(2)), ["tako-automation", "/usr/local/bin/tako-schedule list"])
        endpoint.host4 = "127.0.0.1"
        XCTAssertFalse(CloudTransport.sshConfig(for: endpoint).contains("ProxyCommand"))
        let direct = try ScheduleClient.arguments(for: .list, workspace: endpoint.host4)
        XCTAssertFalse(direct.contains("-F"))
    }

    func testOfflineClosesSurviveRelaunchAndOnlyRetryOnTheRightGuest() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try CloudSettings.makePrivateFolder(dir)
        defer { try? FileManager.default.removeItem(at: dir) }
        let host = try DedicatedHost("guest.local \(key)")
        try Data(host.line.utf8).write(to: dir.appendingPathComponent("host.pub"))
        let records = ["closed": BoxRecord(boxID: host.id, ended: ["tako-0123abcd"]),
                       "starting": BoxRecord(boxID: host.id, ended: ["tako-11223344", "other"]),
                       "old": BoxRecord(boxID: "old", ended: ["tako-deadbeef"])]
        try JSONEncoder().encode(records).write(to: dir.appendingPathComponent(CloudFile.boxes))
        XCTAssertTrue(BoxManager.hasOpenRuns(in: dir))
        func manager() -> BoxManager { BoxManager(provider: DedicatedProvider(directory: dir), directory: dir) }
        let protected: Set<String> = ["tako-11223344"]
        await manager().retryCloses(host: host.id, protecting: protected) { _ in false }
        let reloaded = manager()
        await reloaded.retryCloses(host: host.id, protecting: protected) { command in
            XCTAssertTrue(command.contains("kill-session -t =tako-0123abcd "))
            return true
        }
        let stored = await manager().allRecords
        XCTAssertNil(stored["closed"]?.ended)
        XCTAssertEqual(stored["starting"], records["starting"])
        XCTAssertEqual(stored["old"], records["old"])
    }

    func testNoServerActionsOrReuseOfAnUnrelatedID() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try CloudSettings.makePrivateFolder(dir)
        defer { try? FileManager.default.removeItem(at: dir) }
        let provider = DedicatedProvider(directory: dir)
        XCTAssertNil(DedicatedHost.configured(in: dir))
        try "host \(key)".write(to: dir.appendingPathComponent("host.pub"), atomically: true, encoding: .utf8)
        let target = try provider.target()
        XCTAssertThrowsError(try provider.target("previous-host"))
        let boxes = BoxManager(provider: provider, directory: dir, publicKey: { "public" })
        let project = CloudProject(root: "/repo", name: "repo")
        do { _ = try await boxes.up(project, .attach); XCTFail("Unexpected attachment") }
        catch { XCTAssertEqual(error as? BoxError, .stopped) }
        let endpoint = try await boxes.ensureRunning(project, .start)
        XCTAssertEqual(endpoint.boxID, target.id)
        let report = await boxes.heartbeat([:])
        XCTAssertTrue(report.stopped.isEmpty)
        do { try await boxes.stop(project); XCTFail("Stopped VM") } catch { XCTAssertTrue(error is BoxError) }
        do { try await provider.delete(target.id); XCTFail("Deleted VM") } catch { XCTAssertTrue(error is BoxError) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent(CloudFile.usage).path))
    }
}
