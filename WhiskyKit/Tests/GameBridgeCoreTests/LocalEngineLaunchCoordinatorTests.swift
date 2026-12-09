// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import XCTest
@testable import GameBridgeCore

@MainActor private final class FixtureControl: LocalEngineProcessControl, ResearchIdleObservation {
    var stopped = true
    var restored = true
    var failStart = false

    func injectFailure() { failStart = true }
    func startBaseline(_ key: LocalEngineSelection.Key) async throws {
        stopped = false
        restored = false
        if failStart { throw CocoaError(.fileWriteUnknown) }
    }
    func stop() async throws { stopped = true }
    func isStopped() async throws -> Bool { stopped }
    func researchIsStopped() throws -> Bool { stopped }
    func restoreBaseline(_ key: LocalEngineSelection.Key) async throws { restored = true }
    func verifyBaseline(_ key: LocalEngineSelection.Key) async throws -> Bool { restored }
}

final class LocalEngineLaunchCoordinatorTests: XCTestCase {
    @MainActor func testInterruptedLaunchRequiresRecoveryAfterRestart() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let journal = root.appendingPathComponent("session.json")
        let key = LocalEngineSelection.Key(engine: "test", revision: "1", profile: "stable")
        let lifecycle = FixtureControl()
        lifecycle.injectFailure()
        try Data().write(to: root.appendingPathComponent(".gamebridge-research-fixture"))
        for name in ["xtajit64.dll", "xtajit.dll"] {
            try Data(name.utf8).write(to: root.appendingPathComponent(name))
        }
        let rollback = try ResearchFileRollback(root: root)
        _ = try rollback.prepare()
        let control = ResearchRollbackProcessControl(baseline: key, rollback: rollback, lifecycle: lifecycle)
        let first = LocalEngineLaunchCoordinator(baseline: key, control: control, journal: journal)
        let decision = LocalEngineSelection.Decision(selected: key, reason: .verifiedBaseline)
        do {
            try await first.launch(decision)
            XCTFail("Injected failure ignored")
        } catch is CocoaError {}
        XCTAssertTrue(FileManager.default.fileExists(atPath: journal.path))
        let restarted = LocalEngineLaunchCoordinator(baseline: key, control: control, journal: journal)
        do {
            try await restarted.launch(decision)
            XCTFail("Interrupted launch accepted")
        } catch LocalEngineLaunchCoordinator.Failure.recoveryRequired {}
        try await restarted.recover()
        XCTAssertFalse(FileManager.default.fileExists(atPath: journal.path))
        let stopped = try await control.isStopped()
        let restored = try rollback.verify()
        XCTAssertTrue(stopped)
        XCTAssertTrue(restored)
    }
}
