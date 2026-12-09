// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import XCTest
@testable import GameBridgeCore

final class ResearchSessionTemporaryCleanupTests: XCTestCase {
    private func temporary(_ root: URL) -> URL {
        root.appendingPathComponent(".gamebridge-session-" + UUID().uuidString + ".tmp")
    }

    private func fixture(_ root: URL) throws -> ResearchFileRollback {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        try Data().write(to: root.appendingPathComponent(".gamebridge-research-fixture"))
        return try ResearchFileRollback(root: root)
    }

    func testCleanupPreservesJournalAndNonEligibleEntries() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let rollback = try fixture(root)
        let old = temporary(root)
        let journal = root.appendingPathComponent("session.json")
        let unrelated = root.appendingPathComponent(".gamebridge-session-not-a-uuid.tmp")
        let directory = temporary(root)
        let nested = temporary(directory)
        let link = temporary(root)
        let dangling = temporary(root)
        let hardLink = temporary(root)
        let original = root.appendingPathComponent("xtajit64.dll")
        let bytes = Data("preserve me".utf8)
        for url in [old, journal, unrelated, original] { try bytes.write(to: url) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        try bytes.write(to: nested)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: original)
        let missing = root.appendingPathComponent("missing")
        try FileManager.default.createSymbolicLink(at: dangling, withDestinationURL: missing)
        try FileManager.default.linkItem(at: original, to: hardLink)
        try rollback.withExclusiveLock {
            try rollback.cleanSessionTemporariesLocked()
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: old.path))
        for url in [journal, unrelated, original, nested, hardLink] {
            XCTAssertEqual(try Data(contentsOf: url), bytes)
        }
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: link.path), original.path)
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: dangling.path), missing.path)
        let attributes = try FileManager.default.attributesOfItem(atPath: directory.path)
        XCTAssertEqual(attributes[.type] as? FileAttributeType, .typeDirectory)
        let lock = root.appendingPathComponent(".gamebridge-rollback.lock")
        XCTAssertTrue(FileManager.default.fileExists(atPath: lock.path))
    }

    func testCleanupBoundedAndNeverInterpretsTemporaryAsJournal() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let rollback = try fixture(root)
        let journal = root.appendingPathComponent("session.json")
        let key = LocalEngineSelection.Key(engine: "old", revision: "1", profile: "stable")
        let bytes = try JSONEncoder().encode(key)
        let entries = (0..<130).map { _ in temporary(root) }
        for entry in entries { try bytes.write(to: entry) }
        XCTAssertNil(try LocalEngineLaunchCoordinator.recordedBaseline(at: journal))
        try rollback.withExclusiveLock {
            try rollback.cleanSessionTemporariesLocked()
        }
        let remaining = entries.filter { FileManager.default.fileExists(atPath: $0.path) }
        XCTAssertEqual(remaining.count, 2)
        XCTAssertNil(try LocalEngineLaunchCoordinator.recordedBaseline(at: journal))
        try rollback.withExclusiveLock {
            try rollback.cleanSessionTemporariesLocked()
        }
        XCTAssertFalse(entries.contains { FileManager.default.fileExists(atPath: $0.path) })
        XCTAssertNil(try LocalEngineLaunchCoordinator.recordedBaseline(at: journal))
    }
}
