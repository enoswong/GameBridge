// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import XCTest
@testable import GameBridgeCore

final class ResearchRollbackPermissionsTests: XCTestCase {
    private let names = ["xtajit64.dll", "xtajit.dll"]

    private func seed(_ root: URL) throws -> ResearchFileRollback {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        try Data().write(to: root.appendingPathComponent(".gamebridge-research-fixture"))
        for name in names {
            let file = root.appendingPathComponent(name)
            try Data(name.utf8).write(to: file)
            try setMode(0o644, at: file)
        }
        return try ResearchFileRollback(root: root)
    }

    private func setMode(_ mode: Int, at url: URL) throws {
        try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
    }

    private func mode(_ url: URL) throws -> Int {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        return try XCTUnwrap(attributes[.posixPermissions] as? NSNumber).intValue & 0o7777
    }

    func testBackupAndRestorePreserveSourcePermissions() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let rollback = try seed(root)
        let expected = try rollback.prepare()
        let backup = root.appendingPathComponent(".rollback")
        let journal = backup.appendingPathComponent("journal.json")
        let journalMode = try mode(journal)
        XCTAssertEqual(journalMode & 0o077, 0)
        XCTAssertEqual(journalMode & 0o700, journalMode & 0o600)
        for name in names {
            let source = backup.appendingPathComponent(name)
            XCTAssertEqual(try mode(source), 0o644)
            try setMode(0o755, at: source)
            let target = root.appendingPathComponent(name)
            try Data("changed".utf8).write(to: target)
            try setMode(0o600, at: target)
        }
        XCTAssertEqual(try rollback.restore(), expected)
        XCTAssertTrue(try rollback.verify())
        for name in names {
            let target = root.appendingPathComponent(name)
            XCTAssertEqual(try mode(target), 0o755)
            XCTAssertEqual(try Data(contentsOf: target), Data(name.utf8))
        }
        XCTAssertEqual(try mode(journal), journalMode)
    }

    func testPrepareRejectsLinkedSourcesBeforePublishing() throws {
        for symbolic in [true, false] {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: root) }
            let rollback = try seed(root)
            let source = root.appendingPathComponent(names[1])
            let alias = root.appendingPathComponent("alias")
            try FileManager.default.moveItem(at: source, to: alias)
            if symbolic {
                try FileManager.default.createSymbolicLink(at: source, withDestinationURL: alias)
            } else {
                try FileManager.default.linkItem(at: alias, to: source)
            }
            XCTAssertThrowsError(try rollback.prepare()) { error in
                guard case ResearchFileRollback.Failure.unsafePath = error else {
                    return XCTFail("Unexpected error: \(error)")
                }
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent(".rollback").path))
            XCTAssertEqual(try Data(contentsOf: alias), Data(names[1].utf8))
        }
    }

    func testRestoreRejectsLinkedBackupBeforeReplacingEitherDLL() throws {
        for symbolic in [true, false] {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: root) }
            let rollback = try seed(root)
            _ = try rollback.prepare()
            let source = root.appendingPathComponent(".rollback/" + names[1])
            let alias = root.appendingPathComponent("alias")
            try FileManager.default.moveItem(at: source, to: alias)
            if symbolic {
                try FileManager.default.createSymbolicLink(at: source, withDestinationURL: alias)
            } else {
                try FileManager.default.linkItem(at: alias, to: source)
            }
            let changed = Data("changed".utf8)
            for name in names { try changed.write(to: root.appendingPathComponent(name)) }
            XCTAssertThrowsError(try rollback.restore()) { error in
                guard case ResearchFileRollback.Failure.unsafePath = error else {
                    return XCTFail("Unexpected error: \(error)")
                }
            }
            for name in names {
                XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent(name)), changed)
            }
        }
    }
}
