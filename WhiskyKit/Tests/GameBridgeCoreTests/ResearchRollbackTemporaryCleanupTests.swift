// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import XCTest
@testable import GameBridgeCore

final class ResearchRollbackTemporaryCleanupTests: XCTestCase {
    private let names = ["xtajit64.dll", "xtajit.dll"]

    private func temporary(_ parent: URL, prefix: String = ".gamebridge-rollback-write-") -> URL {
        parent.appendingPathComponent(prefix + UUID().uuidString + ".tmp")
    }

    private func seed(_ root: URL) throws -> ResearchFileRollback {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        try Data().write(to: root.appendingPathComponent(".gamebridge-research-fixture"))
        for name in names { try Data(name.utf8).write(to: root.appendingPathComponent(name)) }
        return try ResearchFileRollback(root: root)
    }

    private func snapshot(_ root: URL) throws -> [Data] {
        try (names + names.map { ".rollback/" + $0 } + [".rollback/journal.json", "session.json"]).map {
            try Data(contentsOf: root.appendingPathComponent($0))
        }
    }

    private func checkPreservedEntries(_ parent: URL, rollback: ResearchFileRollback) throws {
        let bytes = Data("keep".utf8)
        let orphan = temporary(parent)
        let session = temporary(parent, prefix: ".gamebridge-session-")
        let malformed = parent.appendingPathComponent(".gamebridge-rollback-write-not-a-uuid.tmp")
        let directory = temporary(parent)
        let nested = temporary(directory)
        let original = parent.appendingPathComponent("original")
        let link = temporary(parent)
        let dangling = temporary(parent)
        let hardLink = temporary(parent)
        let missing = parent.appendingPathComponent("missing")
        for url in [orphan, session, malformed, original] { try bytes.write(to: url) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        try bytes.write(to: nested)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: original)
        try FileManager.default.createSymbolicLink(at: dangling, withDestinationURL: missing)
        try FileManager.default.linkItem(at: original, to: hardLink)
        _ = try rollback.restore()
        XCTAssertFalse(FileManager.default.fileExists(atPath: orphan.path))
        for url in [session, malformed, original, nested, hardLink] {
            XCTAssertEqual(try Data(contentsOf: url), bytes)
        }
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: link.path), original.path)
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: dangling.path), missing.path)
        let attributes = try FileManager.default.attributesOfItem(atPath: directory.path)
        XCTAssertEqual(attributes[.type] as? FileAttributeType, .typeDirectory)
    }

    func testPrepareAndRestoreCleanOnlyRollbackWriteTemporaries() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let rollback = try seed(root)
        let orphan = temporary(root)
        try Data("{".utf8).write(to: orphan)
        _ = try rollback.prepare()
        XCTAssertFalse(FileManager.default.fileExists(atPath: orphan.path))
        let journal = root.appendingPathComponent("session.json")
        try Data("session".utf8).write(to: journal)
        let before = try snapshot(root)
        try checkPreservedEntries(root, rollback: rollback)
        try checkPreservedEntries(root.appendingPathComponent(".rollback"), rollback: rollback)
        XCTAssertEqual(try snapshot(root), before)
        XCTAssertTrue(try rollback.verify())
    }

    func testRestoreCleanupHasIndependentDirectoryBudgets() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let rollback = try seed(root)
        _ = try rollback.prepare()
        let parents = [root, root.appendingPathComponent(".rollback")]
        let entries = parents.map { parent in (0..<130).map { _ in temporary(parent) } }
        for entry in entries.flatMap({ $0 }) { try Data().write(to: entry) }
        _ = try rollback.restore()
        for group in entries {
            XCTAssertEqual(group.filter { FileManager.default.fileExists(atPath: $0.path) }.count, 2)
        }
        _ = try rollback.restore()
        XCTAssertFalse(entries.flatMap({ $0 }).contains { FileManager.default.fileExists(atPath: $0.path) })
    }

    func testLinkedBackupDirectoryIsNotScanned() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let rollback = try seed(root)
        let outside = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: outside) }
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: false)
        let orphan = temporary(outside)
        let bytes = Data("outside".utf8)
        try bytes.write(to: orphan)
        let backup = root.appendingPathComponent(".rollback")
        try FileManager.default.createSymbolicLink(at: backup, withDestinationURL: outside)
        XCTAssertThrowsError(try rollback.prepare())
        XCTAssertThrowsError(try rollback.restore())
        XCTAssertEqual(try Data(contentsOf: orphan), bytes)
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: backup.path), outside.path)
    }
}
