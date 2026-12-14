// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import XCTest
@testable import WhiskyKit

final class SteamLaunchCompletionTests: XCTestCase {
    private func fixture(_ root: URL) async throws -> (EnvironmentCoordinator, EnvironmentLease) {
        let coordinator = try EnvironmentCoordinator(root: root)
        let environment = try await coordinator.create(
            name: "Steam failure", manifest: RuntimeFixture.manifest(), backend: .dxmt, synchronization: "none")
        let lease = try await coordinator.lease(id: environment.id)
        try await coordinator.markStatus(.running, lease: lease)
        return (coordinator, lease)
    }

    func testTerminatedThenIdleFailurePersistsRealResultAndRethrows() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let (coordinator, lease) = try await fixture(root)
        defer { withExtendedLifetime(lease) {} }
        let environment = lease.environment
        let path = "Steam/Steam.exe"
        let dumps = environment.prefix.appending(path: "Steam/dumps")
        try FileManager.default.createDirectory(at: dumps, withIntermediateDirectories: true)
        try Data().write(to: dumps.appending(path: "assert_old.dmp"))
        let before = SteamDumpSnapshot.capture(prefix: environment.prefix, steamRelativePath: path)
        let windows = SteamWindowSummaryStore()
        let sessionID = UUID()
        let endedAt = Date(timeIntervalSince1970: 12345)
        var summary = SteamWindowSummary()
        summary.record(.notVisible)
        summary.record(.visible)
        let expected = summary
        let original = RuntimeError.io("idle wait failed")
        do {
            try await SteamLaunchCompletion.run(
                context: .init(sessionID: sessionID, environment: environment, steamPath: path,
                               before: before, windows: windows),
                recordResult: { try await coordinator.recordSteamLaunch($0, lease: lease) }, log: { _ in },
                operation: {
                    await windows.saveTermination(status: 42, summary: expected, endedAt: endedAt)
                    try Data().write(to: dumps.appending(path: "crash_new.dmp"))
                    throw original
                }
            )
            XCTFail("Idle failure was swallowed")
        } catch { XCTAssertEqual(error as? RuntimeError, original) }
        let reopened = try EnvironmentCoordinator(root: root)
        let stored = try await reopened.lastSteamLaunch(id: environment.id)
        XCTAssertEqual(stored?.sessionID, sessionID)
        XCTAssertEqual(stored?.exitStatus, 42)
        XCTAssertEqual(stored?.endedAt, endedAt)
        XCTAssertEqual(stored?.windowObservation, expected)
        XCTAssertEqual(stored?.newDumpNames, ["crash_new.dmp"])
        let current = try await reopened.environment(id: environment.id)
        XCTAssertEqual(current.status, .running)
    }

    func testNoTerminationDoesNotOverwritePriorRecord() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let (coordinator, lease) = try await fixture(root)
        defer { withExtendedLifetime(lease) {} }
        let environment = lease.environment
        let old = SteamLaunchResult(sessionID: UUID(), exitStatus: 7, endedAt: Date(),
                                    newDumpNames: [], dumpScanComplete: true)
        let original = RuntimeError.io("client never terminated")
        for previous in [nil, old] {
            if let previous { try await coordinator.recordSteamLaunch(previous, lease: lease) }
            do {
                try await SteamLaunchCompletion.run(
                    context: .init(sessionID: UUID(), environment: environment, steamPath: "Steam/Steam.exe",
                                   before: SteamDumpSnapshot(names: []), windows: SteamWindowSummaryStore()),
                    recordResult: { try await coordinator.recordSteamLaunch($0, lease: lease) }, log: { _ in },
                    operation: { throw original }
                )
                XCTFail("Session failure was swallowed")
            } catch { XCTAssertEqual(error as? RuntimeError, original) }
            let stored = try await coordinator.lastSteamLaunch(id: environment.id)
            XCTAssertEqual(stored, previous)
        }
    }

    func testSaveFailureDoesNotReplaceIdleError() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let (_, lease) = try await fixture(root)
        defer { withExtendedLifetime(lease) {} }
        let windows = SteamWindowSummaryStore()
        let original = RuntimeError.io("idle wait failed")
        do {
            try await SteamLaunchCompletion.run(
                context: .init(sessionID: UUID(), environment: lease.environment, steamPath: "Steam/Steam.exe",
                               before: SteamDumpSnapshot(names: []), windows: windows),
                recordResult: { _ in throw RuntimeError.io("diagnostic write failed") }, log: { _ in },
                operation: {
                    await windows.saveTermination(status: 42, summary: SteamWindowSummary())
                    throw original
                }
            )
            XCTFail("Idle failure was swallowed")
        } catch { XCTAssertEqual(error as? RuntimeError, original) }
    }
}
