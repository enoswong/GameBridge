// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import CryptoKit
import XCTest
@testable import GameBridgeCore

@MainActor private final class FinishFixtureLifecycle: LocalEngineProcessControl, ResearchIdleObservation {
    private var running = false

    func startBaseline(_ key: LocalEngineSelection.Key) async throws { running = true }
    func observeNaturalExit() { running = false }
    func stop() async throws { throw CocoaError(.featureUnsupported) }
    func isStopped() async throws -> Bool { !running }
    func researchIsStopped() throws -> Bool { !running }
    func restoreBaseline(_ key: LocalEngineSelection.Key) async throws {
        throw CocoaError(.featureUnsupported)
    }
    func verifyBaseline(_ key: LocalEngineSelection.Key) async throws -> Bool {
        throw CocoaError(.featureUnsupported)
    }
}

final class ResearchSessionFinishTests: XCTestCase {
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

    @MainActor func testFinishRetainedSessionDoesNotRestoreFiles() async throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        _ = try seed(root)
        let journal = root.appendingPathComponent("session.json")
        let lifecycle = FinishFixtureLifecycle()
        let control = ResearchRollbackProcessControl(
            baseline: key, rollback: try ResearchFileRollback(root: root), lifecycle: lifecycle)
        let coordinator = LocalEngineLaunchCoordinator(baseline: key, control: control, journal: journal)
        try await coordinator.launch(.init(selected: key, reason: .verifiedBaseline))
        try Data("changed".utf8).write(to: root.appendingPathComponent(names[0]))
        let before = try snapshot(root)
        do {
            try await coordinator.finish()
            XCTFail("Running session finished")
        } catch LocalEngineLaunchCoordinator.Failure.notRestored {}
        XCTAssertTrue(FileManager.default.fileExists(atPath: journal.path))
        lifecycle.observeNaturalExit()
        try await coordinator.finish()
        XCTAssertFalse(FileManager.default.fileExists(atPath: journal.path))
        XCTAssertEqual(try snapshot(root), before)
    }

    @MainActor func testFinishWithoutLeasePreservesJournal() async throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        _ = try seed(root)
        let journal = root.appendingPathComponent("session.json")
        let record = try JSONEncoder().encode(key)
        try record.write(to: journal)
        let before = try snapshot(root)
        let control = ResearchRollbackProcessControl(
            baseline: key, rollback: try ResearchFileRollback(root: root), lifecycle: FinishFixtureLifecycle())
        let coordinator = LocalEngineLaunchCoordinator(baseline: key, control: control, journal: journal)
        do {
            try await coordinator.finish()
            XCTFail("Reconstructed coordinator finished without a lease")
        } catch LocalEngineLaunchCoordinator.Failure.noActiveLease {}
        XCTAssertEqual(try Data(contentsOf: journal), record)
        XCTAssertEqual(try snapshot(root), before)
    }

    @MainActor func testFinishRejectsReplacedJournal() async throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        _ = try seed(root)
        let journal = root.appendingPathComponent("session.json")
        let lifecycle = FinishFixtureLifecycle()
        let control = ResearchRollbackProcessControl(
            baseline: key, rollback: try ResearchFileRollback(root: root), lifecycle: lifecycle)
        let coordinator = LocalEngineLaunchCoordinator(baseline: key, control: control, journal: journal)
        try await coordinator.launch(.init(selected: key, reason: .verifiedBaseline))
        lifecycle.observeNaturalExit()
        let before = try snapshot(root)
        let original = try Data(contentsOf: journal)
        let target = root.appendingPathComponent("other-session.json")
        try original.write(to: target)
        try FileManager.default.removeItem(at: journal)
        try FileManager.default.createSymbolicLink(at: journal, withDestinationURL: target)
        do {
            try await coordinator.finish()
            XCTFail("Linked journal accepted")
        } catch LocalEngineLaunchCoordinator.Failure.invalidJournal {}
        XCTAssertEqual(try Data(contentsOf: journal), original)
        let attributes = try FileManager.default.attributesOfItem(atPath: journal.path)
        XCTAssertEqual(attributes[.type] as? FileAttributeType, .typeSymbolicLink)
        try FileManager.default.removeItem(at: journal)
        let invalid = Data("invalid".utf8)
        try invalid.write(to: journal)
        do {
            try await coordinator.finish()
            XCTFail("Malformed journal accepted")
        } catch LocalEngineLaunchCoordinator.Failure.invalidJournal {}
        XCTAssertEqual(try Data(contentsOf: journal), invalid)
        try original.write(to: journal, options: .atomic)
        do {
            try await coordinator.finish()
            XCTFail("Replacement journal with identical contents accepted")
        } catch LocalEngineLaunchCoordinator.Failure.invalidJournal {}
        XCTAssertEqual(try Data(contentsOf: journal), original)
        XCTAssertEqual(try snapshot(root), before)
    }

    private func snapshot(_ root: URL) throws -> [String: String] {
        var result: [String: String] = [:]
        for path in names + names.map({ ".rollback/" + $0 }) + [".rollback/journal.json"] {
            let data = try Data(contentsOf: root.appendingPathComponent(path))
            result[path] = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        }
        return result
    }
}
