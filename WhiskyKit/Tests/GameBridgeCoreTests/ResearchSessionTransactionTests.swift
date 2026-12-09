// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import CryptoKit
import XCTest
@testable import GameBridgeCore

@MainActor private final class TransactionLifecycle: LocalEngineProcessControl, ResearchIdleObservation {
    var running = false
    var starts = 0
    func startBaseline(_ key: LocalEngineSelection.Key) async throws {
        starts += 1
        running = true
    }
    func stop() async throws { running = false }
    func isStopped() async throws -> Bool { !running }
    func researchIsStopped() throws -> Bool { !running }
    func restoreBaseline(_ key: LocalEngineSelection.Key) async throws { throw CocoaError(.featureUnsupported) }
    func verifyBaseline(_ key: LocalEngineSelection.Key) async throws -> Bool { false }
}

final class ResearchSessionTransactionTests: XCTestCase {
    private let key = LocalEngineSelection.Key(engine: "fixture", revision: "1", profile: "stable")
    private let names = ["xtajit64.dll", "xtajit.dll"]

    private func fixture() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        try Data().write(to: root.appendingPathComponent(".gamebridge-research-fixture"))
        for name in names { try Data(name.utf8).write(to: root.appendingPathComponent(name)) }
        _ = try ResearchFileRollback(root: root).prepare()
        return root
    }

    private func snapshot(_ root: URL) throws -> [String] {
        try (names + names.map { ".rollback/" + $0 } + [".rollback/journal.json"]).map {
            SHA256.hash(data: try Data(contentsOf: root.appendingPathComponent($0))).description
        }
    }

    @MainActor func testDanglingJournalRefused() async throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let journal = root.appendingPathComponent("session.json")
        let target = root.appendingPathComponent("missing")
        try FileManager.default.createSymbolicLink(at: journal, withDestinationURL: target)
        let lifecycle = TransactionLifecycle()
        let control = ResearchRollbackProcessControl(
            baseline: key, rollback: try ResearchFileRollback(root: root), lifecycle: lifecycle)
        let coordinator = LocalEngineLaunchCoordinator(baseline: key, control: control, journal: journal)
        let before = try snapshot(root)
        do {
            try await coordinator.launch(.init(selected: key, reason: .verifiedBaseline))
            XCTFail("Dangling journal accepted")
        } catch LocalEngineLaunchCoordinator.Failure.invalidJournal {}
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: journal.path), target.path)
        XCTAssertEqual(lifecycle.starts, 0)
        XCTAssertEqual(try snapshot(root), before)
    }

    private func temporaryJournals(_ root: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: root.path).filter {
            $0.hasPrefix(".gamebridge-session-") && $0.hasSuffix(".tmp")
        }
    }

    @MainActor func testLaunchPublishesCompleteJournal() async throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let journal = root.appendingPathComponent("session.json")
        let lifecycle = TransactionLifecycle()
        let control = ResearchRollbackProcessControl(
            baseline: key, rollback: try ResearchFileRollback(root: root), lifecycle: lifecycle)
        let coordinator = LocalEngineLaunchCoordinator(baseline: key, control: control, journal: journal)
        let orphan = root.appendingPathComponent(".gamebridge-session-" + UUID().uuidString + ".tmp")
        try Data("{".utf8).write(to: orphan)
        try await coordinator.launch(.init(selected: key, reason: .verifiedBaseline))
        XCTAssertEqual(try JSONDecoder().decode(LocalEngineSelection.Key.self, from: Data(contentsOf: journal)), key)
        let attributes = try FileManager.default.attributesOfItem(atPath: journal.path)
        XCTAssertEqual(attributes[.type] as? FileAttributeType, .typeRegular)
        XCTAssertEqual((attributes[.referenceCount] as? NSNumber)?.intValue, 1)
        XCTAssertTrue(try temporaryJournals(root).isEmpty)
        XCTAssertEqual(lifecycle.starts, 1)
    }

    func testExclusivePublicationPreservesDanglingLink() throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let journal = root.appendingPathComponent("session.json")
        let target = root.appendingPathComponent("missing")
        let rollback = try ResearchFileRollback(root: root)
        // Exercise the actual exclusive rename, not just launch's initial lstat guard.
        try FileManager.default.createSymbolicLink(at: journal, withDestinationURL: target)
        XCTAssertThrowsError(try rollback.withExclusiveLock {
            try LocalEngineLaunchCoordinator.publishJournalLocked(key, at: journal)
        }) { error in
            guard case LocalEngineLaunchCoordinator.Failure.recoveryRequired = error else {
                return XCTFail("Unexpected error: \(error)")
            }
        }
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: journal.path), target.path)
        XCTAssertTrue(try temporaryJournals(root).isEmpty)
    }

    func testPartialTemporaryWriteFailureLeavesNoJournal() throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let journal = root.appendingPathComponent("session.json")
        let rollback = try ResearchFileRollback(root: root)
        let orphan = root.appendingPathComponent(".gamebridge-session-orphan.tmp")
        let original = Data("previous interrupted write".utf8)
        try original.write(to: orphan)
        XCTAssertThrowsError(try rollback.withExclusiveLock {
            try LocalEngineLaunchCoordinator.publishJournalLocked(key, at: journal) { handle, _ in
                try handle.write(contentsOf: Data("{".utf8))
                throw CocoaError(.fileWriteUnknown)
            }
        }) { error in
            XCTAssertEqual((error as NSError).code, CocoaError.fileWriteUnknown.rawValue)
        }
        XCTAssertNil(try LocalEngineLaunchCoordinator.recordedBaseline(at: journal))
        XCTAssertEqual(try temporaryJournals(root), [orphan.lastPathComponent])
        XCTAssertEqual(try Data(contentsOf: orphan), original)
    }

    #if os(macOS)
    @MainActor private func holdLock(_ root: URL) throws -> (Process, Pipe) {
        guard FileManager.default.isExecutableFile(atPath: "/usr/bin/python3") else {
            throw XCTSkip("Cross-process flock helper unavailable")
        }
        let child = Process()
        let input = Pipe()
        let ready = root.appendingPathComponent("child-ready")
        child.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        child.arguments = ["-c", """
            import fcntl, pathlib, sys
            with open(sys.argv[1], 'r+b') as lock:
                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
                pathlib.Path(sys.argv[2]).touch()
                sys.stdin.read(1)
            """, root.appendingPathComponent(".gamebridge-rollback.lock").path, ready.path]
        child.standardInput = input
        try child.run()
        let deadline = Date().addingTimeInterval(10)
        while !FileManager.default.fileExists(atPath: ready.path), child.isRunning, Date() < deadline {
            Thread.sleep(forTimeInterval: 0.01)
        }
        guard FileManager.default.fileExists(atPath: ready.path) else {
            try? input.fileHandleForWriting.close()
            child.waitUntilExit()
            throw CocoaError(.fileReadUnknown)
        }
        return (child, input)
    }

    @MainActor func testCrossProcessJournalTransactionsAndRecovery() async throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let journal = root.appendingPathComponent("session.json")
        let lifecycle = TransactionLifecycle()
        let rollback = try ResearchFileRollback(root: root)
        let control = ResearchRollbackProcessControl(baseline: key, rollback: rollback, lifecycle: lifecycle)
        let coordinator = LocalEngineLaunchCoordinator(baseline: key, control: control, journal: journal)
        let decision = LocalEngineSelection.Decision(selected: key, reason: .verifiedBaseline)
        let initial = try snapshot(root)
        do {
            let (child, input) = try holdLock(root)
            defer {
                try? input.fileHandleForWriting.close()
                child.waitUntilExit()
            }
            do {
                try await coordinator.launch(decision)
                XCTFail("Launch acquired held lock")
            } catch ResearchFileRollback.Failure.concurrentWriter {}
            XCTAssertFalse(FileManager.default.fileExists(atPath: journal.path))
            XCTAssertEqual(lifecycle.starts, 0)
            XCTAssertEqual(try snapshot(root), initial)
        }
        try await coordinator.launch(decision)
        lifecycle.running = false
        try Data("changed".utf8).write(to: root.appendingPathComponent(names[0]))
        let changed = try snapshot(root)
        let record = try Data(contentsOf: journal)
        try FileManager.default.removeItem(at: root.appendingPathComponent("child-ready"))
        do {
            let (child, input) = try holdLock(root)
            defer {
                try? input.fileHandleForWriting.close()
                child.waitUntilExit()
            }
            do {
                try await coordinator.finish()
                XCTFail("Finish acquired held lock")
            } catch ResearchFileRollback.Failure.concurrentWriter {}
            do {
                try await coordinator.recover()
                XCTFail("Recovery acquired held lock")
            } catch ResearchFileRollback.Failure.concurrentWriter {}
            XCTAssertEqual(try Data(contentsOf: journal), record)
            XCTAssertEqual(try snapshot(root), changed)
        }
        try await coordinator.recover()
        XCTAssertFalse(FileManager.default.fileExists(atPath: journal.path))
        XCTAssertEqual(try snapshot(root), initial)
    }
    #endif
}
