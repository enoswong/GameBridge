// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import XCTest
@testable import GameBridgeCore

final class ResearchRollbackPrepareStagingTests: XCTestCase {
    private let names = ["xtajit64.dll", "xtajit.dll"]

    private func seed(_ root: URL) throws -> ResearchFileRollback {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        try Data().write(to: root.appendingPathComponent(".gamebridge-research-fixture"))
        for name in names { try Data(name.utf8).write(to: root.appendingPathComponent(name)) }
        return try ResearchFileRollback(root: root)
    }

    private func stage(_ root: URL) -> URL {
        root.appendingPathComponent(".gamebridge-rollback-prepare-" + UUID().uuidString)
    }

    private func directory(_ url: URL) throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
    }

    private func stagedNames(_ root: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: root.path).filter {
            $0.hasPrefix(".gamebridge-rollback-prepare-")
        }
    }

    func testPreparePublishesCompleteBackupAndNeverOverwritesIt() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let rollback = try seed(root)
        let session = root.appendingPathComponent("session.json")
        try Data("session".utf8).write(to: session)
        let record = try rollback.prepare()
        let backup = root.appendingPathComponent(".rollback")
        let paths = names + names.map { ".rollback/" + $0 } + [".rollback/journal.json", "session.json"]
        let before = try paths.map { try Data(contentsOf: root.appendingPathComponent($0)) }
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: backup.path)),
                       Set(names + ["journal.json"]))
        XCTAssertTrue(try stagedNames(root).isEmpty)
        XCTAssertTrue(try rollback.verify())
        XCTAssertThrowsError(try rollback.prepare())
        XCTAssertEqual(try paths.map { try Data(contentsOf: root.appendingPathComponent($0)) }, before)
        XCTAssertEqual(try JSONDecoder().decode([String: String].self, from: before[4]), record)
    }

    func testExclusiveDirectoryRenamePreservesExistingBackup() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let rollback = try seed(root)
        _ = try rollback.prepare()
        let backup = root.appendingPathComponent(".rollback")
        let published = names + ["journal.json"]
        let before = try published.map { try Data(contentsOf: backup.appendingPathComponent($0)) }
        try rollback.withExclusiveLock {
            XCTAssertThrowsError(try ResearchRollbackPrepareStaging.publish(in: root) { stage in
                for (name, bytes) in zip(published, before) {
                    try bytes.write(to: stage.appendingPathComponent(name))
                }
            }) { error in
                XCTAssertEqual((error as NSError).domain, NSPOSIXErrorDomain)
            }
        }
        XCTAssertEqual(try published.map { try Data(contentsOf: backup.appendingPathComponent($0)) }, before)
        XCTAssertTrue(try stagedNames(root).isEmpty)
        XCTAssertTrue(try rollback.verify())
    }

    func testFailedWriterDoesNotPublishAndPrepareCanRetry() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let rollback = try seed(root)
        try rollback.withExclusiveLock {
            XCTAssertThrowsError(try ResearchRollbackPrepareStaging.publish(in: root) { stage in
                try Data("partial".utf8).write(to: stage.appendingPathComponent(names[0]))
                throw CocoaError(.fileWriteUnknown)
            })
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent(".rollback").path))
        XCTAssertTrue(try stagedNames(root).isEmpty)
        _ = try rollback.prepare()
        XCTAssertTrue(try rollback.verify())
    }

    func testOldStagesRemovedOnlyWhenEntireContentsAreSafe() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let rollback = try seed(root)
        let orphan = stage(root)
        let unknown = stage(root)
        let linked = stage(root)
        let hardLinked = stage(root)
        let outerLink = stage(root)
        for url in [orphan, unknown, linked, hardLinked] { try directory(url) }
        let bytes = Data("partial".utf8)
        try bytes.write(to: orphan.appendingPathComponent(names[0]))
        let temporary = ".gamebridge-rollback-write-" + UUID().uuidString + ".tmp"
        try bytes.write(to: orphan.appendingPathComponent(temporary))
        try bytes.write(to: unknown.appendingPathComponent(names[0]))
        try bytes.write(to: unknown.appendingPathComponent("unexpected"))
        let original = root.appendingPathComponent(names[0])
        try FileManager.default.createSymbolicLink(at: linked.appendingPathComponent(names[0]),
                                                   withDestinationURL: original)
        try FileManager.default.createSymbolicLink(at: outerLink, withDestinationURL: unknown)
        // Use a separate inode so the real source DLLs remain singly linked.
        let alias = root.appendingPathComponent("alias")
        try bytes.write(to: alias)
        try FileManager.default.linkItem(at: alias, to: hardLinked.appendingPathComponent(names[0]))
        _ = try rollback.prepare()
        XCTAssertFalse(FileManager.default.fileExists(atPath: orphan.path))
        XCTAssertEqual(Set(try stagedNames(root)), Set([unknown, linked, hardLinked, outerLink].map {
            $0.lastPathComponent
        }))
        XCTAssertEqual(try Data(contentsOf: unknown.appendingPathComponent(names[0])), bytes)
        XCTAssertEqual(try Data(contentsOf: unknown.appendingPathComponent("unexpected")), bytes)
        XCTAssertEqual(try Data(contentsOf: hardLinked.appendingPathComponent(names[0])), bytes)
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: outerLink.path), unknown.path)
        XCTAssertTrue(try rollback.verify())
    }
}
