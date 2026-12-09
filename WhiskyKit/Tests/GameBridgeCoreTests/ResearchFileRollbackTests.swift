// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import CryptoKit
import XCTest
@testable import GameBridgeCore

/// Only process state is simulated; all backup and recovery operations use real files.
private actor ResearchFixtureLifecycle: LocalEngineProcessControl {
    private(set) var startRequests = 0

    func startBaseline(_ key: LocalEngineSelection.Key) async throws {
        startRequests += 1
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

private actor FinishFixtureLifecycle: LocalEngineProcessControl {
    private var running = false

    func startBaseline(_ key: LocalEngineSelection.Key) async throws { running = true }
    func observeNaturalExit() { running = false }
    func stop() async throws { throw CocoaError(.featureUnsupported) }
    func isStopped() async throws -> Bool { !running }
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

    func testCoordinatorRejectsUnverifiedRollbackAndExistingJournal() async throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        _ = try seed(root)
        let journal = root.appendingPathComponent("session.json")
        let rollback = try ResearchFileRollback(root: root)
        let lifecycle = ResearchFixtureLifecycle()
        let control = ResearchRollbackProcessControl(baseline: key, rollback: rollback, lifecycle: lifecycle)
        let decision = LocalEngineSelection.Decision(selected: key, reason: .verifiedBaseline)
        try Data("changed".utf8).write(to: root.appendingPathComponent(names[0]))
        let first = LocalEngineLaunchCoordinator(baseline: key, control: control, journal: journal)
        do {
            try await first.launch(decision)
            XCTFail("Unverified rollback accepted")
        } catch LocalEngineLaunchCoordinator.Failure.notRestored {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: journal.path))
        try rollback.restore()
        try JSONEncoder().encode(key).write(to: journal)
        let second = LocalEngineLaunchCoordinator(baseline: key, control: control, journal: journal)
        do {
            try await second.launch(decision)
            XCTFail("Existing journal accepted")
        } catch LocalEngineLaunchCoordinator.Failure.recoveryRequired {}
        let starts = await lifecycle.startRequests
        XCTAssertEqual(starts, 0)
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

    func testInvalidSessionJournalPreservedWithoutRestoringFiles() async throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        _ = try seed(root)
        let journal = root.appendingPathComponent("session.json")
        let target = root.appendingPathComponent("journal-target.json")
        try JSONEncoder().encode(key).write(to: target)
        try Data("changed".utf8).write(to: root.appendingPathComponent(names[0]))
        let before = try snapshot(root)
        let control = ResearchRollbackProcessControl(
            baseline: key, rollback: try ResearchFileRollback(root: root), lifecycle: ResearchFixtureLifecycle())
        for linked in [false, true] {
            if linked {
                try FileManager.default.createSymbolicLink(at: journal, withDestinationURL: target)
            } else {
                try Data("invalid json".utf8).write(to: journal)
            }
            let original = try Data(contentsOf: journal)
            let coordinator = LocalEngineLaunchCoordinator(baseline: key, control: control, journal: journal)
            do {
                try await coordinator.recover()
                XCTFail("Invalid session journal accepted")
            } catch LocalEngineLaunchCoordinator.Failure.invalidJournal {}
            XCTAssertEqual(try snapshot(root), before)
            XCTAssertEqual(try Data(contentsOf: journal), original)
            let attributes = try FileManager.default.attributesOfItem(atPath: journal.path)
            XCTAssertEqual(attributes[.type] as? FileAttributeType, linked ? .typeSymbolicLink : .typeRegular)
            try FileManager.default.removeItem(at: journal)
        }
    }

    func testFinishRetainedSessionDoesNotRestoreFiles() async throws {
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
        await lifecycle.observeNaturalExit()
        try await coordinator.finish()
        XCTAssertFalse(FileManager.default.fileExists(atPath: journal.path))
        XCTAssertEqual(try snapshot(root), before)
    }

    func testFinishWithoutLeasePreservesJournal() async throws {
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

    func testFinishRejectsReplacedJournal() async throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        _ = try seed(root)
        let journal = root.appendingPathComponent("session.json")
        let lifecycle = FinishFixtureLifecycle()
        let control = ResearchRollbackProcessControl(
            baseline: key, rollback: try ResearchFileRollback(root: root), lifecycle: lifecycle)
        let coordinator = LocalEngineLaunchCoordinator(baseline: key, control: control, journal: journal)
        try await coordinator.launch(.init(selected: key, reason: .verifiedBaseline))
        await lifecycle.observeNaturalExit()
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

    private func assertContention(_ rollback: ResearchFileRollback) {
        XCTAssertThrowsError(try rollback.restore()) { error in
            guard case ResearchFileRollback.Failure.concurrentWriter = error else {
                return XCTFail("Unexpected error: \(error)")
            }
        }
        XCTAssertThrowsError(try rollback.prepare()) { error in
            guard case ResearchFileRollback.Failure.concurrentWriter = error else {
                return XCTFail("Unexpected error: \(error)")
            }
        }
        XCTAssertThrowsError(try rollback.verify()) { error in
            guard case ResearchFileRollback.Failure.concurrentWriter = error else {
                return XCTFail("Unexpected error: \(error)")
            }
        }
    }

    func testSameProcessContentionAndRelease() throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let expected = try seed(root)
        let first = try ResearchFileRollback(root: root)
        let second = try ResearchFileRollback(root: root.appendingPathComponent("."))
        try Data("changed".utf8).write(to: root.appendingPathComponent(names[0]))
        let before = try snapshot(root)
        try first.withExclusiveLock {
            assertContention(second)
            XCTAssertEqual(try snapshot(root), before)
        }
        XCTAssertEqual(try second.restore(), expected)
        XCTAssertTrue(try second.verify())
    }

    func testLockReleasedAfterThrow() throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let expected = try seed(root)
        let first = try ResearchFileRollback(root: root)
        XCTAssertThrowsError(try first.withExclusiveLock {
            throw ResearchFileRollback.Failure.corruptBackup
        })
        XCTAssertEqual(try ResearchFileRollback(root: root).restore(), expected)
    }

    #if os(macOS)
    func testCrossProcessContentionAndRelease() throws {
        guard FileManager.default.isExecutableFile(atPath: "/usr/bin/python3") else {
            throw XCTSkip("Cross-process flock helper /usr/bin/python3 unavailable")
        }
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let expected = try seed(root)
        try Data("changed".utf8).write(to: root.appendingPathComponent(names[0]))
        let before = try snapshot(root)
        let lock = root.appendingPathComponent(".gamebridge-rollback.lock")
        let ready = root.appendingPathComponent("child-ready")
        let child = Process()
        let input = Pipe()
        child.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        child.arguments = ["-c", """
            import fcntl, pathlib, sys
            with open(sys.argv[1], 'r+b') as lock:
                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
                pathlib.Path(sys.argv[2]).touch()
                sys.stdin.read(1)
            """, lock.path, ready.path]
        child.standardInput = input
        try child.run()
        defer {
            try? input.fileHandleForWriting.close()
            child.waitUntilExit()
        }
        let deadline = Date().addingTimeInterval(10)
        while !FileManager.default.fileExists(atPath: ready.path), child.isRunning, Date() < deadline {
            Thread.sleep(forTimeInterval: 0.01)
        }
        guard FileManager.default.fileExists(atPath: ready.path) else {
            XCTFail("Child did not acquire flock")
            return
        }
        let rollback = try ResearchFileRollback(root: root)
        assertContention(rollback)
        XCTAssertEqual(try snapshot(root), before)
        try input.fileHandleForWriting.close()
        child.waitUntilExit()
        XCTAssertEqual(child.terminationStatus, 0)
        XCTAssertEqual(try rollback.restore(), expected)
        XCTAssertTrue(try rollback.verify())
    }
    #endif

    func testLinkedLockRejectedWithoutChangingFiles() throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        _ = try seed(root)
        let before = try snapshot(root)
        let lock = root.appendingPathComponent(".gamebridge-rollback.lock")
        try FileManager.default.removeItem(at: lock)
        try FileManager.default.createSymbolicLink(at: lock, withDestinationURL: root.appendingPathComponent(names[0]))
        XCTAssertThrowsError(try ResearchFileRollback(root: root).restore()) { error in
            guard case ResearchFileRollback.Failure.unsafePath = error else {
                return XCTFail("Unexpected error: \(error)")
            }
        }
        XCTAssertEqual(try snapshot(root), before)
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
