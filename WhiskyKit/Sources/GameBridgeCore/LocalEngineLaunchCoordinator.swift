// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import Darwin

/// Adapter contract for an existing, authorized launcher. No engine installation or promotion.
public protocol LocalEngineProcessControl: Sendable {
    func startBaseline(_ key: LocalEngineSelection.Key) async throws
    func stop() async throws
    func isStopped() async throws -> Bool
    func restoreBaseline(_ key: LocalEngineSelection.Key) async throws
    func verifyBaseline(_ key: LocalEngineSelection.Key) async throws -> Bool
}

/// Durable recovery marker. The caller must supply a private app-owned directory.
public actor LocalEngineLaunchCoordinator {
    public enum Failure: Error {
        case recoveryRequired, notRestored, busy, invalidJournal, noActiveLease, sessionNotRunning
    }
    private let session: LocalEngineSession
    private let baseline: LocalEngineSelection.Key
    private let control: any LocalEngineProcessControl
    private let journal: URL
    private var active: LocalEngineSession.Lease?
    private var busy = false
    private var launchedJournalIdentity: JournalIdentity?

    private struct JournalIdentity: Equatable, Sendable {
        let device: UInt64
        let inode: UInt64
        let created: Date
        let modified: Date
        let bytes: Data
    }

    private static func journalIdentity(at journal: URL, baseline: LocalEngineSelection.Key) throws -> JournalIdentity {
        guard try recordedBaselineLocked(at: journal) == baseline,
              let attributes = try? FileManager.default.attributesOfItem(atPath: journal.path),
              attributes[.type] as? FileAttributeType == .typeRegular,
              let device = attributes[.systemNumber] as? NSNumber,
              let inode = attributes[.systemFileNumber] as? NSNumber,
              let created = attributes[.creationDate] as? Date,
              let modified = attributes[.modificationDate] as? Date,
              let bytes = try? Data(contentsOf: journal), bytes.count <= 16 * 1024,
              (try? JSONDecoder().decode(LocalEngineSelection.Key.self, from: bytes)) == baseline else {
            throw Failure.invalidJournal
        }
        return JournalIdentity(device: device.uint64Value, inode: inode.uint64Value,
                               created: created, modified: modified, bytes: bytes)
    }

    public init(baseline: LocalEngineSelection.Key, control: any LocalEngineProcessControl, journal: URL) {
        self.baseline = baseline
        self.control = control
        self.journal = journal
        self.session = LocalEngineSession(baseline: baseline)
    }

    /// Read only a regular, bounded journal. A dangling symlink is not an absent journal.
    public static func recordedBaseline(at journal: URL) throws -> LocalEngineSelection.Key? {
        let rollback = try ResearchFileRollback(root: journal.deletingLastPathComponent())
        guard rollback.ownsSessionJournal(journal) else { throw Failure.invalidJournal }
        return try rollback.withExclusiveLock { try recordedBaselineLocked(at: journal) }
    }

    private static func recordedBaselineLocked(at journal: URL) throws -> LocalEngineSelection.Key? {
        var info = stat()
        guard lstat(journal.path, &info) == 0 else {
            if errno == ENOENT { return nil }
            throw Failure.invalidJournal
        }
        guard (info.st_mode & S_IFMT) == S_IFREG, info.st_nlink == 1 else { throw Failure.invalidJournal }
        let attributes = try FileManager.default.attributesOfItem(atPath: journal.path)
        guard attributes[.type] as? FileAttributeType == .typeRegular,
              let size = attributes[.size] as? NSNumber, size.intValue <= 16 * 1024,
              let data = try? Data(contentsOf: journal), data.count <= 16 * 1024,
              let key = try? JSONDecoder().decode(LocalEngineSelection.Key.self, from: data),
              !key.engine.isEmpty, !key.revision.isEmpty, !key.profile.isEmpty else {
            throw Failure.invalidJournal
        }
        return key
    }

    // Caller holds the existing fixture transaction lock. No suspension or second lock.
    // The injectable writer is internal for deterministic partial-write failure tests.
    static func publishJournalLocked(
        _ key: LocalEngineSelection.Key, at marker: URL,
        writer: (FileHandle, Data) throws -> Void = { try $0.write(contentsOf: $1) }
    ) throws {
        let bytes = try JSONEncoder().encode(key)
        guard bytes.count <= 16 * 1024, !key.engine.isEmpty,
              !key.revision.isEmpty, !key.profile.isEmpty else { throw Failure.invalidJournal }
        let root = marker.deletingLastPathComponent()
        let directory = Darwin.open(root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directory >= 0 else { throw publicationError() }
        defer { _ = Darwin.close(directory) }
        let temporary = root.appendingPathComponent(".gamebridge-session-" + UUID().uuidString + ".tmp")
        let descriptor = Darwin.open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC,
                                     mode_t(0o600))
        guard descriptor >= 0 else { throw publicationError() }
        defer { _ = Darwin.close(descriptor) }
        var published = false
        defer {
            // Only remove the temporary entry created by this invocation, never an older orphan.
            if !published { _ = Darwin.unlink(temporary.path) }
        }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: false)
        try writer(handle, bytes)
        guard fsync(descriptor) == 0 else { throw publicationError() }
        guard try Data(contentsOf: temporary) == bytes else { throw Failure.invalidJournal }
        // Darwin exclusive rename is mandatory. Never fall back to an overwriting rename.
        guard renamex_np(temporary.path, marker.path, UInt32(RENAME_EXCL)) == 0 else {
            if errno == EEXIST || errno == ENOTEMPTY || errno == EISDIR { throw Failure.recoveryRequired }
            throw publicationError()
        }
        published = true
        // If this fails, retain the complete published marker and refuse to start Wine.
        guard fsync(directory) == 0 else { throw publicationError() }
    }

    private static func publicationError() -> NSError {
        NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
    }

    private func researchControl() throws -> ResearchRollbackProcessControl {
        guard let research = control as? ResearchRollbackProcessControl else {
            throw ResearchFileRollback.Failure.unsafePath
        }
        return research
    }

    public func launch(_ decision: LocalEngineSelection.Decision) async throws {
        guard !busy, active == nil else { throw Failure.busy }
        busy = true
        defer { busy = false }
        let research = try researchControl()
        let marker = journal
        let key = baseline
        try await research.withSessionTransaction(journal: marker, key: key, requireIdle: false) { _ in
            guard try Self.recordedBaselineLocked(at: marker) == nil else { throw Failure.recoveryRequired }
        }
        let lease = try await session.reserve(decision: decision)
        active = lease
        do {
            launchedJournalIdentity = try await research.withSessionTransaction(
                journal: marker, key: key, requireIdle: true
            ) { rollback in
                guard try Self.recordedBaselineLocked(at: marker) == nil else { throw Failure.recoveryRequired }
                guard try ResearchRollbackProcessControl.verifyTransaction(rollback) else { throw Failure.notRestored }
                try rollback.cleanSessionTemporariesLocked()
                try Self.publishJournalLocked(key, at: marker)
                return try Self.journalIdentity(at: marker, baseline: key)
            }
            try Task.checkCancellation()
            try await control.startBaseline(baseline)
            try Task.checkCancellation()
            try await session.didStart(lease)
        } catch {
            try await session.didFail(lease)
            throw error
        }
    }

    public func recover() async throws {
        guard !busy else { throw Failure.busy }
        busy = true
        defer { busy = false }
        let research = try researchControl()
        let marker = journal
        let key = baseline
        let expected = try await research.withSessionTransaction(
            journal: marker, key: key, requireIdle: false
        ) { _ -> JournalIdentity? in
            guard let recorded = try Self.recordedBaselineLocked(at: marker) else { return nil }
            guard recorded == key else { throw Failure.notRestored }
            return try Self.journalIdentity(at: marker, baseline: key)
        }
        guard active != nil || expected != nil else { return }
        try await control.stop()
        try await research.withSessionTransaction(journal: marker, key: key, requireIdle: true) { rollback in
            try Self.restoreSessionLocked(rollback, marker: marker, key: key, expected: expected)
        }
        if let lease = active {
            if case .running = await session.state { try await session.didFail(lease) }
            try await session.acknowledgeRollback(lease, restored: baseline, processStopped: true)
            active = nil
        }
        launchedJournalIdentity = nil
    }

    private static func restoreSessionLocked(
        _ rollback: ResearchFileRollback, marker: URL, key: LocalEngineSelection.Key, expected: JournalIdentity?
    ) throws {
        if let expected {
            guard try journalIdentity(at: marker, baseline: key) == expected else {
                throw Failure.invalidJournal
            }
        } else {
            guard try recordedBaselineLocked(at: marker) == nil else { throw Failure.invalidJournal }
        }
        try ResearchRollbackProcessControl.restoreTransaction(rollback)
        guard try ResearchRollbackProcessControl.verifyTransaction(rollback) else { throw Failure.notRestored }
        if let expected {
            guard try journalIdentity(at: marker, baseline: key) == expected else {
                throw Failure.invalidJournal
            }
            try FileManager.default.removeItem(at: marker)
        }
    }

    public func finish() async throws {
        guard !busy else { throw Failure.busy }
        guard let lease = active else { throw Failure.noActiveLease }
        busy = true
        defer { busy = false }
        guard case .running(let current) = await session.state, current == lease else {
            throw Failure.sessionNotRunning
        }
        guard let expected = launchedJournalIdentity else { throw Failure.invalidJournal }
        let research = try researchControl()
        let marker = journal
        let key = baseline
        try await research.withSessionTransaction(journal: marker, key: key, requireIdle: true) { _ in
            guard try Self.journalIdentity(at: marker, baseline: key) == expected else {
                throw Failure.invalidJournal
            }
            try FileManager.default.removeItem(at: marker)
        }
        try await session.didExit(lease, processStopped: true)
        active = nil
        launchedJournalIdentity = nil
    }
}
