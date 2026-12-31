import Foundation
import XCTest
@testable import Sandtrout

/// Use the real JSON/CLI boundary. Docker exec replaces the production SSH transport.
@MainActor
final class ScheduleWireTests: XCTestCase {
    func testSwiftToLinux() async throws {
        let env = ProcessInfo.processInfo.environment
        let docker = try XCTUnwrap(env["REHEARSAL_DOCKER"])
        let container = try XCTUnwrap(env["REHEARSAL_CONTAINER"])
        let client = ScheduleClient { command, input in
            let line = try command.remoteLine().split(separator: " ").dropFirst().map(String.init)
            let process = Process()
            process.executableURL = URL(fileURLWithPath: docker)
            process.arguments = ["exec", "-i", container, "python", "-IB", "/check/tako-schedule"] + line
            let result = try ChildProcess.run(process, input: input, capturesErrors: true, timeout: 35, limit: 2097152)
            return try ScheduleClient.output(of: result, for: command)
        }
        let model = ScheduledTasksModel(client: client)
        await model.reload()
        XCTAssertTrue(model.canChange)
        let folders = try await model.projects()
        XCTAssertEqual(folders.folders, ["work/site"])
        let request = ScheduleDraft(name: "check-css", cwd: "work/site", timeoutMinutes: "3", mode: "goal",
                                    brief: "Make it shorter. Keep the meaning.", attempts: "1")
        try await model.create(request)
        let job = try XCTUnwrap(model.tasks.first)
        XCTAssertEqual(job.modeName, "Goal")
        XCTAssertFalse(job.enabled)
        XCTAssertEqual(job.everyMinutes, 1440)
        var timing = ScheduleTiming(job)
        timing.everyMinutes = "360"
        try await model.adjust(job, timing: timing)
        XCTAssertEqual(model.tasks.first?.everyMinutes, 360)
        let finished = try await run(model)
        let won = try XCTUnwrap(finished.run(nil))
        XCTAssertEqual(won.goalPhase, "review")
        XCTAssertTrue(finished.reviewPatch(mode: job.mode, run: won)?.contains("+simple") == true)
        XCTAssertEqual(finished.evidence?.measuredSaving?.reduction, 0.5)
        try await discuss(model, after: finished, run: won.id)
        await model.reload()
        XCTAssertFalse(try XCTUnwrap(model.tasks.first).enabled)
        XCTAssertEqual(model.tasks.first?.lastRun?.id, won.id)
        try await checkAcknowledgement(model)
        try await tryFirstRun(model, draft: request)
    }

    private func checkAcknowledgement(_ model: ScheduledTasksModel) async throws {
        let job = try XCTUnwrap(model.tasks.first)
        XCTAssertTrue(job.needsAttention)
        await model.markSeen(true, job)
        await model.reload()
        let seen = try XCTUnwrap(model.tasks.first)
        XCTAssertEqual(seen.seen, true)
        XCTAssertFalse(seen.needsAttention)
        XCTAssertEqual(job.lastRun, seen.lastRun)
        XCTAssertFalse(seen.enabled)
        await model.markSeen(false, seen)
        XCTAssertTrue(try XCTUnwrap(model.tasks.first).needsAttention)
    }

    private func tryFirstRun(_ model: ScheduledTasksModel, draft: ScheduleDraft) async throws {
        var second = draft
        second.name = "start-once"
        try await model.create(second)
        let snapshot = try await model.thread(second.name, run: nil)
        let job = try XCTUnwrap(snapshot.firstTask(named: second.name, mode: "goal"))
        XCTAssertTrue(snapshot.canStartFirst(job))
        try await model.startFirst(job, from: snapshot)
        do {
            try await model.startFirst(job, from: snapshot)
            XCTFail("A stale control started a second run")
        } catch ScheduleError.refused { }
        let finished = try await completion(model, name: second.name)
        XCTAssertEqual(finished.run(nil)?.goalPhase, "review")
        XCTAssertNil(finished.firstRun)
        await model.reload()
        let current = try XCTUnwrap(model.tasks.first { $0.name == second.name })
        XCTAssertFalse(current.enabled)
        XCTAssertFalse(current.queued)
    }

    private func run(_ model: ScheduledTasksModel) async throws -> AutomationThread {
        let name = "check-css"
        let fresh = try await model.thread(name, run: nil)
        XCTAssertTrue(fresh.online)
        let save = AutomationRequest(fresh, scope: .next, text: "Withdraw before launch")
        let delivery = try await model.direct(name, save)
        let id = delivery.id
        let saved = try XCTUnwrap(delivery.thread)
        XCTAssertEqual(saved.pendingNotes?.map(\.id), [id])
        let remove = AutomationRequest(saved, scope: .withdraw, text: "", note: id)
        let first = try await model.direct(name, remove)
        let retried = try await model.direct(name, remove)
        XCTAssertEqual(first.id, retried.id)
        XCTAssertEqual(first.thread?.pendingNotes?.count, 0)
        do {
            _ = try await model.direct(name, AutomationRequest(saved, scope: .ask, text: "A stale note"))
            XCTFail("A withdrawn note did not invalidate a pending start")
        } catch ScheduleError.refused { }
        let ready = try XCTUnwrap(retried.thread)
        let launch = AutomationRequest(ready, scope: .ask, text: "Only change file.txt.")
        let receipt = try await model.direct(name, launch)
        let second = try await model.direct(name, launch)
        XCTAssertEqual(receipt.id, second.id)
        XCTAssertTrue(receipt.thread?.queued == true)
        return try await completion(model, name: name)
    }

    private func completion(_ model: ScheduledTasksModel, name: String) async throws -> AutomationThread {
        let until = Date().addingTimeInterval(150)
        while Date() < until {
            let snapshot = try await model.thread(name, run: nil)
            if let last = snapshot.run(nil), last.state != .running {
                XCTAssertEqual(snapshot.history.count, 1)
                XCTAssertEqual(snapshot.pendingNotes?.count, 0)
                return snapshot
            }
            try await Task.sleep(for: .milliseconds(300))
        }
        throw ScheduleError.unexpectedReply
    }

    private func discuss(_ model: ScheduledTasksModel, after result: AutomationThread, run: Int) async throws {
        let name = "check-css"
        let question = AutomationRequest(result, scope: .question, text: "What was measured?", discussing: run)
        let delivery = try await model.direct(name, question)
        let id = delivery.id
        let conversation = try XCTUnwrap(delivery.thread)
        XCTAssertEqual(conversation.openQuestion?.id, id)
        await model.reload()
        XCTAssertEqual(model.tasks.first?.questionRun, run)
        for text in ["Only bytes", "What else should I verify?"] {
            let note = AutomationRequest(conversation, scope: .clarify, text: text, discussing: run)
            let reply = try await model.direct(name, note)
            XCTAssertEqual(reply.thread?.clarifications(id).last?.text, text)
        }
        let until = Date().addingTimeInterval(45)
        while Date() < until {
            let latest = try await model.thread(name, run: run)
            if latest.openQuestion == nil {
                XCTAssertEqual(latest.questions.last?.state, "answered")
                XCTAssertEqual(latest.questions.last?.detail, "steered")
                XCTAssertEqual(latest.clarifications(id).map(\.state), ["submitted", "submitted"])
                XCTAssertEqual(result.result, latest.result)
                return
            }
            try await Task.sleep(for: .milliseconds(300))
        }
        throw ScheduleError.unexpectedReply
    }
}
