// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import XCTest
@testable import WhiskyKit

final class SteamLaunchResultTests: XCTestCase {
    func testOnlyNewRegularAssertAndCrashDumpNamesCount() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let path = "Steam/Steam.exe"
        let dumps = root.appending(path: "Steam/dumps")
        try FileManager.default.createDirectory(at: dumps, withIntermediateDirectories: true)
        let old = dumps.appending(path: "assert_old.dmp")
        try Data("old".utf8).write(to: old)
        let before = SteamDumpSnapshot.capture(prefix: root, steamRelativePath: path)
        for name in ["assert_new.dmp", "crash_new.dmp", "unrelated.dmp", "crash_note.txt"] {
            try Data("fixture".utf8).write(to: dumps.appending(path: name))
        }
        try FileManager.default.createSymbolicLink(at: dumps.appending(path: "crash_link.dmp"), withDestinationURL: old)
        try FileManager.default.createDirectory(at: dumps.appending(path: "crash_dir.dmp"),
                                                withIntermediateDirectories: false)
        try Data("changed old".utf8).write(to: old)
        let after = SteamDumpSnapshot.capture(prefix: root, steamRelativePath: path)
        let result = before.result(sessionID: UUID(), exitStatus: 42, endedAt: Date(), after: after)
        XCTAssertTrue(result.dumpScanComplete)
        XCTAssertEqual(result.newDumpNames, ["assert_new.dmp", "crash_new.dmp"])
        XCTAssertEqual(result.exitStatus, 42)
        XCTAssertEqual(try Data(contentsOf: old), Data("changed old".utf8))
    }

    func testMissingDirectoryAndUnavailableBaselineAreDistinct() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let path = "Steam/Steam.exe"
        let dumps = root.appending(path: "Steam/dumps")
        try FileManager.default.createDirectory(
            at: dumps.deletingLastPathComponent(), withIntermediateDirectories: true)
        let before = SteamDumpSnapshot.capture(prefix: root, steamRelativePath: path)
        XCTAssertEqual(before.names, [])
        try FileManager.default.createDirectory(at: dumps, withIntermediateDirectories: false)
        try Data().write(to: dumps.appending(path: "crash_new.dmp"))
        let after = SteamDumpSnapshot.capture(prefix: root, steamRelativePath: path)
        let result = before.result(sessionID: UUID(), exitStatus: 42, endedAt: Date(), after: after)
        XCTAssertEqual(result.newDumpNames, ["crash_new.dmp"])
        let unknown = SteamDumpSnapshot(names: nil).result(
            sessionID: UUID(), exitStatus: 42, endedAt: Date(), after: after)
        XCTAssertFalse(unknown.dumpScanComplete)
        XCTAssertTrue(unknown.newDumpNames.isEmpty)
    }

    func testNonzeroResultPersistsAcrossCoordinatorReopen() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let coordinator = try EnvironmentCoordinator(root: root)
        let record = try await coordinator.create(
            name: "Steam failure", manifest: RuntimeFixture.manifest(), backend: .dxmt, synchronization: "none")
        let lease = try await coordinator.lease(id: record.id)
        defer { withExtendedLifetime(lease) {} }
        try await coordinator.markStatus(.running, lease: lease)
        let result = SteamLaunchResult(sessionID: UUID(), exitStatus: 42, endedAt: Date(),
                                       newDumpNames: ["crash_steam.exe.dmp"], dumpScanComplete: true)
        try await coordinator.recordSteamLaunch(result, lease: lease)
        try await coordinator.markStatus(.needsAttention, lease: lease)
        let reopened = try EnvironmentCoordinator(root: root)
        let persisted = try await reopened.lastSteamLaunch(id: record.id)
        XCTAssertEqual(persisted, result)
        let environment = try await reopened.environment(id: record.id)
        XCTAssertEqual(environment.status, .needsAttention)
    }
}
