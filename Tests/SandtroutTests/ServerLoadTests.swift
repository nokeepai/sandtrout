import XCTest
@testable import Sandtrout

@MainActor
final class ServerLoadTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func answer(_ change: (inout [String: BrainJSON]) -> Void = { _ in }) throws -> BrainJSON {
        let text = """
        {"at": 5.5, "processor_percent": 38, "processors": 96, "memory_used": 44023414784, "memory_total": 137438953472,
         "disk_used": 500000000000, "disk_total": 1900000000000, "everything_else": 30064771072,
         "agents": [{"agent": "a1", "label": "small", "memory": 1073741824}, {"agent": "a2", "label": "big", "memory": 9663676416}, {"label": "no id"}]}
        """
        var fields = try XCTUnwrap(try JSONDecoder().decode(BrainJSON.self, from: Data(text.utf8)).fields)
        change(&fields)
        return .object(fields)
    }

    func testTheServicesAnswerBecomesTheNumbersOnThePage() throws {
        let stats = try XCTUnwrap(ServerStats(load: answer(), at: now))
        XCTAssertEqual(stats.cpuPercent, 38)
        XCTAssertEqual(stats.memory, BoxMemory(totalMB: 131_072, availableMB: 131_072 - 41_984))
        XCTAssertEqual(stats.uses?.map(\.label), ["big", "small"], "the largest first")
        XCTAssertEqual(stats.uses?.first?.memoryMB, 9_216)
        XCTAssertEqual(stats.otherMB, 28_672)
        XCTAssertTrue(stats.isFresh(now: now))
    }

    func testAnAnswerThatCannotBeTrueIsNone() throws {
        XCTAssertNil(ServerStats(load: .null))
        XCTAssertNil(ServerStats(load: try answer { $0["memory_total"] = .int(0) }))
        XCTAssertNil(ServerStats(load: try answer { $0["memory_used"] = .int(.max) }))
        XCTAssertNil(ServerStats(load: try answer { $0["disk_used"] = .int(-1) }))
        XCTAssertNil(ServerStats(load: try answer { $0["disk_total"] = nil }))
    }

    func testSizesReadLikeFreeAndDf() {
        XCTAssertEqual([0, 820, 1_024, 4_300, 41_984, 1_258_291].map(ServerStats.size), ["0 MB", "820 MB", "1.0 GB", "4.2 GB", "41 GB", "1.2 TB"])
    }

    func testOldNumbersStayWithTheReason() async throws {
        struct Down: LocalizedError { var errorDescription: String? { "The service isn't connected." } }
        let good = try answer()
        var isDown = false
        let model = ServerLoadModel { if isDown { throw Down() } else { return good } }
        await model.look { self.now }
        XCTAssertEqual(model.load?.at, now)
        isDown = true
        await model.look { self.now }
        XCTAssertEqual(model.load?.problem, "The service isn't connected", "it goes into a sentence")
        XCTAssertEqual(model.load?.uses?.count, 2)
        isDown = false
        await model.look { self.now }
        XCTAssertNil(model.load?.problem)
    }

    func testAQuestionThatIsNeverAnsweredDoesNotHoldThePage() async {
        let model = ServerLoadModel(measure: { try await Task.sleep(for: .seconds(60)); return .null }, wait: {})
        await model.look { self.now }
        XCTAssertEqual(model.load?.problem, "the service didn't answer in time")
    }

    func testASilentServiceIsAskedOnceAndItsLateAnswerCounts() async throws {
        var asked = 0
        var answers: CheckedContinuation<BrainJSON, Never>?
        let model = ServerLoadModel(measure: {
            asked += 1
            return await withCheckedContinuation { answers = $0 }
        }, wait: { try? await Task.sleep(for: .milliseconds(30)) })
        for _ in 0..<4 { await model.look { self.now } }
        XCTAssertEqual(asked, 1)
        answers?.resume(returning: try answer())
        await model.look { self.now }
        XCTAssertNil(model.load?.problem)
        XCTAssertEqual(asked, 1)
    }

    func testAgentsTheServiceDoesNotKnowAreNamed() {
        XCTAssertEqual(ServerLoadModel.note(measured: 0, others: []), "No maker is running.")
        XCTAssertNil(ServerLoadModel.note(measured: 2, others: []))
        XCTAssertEqual(ServerLoadModel.note(measured: 0, others: ["api"]),
                       "None of the service's makers is running. Started the old way, so counted under everything else: @api.")
        XCTAssertTrue(ServerLoadModel.note(measured: 1, others: (1...10).map { "a\($0)" })?.hasSuffix("@a8 and 2 more.") == true)
    }

    func testThePollFillsInOnlyWhileTheServiceIsSilent() throws {
        let load = try XCTUnwrap(ServerStats(load: answer(), at: now))
        var lost = load
        lost.problem = "gone"
        let polled = ServerStats(cpuPercent: 5, at: now)
        XCTAssertEqual(ServerLoadModel.shown(load: load, polled: polled, now: now), load)
        XCTAssertEqual(ServerLoadModel.shown(load: lost, polled: polled, now: now), polled)
        XCTAssertEqual(ServerLoadModel.shown(load: lost, polled: ServerStats(at: now.addingTimeInterval(-300)), now: now), lost)
        XCTAssertNil(ServerLoadModel.shown(load: nil, polled: nil, now: now))
    }
}
