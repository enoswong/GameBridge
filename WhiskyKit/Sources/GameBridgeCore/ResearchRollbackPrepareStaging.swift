// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import Darwin

/// Only called inside the existing isolated fixture lock; never adopts an orphan as a backup.
enum ResearchRollbackPrepareStaging {
    private static let prefix = ".gamebridge-rollback-prepare-"
    private static let writePrefix = ".gamebridge-rollback-write-"
    private static let expected = Set(["xtajit64.dll", "xtajit.dll", "journal.json"])

    static func cleanOld(in root: URL) throws {
        let directory = try openDirectory(root)
        defer { _ = Darwin.close(directory) }
        var budget = 4096
        let listing = try entries(in: directory, budget: &budget)
        var processed = 0
        for name in listing.names where matches(name, prefix: prefix, suffix: "") {
            guard processed < 128, budget > 0 else { break }
            processed += 1
            try removeStage(parent: directory, name: name, budget: &budget)
        }
    }

    // The synchronous writer supplies fully verified DLLs and journal before publication.
    static func publish(in root: URL, writer: (URL) throws -> Void) throws {
        let directory = try openDirectory(root)
        defer { _ = Darwin.close(directory) }
        let name = prefix + UUID().uuidString
        guard mkdirat(directory, name, mode_t(0o700)) == 0 else { throw ioError() }
        let stage = openat(directory, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard stage >= 0 else { throw ioError() }
        defer { _ = Darwin.close(stage) }
        var published = false
        defer {
            if !published, sameDirectory(stage, parent: directory, name: name) {
                var budget = 4096
                try? removeStage(parent: directory, name: name, budget: &budget)
            }
        }
        try writer(root.appendingPathComponent(name))
        var budget = 4096
        let listing = try entries(in: stage, budget: &budget)
        guard listing.complete, Set(listing.names) == expected,
              listing.names.allSatisfy({ ordinaryFile(in: stage, name: $0) }),
              sameDirectory(stage, parent: directory, name: name) else {
            throw ResearchFileRollback.Failure.unsafePath
        }
        guard fsync(stage) == 0 else { throw ioError() }
        guard renameatx_np(directory, name, directory, ".rollback", UInt32(RENAME_EXCL)) == 0 else {
            throw ioError()
        }
        published = true
        // A post-publication sync failure must retain the complete backup.
        guard fsync(directory) == 0 else { throw ioError() }
    }

    private static func removeStage(parent: Int32, name: String, budget: inout Int) throws {
        guard matches(name, prefix: prefix, suffix: "") else { return }
        let stage = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard stage >= 0 else { return }
        defer { _ = Darwin.close(stage) }
        let listing = try entries(in: stage, budget: &budget)
        // Inspect the complete directory before deleting anything. Unknown content preserves it.
        guard listing.complete, listing.names.allSatisfy({
            allowedEntry($0) && ordinaryFile(in: stage, name: $0)
        }), sameDirectory(stage, parent: parent, name: name) else { return }
        for entry in listing.names {
            guard unlinkat(stage, entry, 0) == 0 else { throw ioError() }
        }
        guard fsync(stage) == 0 else { throw ioError() }
        guard unlinkat(parent, name, AT_REMOVEDIR) == 0 else { throw ioError() }
        guard fsync(parent) == 0 else { throw ioError() }
    }

    private static func entries(in directory: Int32, budget: inout Int) throws
        -> (names: [String], complete: Bool) {
        // Open a fresh directory description so repeated scans do not share a cursor.
        let descriptor = openat(directory, ".", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw ioError() }
        guard let stream = fdopendir(descriptor) else {
            _ = Darwin.close(descriptor)
            throw ioError()
        }
        defer { _ = closedir(stream) }
        var names: [String] = []
        while budget > 0 {
            budget -= 1
            errno = 0
            guard let entry = readdir(stream) else {
                if errno != 0 { throw ioError() }
                return (names, true)
            }
            let name = withUnsafePointer(to: &entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) {
                    String(validatingUTF8: $0)
                }
            }
            guard let name else { return (names, false) }
            if name != ".", name != ".." { names.append(name) }
        }
        return (names, false)
    }

    private static func allowedEntry(_ name: String) -> Bool {
        expected.contains(name) || matches(name, prefix: writePrefix, suffix: ".tmp")
    }

    private static func matches(_ name: String, prefix: String, suffix: String) -> Bool {
        guard name.hasPrefix(prefix), name.hasSuffix(suffix),
              name.utf8.count == prefix.utf8.count + 36 + suffix.utf8.count else { return false }
        let token = String(name.dropFirst(prefix.count).dropLast(suffix.count))
        guard let uuid = UUID(uuidString: token) else { return false }
        return token.lowercased() == uuid.uuidString.lowercased()
    }

    private static func ordinaryFile(in directory: Int32, name: String) -> Bool {
        var info = stat()
        return fstatat(directory, name, &info, AT_SYMLINK_NOFOLLOW) == 0 &&
            (info.st_mode & S_IFMT) == S_IFREG && info.st_nlink == 1
    }

    private static func sameDirectory(_ descriptor: Int32, parent: Int32, name: String) -> Bool {
        var opened = stat()
        var current = stat()
        return fstat(descriptor, &opened) == 0 &&
            fstatat(parent, name, &current, AT_SYMLINK_NOFOLLOW) == 0 &&
            (current.st_mode & S_IFMT) == S_IFDIR &&
            opened.st_dev == current.st_dev && opened.st_ino == current.st_ino
    }

    private static func openDirectory(_ root: URL) throws -> Int32 {
        let descriptor = Darwin.open(root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw ioError() }
        return descriptor
    }

    private static func ioError() -> NSError {
        NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
    }
}
