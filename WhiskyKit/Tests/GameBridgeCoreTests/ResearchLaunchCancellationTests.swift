// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import XCTest
@testable import GameBridgeCore

@MainActor private final class CancelledPreparationRuntime: MadeiraRuntimeBridge {
    var pending = false
    var observedPending = false
    var stopRequests = 0

    func requestSteam() async throws { pending = true }

    func requestStop() async throws {
        stopRequests += 1
        pending = false
    }

    func observe() throws -> MadeiraProcessState {
        if pending { observedPending = true }
        return .init(wineRunning: false, serverRunning: false, launchPending: pending)
    }
}

final class ResearchLaunchCancellationTests: XCTestCase {
    @MainActor func testCancelledLaunchRetainsJournalAndRequiresRecovery() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data().write(to: root.appendingPathComponent(".gamebridge-research-fixture"))
        let names = ["xtajit64.dll", "xtajit.dll"]
        for name in names {
            try Data(name.utf8).write(to: root.appendingPathComponent(name))
        }
        let rollback = try ResearchFileRollback(root: root)
        _ = try rollback.prepare()
        let key = LocalEngineSelection.Key(engine: "fixture", revision: "1", profile: "stable")
        let journal = root.appendingPathComponent("session.json")
        let runtime = CancelledPreparationRuntime()
        let lifecycle = MadeiraProcessControl(baseline: key, runtime: runtime,
                                               timeout: .seconds(120), interval: .seconds(30))
        let control = ResearchRollbackProcessControl(baseline: key, rollback: rollback, lifecycle: lifecycle)
        let coordinator = LocalEngineLaunchCoordinator(baseline: key, control: control, journal: journal)
        let decision = LocalEngineSelection.Decision(selected: key, reason: .verifiedBaseline)
        let launchTask = Task { try await coordinator.launch(decision) }
        defer { launchTask.cancel() }
        let clock = ContinuousClock()
        guard try await waitForPendingObservation(runtime, clock: clock) else { return }
        let original = try Data(contentsOf: journal)
        let changed = Data("changed during research".utf8)
        let target = root.appendingPathComponent(names[0])
        try changed.write(to: target)
        try await runtime.requestStop()
        XCTAssertTrue(try runtime.observe().idle)
        let cancelledAt = clock.now
        launchTask.cancel()
        do {
            try await launchTask.value
            XCTFail("Cancelled launch returned success")
        } catch is CancellationError {}
        XCTAssertLessThan(cancelledAt.duration(to: clock.now), .seconds(5))
        XCTAssertEqual(try Data(contentsOf: journal), original)
        XCTAssertEqual(try Data(contentsOf: target), changed)
        try await assertCancelledSession(coordinator, decision: decision)
        let restarted = LocalEngineLaunchCoordinator(baseline: key, control: control, journal: journal)
        try await restarted.recover()
        XCTAssertFalse(FileManager.default.fileExists(atPath: journal.path))
        XCTAssertTrue(try rollback.verify())
        XCTAssertEqual(try Data(contentsOf: target), Data(names[0].utf8))
        XCTAssertEqual(runtime.stopRequests, 1)
    }

    @MainActor private func waitForPendingObservation(
        _ runtime: CancelledPreparationRuntime, clock: ContinuousClock
    ) async throws -> Bool {
        let deadline = clock.now.advanced(by: .seconds(5))
        while !runtime.observedPending, clock.now < deadline {
            try await clock.sleep(for: .milliseconds(10))
        }
        guard runtime.observedPending else {
            XCTFail("Launch did not enter the pending observation loop")
            return false
        }
        return true
    }

    @MainActor private func assertCancelledSession(
        _ coordinator: LocalEngineLaunchCoordinator, decision: LocalEngineSelection.Decision
    ) async throws {
        do {
            try await coordinator.finish()
            XCTFail("Cancelled session was running")
        } catch LocalEngineLaunchCoordinator.Failure.sessionNotRunning {}
        do {
            try await coordinator.launch(decision)
            XCTFail("Cancelled lease was released before recovery")
        } catch LocalEngineLaunchCoordinator.Failure.busy {}
    }
}
