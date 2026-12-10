// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import XCTest
@testable import GameBridgeCore

final class ResearchLockIdentityTests: XCTestCase {
    private let names = ["xtajit64.dll", "xtajit.dll"]

    private func seed(_ root: URL) throws -> ResearchFileRollback {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        try Data().write(to: root.appendingPathComponent(".gamebridge-research-fixture"))
        for name in names { try Data(name.utf8).write(to: root.appendingPathComponent(name)) }
        let rollback = try ResearchFileRollback(root: root)
        _ = try rollback.prepare()
        try Data("changed".utf8).write(to: root.appendingPathComponent(names[0]))
        return rollback
    }

    private func snapshot(_ root: URL) throws -> [Data] {
        try (names + names.map { ".rollback/" + $0 } + [".rollback/journal.json"]).map {
            try Data(contentsOf: root.appendingPathComponent($0))
        }
    }

    func testUnsafeLockLinksPreserveFiles() throws {
        for symbolic in [true, false] {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: root) }
            let rollback = try seed(root)
            let before = try snapshot(root)
            let lock = root.appendingPathComponent(".gamebridge-rollback.lock")
            let alias = root.appendingPathComponent("lock-alias")
            if symbolic {
                try FileManager.default.moveItem(at: lock, to: alias)
                try FileManager.default.createSymbolicLink(at: lock, withDestinationURL: alias)
            } else {
                try FileManager.default.linkItem(at: lock, to: alias)
            }
            XCTAssertThrowsError(try rollback.restore()) { error in
                guard case ResearchFileRollback.Failure.unsafePath = error else {
                    return XCTFail("Unexpected error: \(error)")
                }
            }
            XCTAssertThrowsError(try rollback.verify()) { error in
                guard case ResearchFileRollback.Failure.unsafePath = error else {
                    return XCTFail("Unexpected error: \(error)")
                }
            }
            XCTAssertEqual(try snapshot(root), before)
            let attributes = try FileManager.default.attributesOfItem(atPath: lock.path)
            XCTAssertEqual(attributes[.type] as? FileAttributeType, symbolic ? .typeSymbolicLink : .typeRegular)
            if !symbolic {
                XCTAssertEqual((attributes[.referenceCount] as? NSNumber)?.intValue, 2)
            }
        }
    }

    #if os(macOS)
    private func pythonRollbackScript() throws -> URL {
        let repo = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let script = repo.appendingPathComponent("scripts/fex_file_rollback.py")
        guard FileManager.default.isReadableFile(atPath: script.path) else {
            throw CocoaError(.fileReadNoSuchFile)
        }
        return script
    }

    private func assertPythonContention(_ rollback: ResearchFileRollback) {
        XCTAssertThrowsError(try rollback.prepare()) { error in
            guard case ResearchFileRollback.Failure.concurrentWriter = error else {
                return XCTFail("Unexpected error: \(error)")
            }
        }
        XCTAssertThrowsError(try rollback.restore()) { error in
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

    func testRealPythonRollbackLockBlocksSwiftUntilRelease() throws {
        guard FileManager.default.isExecutableFile(atPath: "/usr/bin/python3") else {
            throw XCTSkip("/usr/bin/python3 unavailable")
        }
        let script = try pythonRollbackScript()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let rollback = try seed(root)
        let before = try snapshot(root)
        let ready = root.appendingPathComponent("python-ready")
        let child = Process()
        let input = Pipe()
        child.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        child.arguments = ["-B", "-c", """
            import pathlib, sys
            sys.path.insert(0, str(pathlib.Path(sys.argv[1]).parent))
            from fex_file_rollback import Rollback
            with Rollback(pathlib.Path(sys.argv[2]))._exclusive_lock():
                pathlib.Path(sys.argv[3]).touch()
                sys.stdin.read(1)
            """, script.path, root.path, ready.path]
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
        guard FileManager.default.fileExists(atPath: ready.path), child.isRunning else {
            XCTFail("Python Rollback did not acquire the lock")
            return
        }
        assertPythonContention(rollback)
        XCTAssertEqual(try snapshot(root), before)
        try input.fileHandleForWriting.close()
        child.waitUntilExit()
        XCTAssertEqual(child.terminationStatus, 0)
        _ = try rollback.restore()
        XCTAssertTrue(try rollback.verify())
        for name in names {
            XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent(name)), Data(name.utf8))
        }
        XCTAssertEqual(Array(try snapshot(root).dropFirst(2)), Array(before.dropFirst(2)))
    }

    // Exit 73 is reserved for the actual Rollback ConcurrentWriterError, not other failures.
    private func runPythonRestore(script: URL, root: URL) throws -> Int32 {
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        child.arguments = ["-B", "-c", """
            import pathlib, sys
            sys.path.insert(0, str(pathlib.Path(sys.argv[1]).parent))
            from fex_file_rollback import Rollback, ConcurrentWriterError
            rollback = Rollback(pathlib.Path(sys.argv[2]))
            try:
                rollback.restore()
                rollback.verify()
            except ConcurrentWriterError:
                sys.exit(73)
            """, script.path, root.path]
        try child.run()
        child.waitUntilExit()
        XCTAssertEqual(child.terminationReason, .exit)
        return child.terminationStatus
    }

    func testSwiftRollbackLockBlocksRealPythonUntilRelease() throws {
        guard FileManager.default.isExecutableFile(atPath: "/usr/bin/python3") else {
            throw XCTSkip("/usr/bin/python3 unavailable")
        }
        let script = try pythonRollbackScript()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let rollback = try seed(root)
        let before = try snapshot(root)
        XCTAssertFalse(try rollback.verify())
        try rollback.withExclusiveLock {
            XCTAssertEqual(try runPythonRestore(script: script, root: root), 73)
            XCTAssertEqual(try snapshot(root), before)
        }
        XCTAssertEqual(try runPythonRestore(script: script, root: root), 0)
        XCTAssertTrue(try rollback.verify())
        for name in names {
            XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent(name)), Data(name.utf8))
        }
        XCTAssertEqual(Array(try snapshot(root).dropFirst(2)), Array(before.dropFirst(2)))
    }
    #endif
}
