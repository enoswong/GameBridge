// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import CryptoKit
import Darwin

/// Only for caller-owned, isolated research fixtures. All participating writers must honor the lock.
/// The caller must still ensure the engine is stopped and exclude non-cooperating writers.
public struct ResearchFileRollback: Sendable {
    public enum Failure: Error {
        case unsafePath, invalidJournal, corruptBackup, baselineMismatch, concurrentWriter, lockUnavailable
    }

    // A short registry mutex protects only the set, never the file operation.
    private final class RootRegistry: @unchecked Sendable {
        private let mutex = NSLock()
        private var held: Set<String> = []

        func acquire(_ path: String) -> Bool {
            mutex.lock()
            defer { mutex.unlock() }
            return held.insert(path).inserted
        }

        func release(_ path: String) {
            mutex.lock()
            defer { mutex.unlock() }
            held.remove(path)
        }
    }

    private static let registry = RootRegistry()
    private static let names = ["xtajit64.dll", "xtajit.dll"]
    private let root: URL
    private var backup: URL { root.appendingPathComponent(".rollback") }
    private var journal: URL { backup.appendingPathComponent("journal.json") }

    public init(root: URL) throws {
        self.root = root.resolvingSymlinksInPath().standardizedFileURL
        try validateRoot()
    }

    func ownsSessionJournal(_ url: URL) -> Bool {
        url.lastPathComponent == "session.json" &&
            url.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL == root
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

    // Synchronous critical section shared by rollback and session transactions.
    // Never unlink this persistent lock file: waiters must contend on the same inode.
    func withExclusiveLock<T>(_ operation: () throws -> T) throws -> T {
        try validateRoot()
        guard Self.registry.acquire(root.path) else { throw Failure.concurrentWriter }
        defer { Self.registry.release(root.path) }

        let lock = root.appendingPathComponent(".gamebridge-rollback.lock")
        let existing = try kind(lock)
        guard existing == nil || existing == .typeRegular else { throw Failure.unsafePath }
        let fileDescriptor = Darwin.open(lock.path,
                                         O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK, mode_t(0o600))
        guard fileDescriptor >= 0 else {
            if errno == ELOOP { throw Failure.unsafePath }
            throw Failure.lockUnavailable
        }
        defer { _ = Darwin.close(fileDescriptor) }
        var info = stat()
        var current = stat()
        // Match the Python rollback lock: a renamed inode must not protect a replacement path.
        guard fstat(fileDescriptor, &info) == 0, lstat(lock.path, &current) == 0,
              (info.st_mode & S_IFMT) == S_IFREG, info.st_nlink == 1,
              (current.st_mode & S_IFMT) == S_IFREG, current.st_nlink == 1,
              info.st_dev == current.st_dev, info.st_ino == current.st_ino else {
            throw Failure.unsafePath
        }
        guard flock(fileDescriptor, LOCK_EX | LOCK_NB) == 0 else {
            if errno == EWOULDBLOCK || errno == EAGAIN { throw Failure.concurrentWriter }
            throw Failure.lockUnavailable
        }
        defer { _ = flock(fileDescriptor, LOCK_UN) }
        // Check again after locking; the fixture is not a general-purpose sandbox.
        try validateRoot()
        return try operation()
    }

    // Caller holds the fixture lock. Limit each pass to 128 removals and 4096 inspected entries.
    // Never interpret temporary content as a session record.
    func cleanSessionTemporariesLocked() throws {
        try validateRoot()
        let directory = Darwin.open(root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directory >= 0 else { throw Failure.unsafePath }
        defer { _ = Darwin.close(directory) }
        try cleanTemporaries(directory: directory, prefix: ".gamebridge-session-")
    }

    // Both namespaces share the same bounded, non-following scanner.
    private func cleanTemporaries(directory: Int32, prefix: String) throws {
        let scanDescriptor = dup(directory)
        guard scanDescriptor >= 0 else { throw Failure.unsafePath }
        guard let stream = fdopendir(scanDescriptor) else {
            _ = Darwin.close(scanDescriptor)
            throw Failure.unsafePath
        }
        defer { _ = closedir(stream) }
        let removed = try scanTemporaries(directory: directory, prefix: prefix, nextEntry: { readdir(stream) })
        if removed > 0, fsync(directory) != 0 { throw Failure.unsafePath }
    }

    // Keep DIR's SDK-specific imported pointer type at the fdopendir/readdir call site.
    private func scanTemporaries(
        directory: Int32, prefix: String, nextEntry: () -> UnsafeMutablePointer<dirent>?
    ) throws -> Int {
        var removed = 0
        for _ in 0..<4096 {
            errno = 0
            guard let entry = nextEntry() else {
                if errno != 0 { throw Failure.unsafePath }
                break
            }
            let name = withUnsafePointer(to: &entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) {
                    String(validatingUTF8: $0)
                }
            }
            guard let name, Self.isTemporaryName(name, prefix: prefix) else { continue }
            guard Self.isUnlinkedTemporary(directory: directory, name: name) else { continue }
            // unlinkat is relative to the opened directory and never follows a link.
            guard unlinkat(directory, name, 0) == 0 else { throw Failure.unsafePath }
            removed += 1
            if removed == 128 { break }
        }
        return removed
    }

    private static func isUnlinkedTemporary(directory: Int32, name: String) -> Bool {
        var info = stat()
        return fstatat(directory, name, &info, AT_SYMLINK_NOFOLLOW) == 0 &&
            (info.st_mode & S_IFMT) == S_IFREG && info.st_nlink == 1
    }

    private static func isTemporaryName(_ name: String, prefix: String) -> Bool {
        let suffix = ".tmp"
        guard name.hasPrefix(prefix), name.hasSuffix(suffix),
              name.utf8.count == prefix.utf8.count + 36 + suffix.utf8.count else { return false }
        let token = String(name.dropFirst(prefix.count).dropLast(suffix.count))
        guard let uuid = UUID(uuidString: token) else { return false }
        return token.lowercased() == uuid.uuidString.lowercased()
    }

    public func prepare() throws -> [String: String] {
        try withExclusiveLock { try prepareLocked() }
    }

    private func prepareLocked() throws -> [String: String] {
        try validateRoot()
        try cleanRollbackWriteTemporariesLocked()
        let modes = try dllModes(in: root)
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
            guard let data = files[name], let mode = modes[name] else { throw Failure.invalidJournal }
            let target = backup.appendingPathComponent(name)
            try durableWrite(data, to: target, replacing: false, mode: mode)
            guard hash(try read(target)) == record[name] else { throw Failure.corruptBackup }
        }
        try durableWrite(JSONEncoder().encode(record), to: journal, replacing: false)
        // Persist the new .rollback directory entry in the fixture root as well.
        try syncWriteDirectory(root)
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
        try withExclusiveLock { try restoreLocked() }
    }

    fileprivate func restoreLocked() throws -> [String: String] {
        let checked = try checkedBackup()
        let modes = try dllModes(in: backup)
        try cleanRollbackWriteTemporariesLocked()
        // Validate every backup and destination before writing either file.
        for name in Self.names {
            guard let data = checked.files[name], let mode = modes[name] else { throw Failure.invalidJournal }
            try durableWrite(data, to: root.appendingPathComponent(name), replacing: true, mode: mode)
        }
        guard try verifyLocked() else { throw Failure.baselineMismatch }
        return checked.record
    }

    public func verify() throws -> Bool {
        try withExclusiveLock { try verifyLocked() }
    }

    fileprivate func verifyLocked() throws -> Bool {
        let checked = try checkedBackup()
        for name in Self.names {
            let target = root.appendingPathComponent(name)
            guard try kind(target) == .typeRegular,
                  hash(try read(target)) == checked.record[name] else { return false }
        }
        return true
    }
}

private extension ResearchFileRollback {
    // Caller holds the existing fixture lock. Each directory has its own scan/removal budget.
    private func cleanRollbackWriteTemporariesLocked() throws {
        try validateRoot()
        let directory = try openWriteDirectory(root)
        defer { _ = Darwin.close(directory) }
        try cleanTemporaries(directory: directory, prefix: ".gamebridge-rollback-write-")
        var info = stat()
        guard fstatat(directory, ".rollback", &info, AT_SYMLINK_NOFOLLOW) == 0 else {
            if errno == ENOENT { return }
            throw Failure.unsafePath
        }
        guard (info.st_mode & S_IFMT) == S_IFDIR else { throw Failure.unsafePath }
        let backupDirectory = openat(directory, ".rollback", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard backupDirectory >= 0 else { throw Failure.unsafePath }
        defer { _ = Darwin.close(backupDirectory) }
        try cleanTemporaries(directory: backupDirectory, prefix: ".gamebridge-rollback-write-")
    }

    // Called only inside the existing rollback transaction. A failed post-rename sync
    // leaves the published file intact and propagates the error to the caller.
    private func durableWrite(_ data: Data, to target: URL, replacing: Bool, mode: mode_t? = nil) throws {
        let parent = target.deletingLastPathComponent()
        let directory = try openWriteDirectory(parent)
        defer { _ = Darwin.close(directory) }
        let temporary = ".gamebridge-rollback-write-" + UUID().uuidString + ".tmp"
        let descriptor = openat(directory, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC,
                                mode_t(0o600))
        guard descriptor >= 0 else { throw Self.writeError() }
        defer { _ = Darwin.close(descriptor) }
        var published = false
        defer {
            if !published { _ = unlinkat(directory, temporary, 0) }
        }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: false)
        try handle.write(contentsOf: data)
        if let mode { try applyMode(mode, descriptor: descriptor) }
        guard fsync(descriptor) == 0 else { throw Self.writeError() }
        let name = target.lastPathComponent
        let result = replacing
            ? renameat(directory, temporary, directory, name)
            : renameatx_np(directory, temporary, directory, name, UInt32(RENAME_EXCL))
        guard result == 0 else { throw Self.writeError() }
        published = true
        guard fsync(directory) == 0 else { throw Self.writeError() }
    }

    // Read only the permission bits of both ordinary, singly linked source DLLs.
    private func dllModes(in parent: URL) throws -> [String: mode_t] {
        let directory = try openWriteDirectory(parent)
        defer { _ = Darwin.close(directory) }
        var modes: [String: mode_t] = [:]
        for name in Self.names {
            var info = stat()
            guard fstatat(directory, name, &info, AT_SYMLINK_NOFOLLOW) == 0,
                  (info.st_mode & S_IFMT) == S_IFREG, info.st_nlink == 1 else {
                throw Failure.unsafePath
            }
            modes[name] = info.st_mode & mode_t(0o7777)
        }
        return modes
    }

    private func applyMode(_ mode: mode_t, descriptor: Int32) throws {
        guard fchmod(descriptor, mode) == 0 else { throw Self.writeError() }
        // Some filesystems can silently clear special bits. Do not publish a different mode.
        var info = stat()
        guard fstat(descriptor, &info) == 0 else { throw Self.writeError() }
        guard info.st_mode & mode_t(0o7777) == mode else { throw Failure.unsafePath }
    }

    private func openWriteDirectory(_ parent: URL) throws -> Int32 {
        let descriptor = Darwin.open(parent.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw Self.writeError() }
        return descriptor
    }

    private func syncWriteDirectory(_ parent: URL) throws {
        let descriptor = try openWriteDirectory(parent)
        defer { _ = Darwin.close(descriptor) }
        guard fsync(descriptor) == 0 else { throw Self.writeError() }
    }

    private static func writeError() -> NSError {
        NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
    }
}

// The real runtime must support synchronous observation on the UI actor inside the file lock.
protocol ResearchIdleObservation: Sendable {
    @MainActor func researchIsStopped() throws -> Bool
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

    @MainActor
    func withSessionTransaction<T: Sendable>(
        journal: URL, key: LocalEngineSelection.Key, requireIdle: Bool,
        operation: @MainActor @Sendable (ResearchFileRollback) throws -> T
    ) throws -> T {
        guard key == baseline, rollback.ownsSessionJournal(journal) else {
            throw ResearchFileRollback.Failure.unsafePath
        }
        return try rollback.withExclusiveLock {
            if requireIdle {
                guard let observer = lifecycle as? any ResearchIdleObservation,
                      try observer.researchIsStopped() else {
                    throw LocalEngineLaunchCoordinator.Failure.notRestored
                }
            }
            return try operation(rollback)
        }
    }

    // These helpers are only used inside withSessionTransaction; no nested flock.
    static func verifyTransaction(_ rollback: ResearchFileRollback) throws -> Bool {
        try rollback.verifyLocked()
    }

    static func restoreTransaction(_ rollback: ResearchFileRollback) throws {
        _ = try rollback.restoreLocked()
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
