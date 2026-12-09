// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import CryptoKit

/// Only for caller-owned, isolated research fixtures. Caller must exclude concurrent writers.
public struct ResearchFileRollback: Sendable {
    public enum Failure: Error {
        case unsafePath, invalidJournal, corruptBackup, baselineMismatch
    }

    private static let names = ["xtajit64.dll", "xtajit.dll"]
    private let root: URL
    private var backup: URL { root.appendingPathComponent(".rollback") }
    private var journal: URL { backup.appendingPathComponent("journal.json") }

    public init(root: URL) throws {
        self.root = root.resolvingSymlinksInPath().standardizedFileURL
        try validateRoot()
    }

    private func kind(_ url: URL) throws -> FileAttributeType? {
        do {
            return try FileManager.default.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType
        } catch let error as NSError where error.domain == NSCocoaErrorDomain &&
            error.code == NSFileNoSuchFileError {
            return nil
        }
    }

    private func validateRoot() throws {
        guard try kind(root) == .typeDirectory,
              try kind(root.appendingPathComponent(".gamebridge-research-fixture")) == .typeRegular else {
            throw Failure.unsafePath
        }
    }

    private func read(_ url: URL) throws -> Data {
        guard try kind(url) == .typeRegular else { throw Failure.unsafePath }
        return try Data(contentsOf: url)
    }

    private func hash(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    public func prepare() throws -> [String: String] {
        try validateRoot()
        var record: [String: String] = [:]
        var files: [String: Data] = [:]
        for name in Self.names {
            let data = try read(root.appendingPathComponent(name))
            record[name] = hash(data)
            files[name] = data
        }
        guard try kind(backup) == nil else { throw Failure.unsafePath }
        try FileManager.default.createDirectory(at: backup, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        for name in Self.names {
            guard let data = files[name] else { throw Failure.invalidJournal }
            let target = backup.appendingPathComponent(name)
            try data.write(to: target, options: .atomic)
            guard hash(try read(target)) == record[name] else { throw Failure.corruptBackup }
        }
        try JSONEncoder().encode(record).write(to: journal, options: .atomic)
        return record
    }

    private func checkedBackup() throws -> (record: [String: String], files: [String: Data]) {
        try validateRoot()
        guard try kind(backup) == .typeDirectory else { throw Failure.unsafePath }
        let record = try JSONDecoder().decode([String: String].self, from: read(journal))
        guard Set(record.keys) == Set(Self.names) else { throw Failure.invalidJournal }
        var files: [String: Data] = [:]
        for name in Self.names {
            let data = try read(backup.appendingPathComponent(name))
            guard hash(data) == record[name] else { throw Failure.corruptBackup }
            let targetKind = try kind(root.appendingPathComponent(name))
            guard targetKind == nil || targetKind == .typeRegular else { throw Failure.unsafePath }
            files[name] = data
        }
        return (record, files)
    }

    @discardableResult
    public func restore() throws -> [String: String] {
        let checked = try checkedBackup()
        // Validate every backup and destination before writing either file.
        for name in Self.names {
            guard let data = checked.files[name] else { throw Failure.invalidJournal }
            try data.write(to: root.appendingPathComponent(name), options: .atomic)
        }
        guard try verify() else { throw Failure.baselineMismatch }
        return checked.record
    }

    public func verify() throws -> Bool {
        let checked = try checkedBackup()
        for name in Self.names {
            let target = root.appendingPathComponent(name)
            guard try kind(target) == .typeRegular,
                  hash(try read(target)) == checked.record[name] else { return false }
        }
        return true
    }
}

/// Adds real file recovery to an explicitly supplied process controller.
/// No Madeira implementation is supplied here; process lifecycle remains the caller's responsibility.
public struct ResearchRollbackProcessControl: LocalEngineProcessControl {
    private let baseline: LocalEngineSelection.Key
    private let rollback: ResearchFileRollback
    private let lifecycle: any LocalEngineProcessControl

    public init(baseline: LocalEngineSelection.Key, rollback: ResearchFileRollback,
                lifecycle: any LocalEngineProcessControl) {
        self.baseline = baseline
        self.rollback = rollback
        self.lifecycle = lifecycle
    }

    public func startBaseline(_ key: LocalEngineSelection.Key) async throws {
        guard key == baseline else { throw ResearchFileRollback.Failure.baselineMismatch }
        try await lifecycle.startBaseline(key)
    }

    public func stop() async throws { try await lifecycle.stop() }

    public func isStopped() async throws -> Bool { try await lifecycle.isStopped() }

    public func restoreBaseline(_ key: LocalEngineSelection.Key) async throws {
        guard key == baseline, try await isStopped() else {
            throw ResearchFileRollback.Failure.baselineMismatch
        }
        try rollback.restore()
    }

    public func verifyBaseline(_ key: LocalEngineSelection.Key) async throws -> Bool {
        guard key == baseline, try await isStopped() else { return false }
        return try rollback.verify()
    }
}
