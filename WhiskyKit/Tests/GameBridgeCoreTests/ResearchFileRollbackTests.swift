// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import CryptoKit
import XCTest
@testable import GameBridgeCore

/// Only process state is simulated; all backup and recovery operations use real files.
private actor ResearchFixtureLifecycle: LocalEngineProcessControl {
    func startBaseline(_ key: LocalEngineSelection.Key) async throws {
        throw CocoaError(.featureUnsupported)
    }
    func stop() async throws {}
    func isStopped() async throws -> Bool { true }
    func restoreBaseline(_ key: LocalEngineSelection.Key) async throws {
        throw CocoaError(.featureUnsupported)
    }
    func verifyBaseline(_ key: LocalEngineSelection.Key) async throws -> Bool {
        throw CocoaError(.featureUnsupported)
    }
}

final class ResearchFileRollbackTests: XCTestCase {
    private let names = ["xtajit64.dll", "xtajit.dll"]
    private let key = LocalEngineSelection.Key(engine: "fixture", revision: "1", profile: "stable")

    private func fixture() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        return root
    }

    private func seed(_ root: URL) throws -> [String: String] {
        try Data().write(to: root.appendingPathComponent(".gamebridge-research-fixture"))
        for name in names {
            try Data(name.utf8).write(to: root.appendingPathComponent(name))
        }
        return try ResearchFileRollback(root: root).prepare()
    }

    func testCoordinatorRestartRestoresRecordedHashes() async throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let expected = try seed(root)
        let journal = root.appendingPathComponent("session.json")
        let first = LocalEngineLaunchCoordinator(
            baseline: key,
            control: ResearchRollbackProcessControl(baseline: key, rollback: try ResearchFileRollback(root: root),
                                                    lifecycle: ResearchFixtureLifecycle()),
            journal: journal)
        let decision = LocalEngineSelection.Decision(selected: key, reason: .verifiedBaseline)
        do {
            try await first.launch(decision)
            XCTFail("Fixture launcher must not claim success")
        } catch is CocoaError {}
        XCTAssertTrue(FileManager.default.fileExists(atPath: journal.path))
        try Data("changed".utf8).write(to: root.appendingPathComponent(names[0]))
        try FileManager.default.removeItem(at: root.appendingPathComponent(names[1]))
        let restarted = LocalEngineLaunchCoordinator(
            baseline: key,
            control: ResearchRollbackProcessControl(baseline: key, rollback: try ResearchFileRollback(root: root),
                                                    lifecycle: ResearchFixtureLifecycle()),
            journal: journal)
        try await restarted.recover()
        for name in names {
            let bytes = try Data(contentsOf: root.appendingPathComponent(name))
            let hash = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
            XCTAssertEqual(hash, expected[name])
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: journal.path))
    }

    func testCorruptBackupRejectsRecoveryWithoutChangingTargets() async throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        _ = try seed(root)
        let journal = root.appendingPathComponent("session.json")
        try JSONEncoder().encode(key).write(to: journal)
        let changed = Data("changed".utf8)
        for name in names { try changed.write(to: root.appendingPathComponent(name)) }
        try Data("corrupt".utf8).write(to: root.appendingPathComponent(".rollback").appendingPathComponent(names[1]))
        let coordinator = LocalEngineLaunchCoordinator(
            baseline: key,
            control: ResearchRollbackProcessControl(baseline: key, rollback: try ResearchFileRollback(root: root),
                                                    lifecycle: ResearchFixtureLifecycle()),
            journal: journal)
        do {
            try await coordinator.recover()
            XCTFail("Corrupt backup accepted")
        } catch ResearchFileRollback.Failure.corruptBackup {}
        for name in names {
            XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent(name)), changed)
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: journal.path))
    }

    func testMissingAndLinkedMarkerRejected() throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        XCTAssertThrowsError(try ResearchFileRollback(root: root))
        let file = root.appendingPathComponent("ordinary")
        try Data().write(to: file)
        try FileManager.default.createSymbolicLink(
            at: root.appendingPathComponent(".gamebridge-research-fixture"), withDestinationURL: file)
        XCTAssertThrowsError(try ResearchFileRollback(root: root))
    }
}
