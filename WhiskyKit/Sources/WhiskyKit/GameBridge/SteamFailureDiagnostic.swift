// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import Darwin

public struct SteamDumpDetail: Sendable, Identifiable {
    public let name: String
    public let assertion: String?
    public var id: String { name }
}

/// Read-only presentation model. Historical dumps never acquire a fabricated session or exit code.
public struct SteamFailureDiagnostic: Sendable {
    public let result: SteamLaunchResult?
    public let dumps: [SteamDumpDetail]
    public let scanComplete: Bool
    public let truncated: Bool
    public var exitStatus: Int32? { result?.exitStatus }
    public var windowObservationText: String {
        result?.windowObservation?.diagnosticText ?? "視窗觀察：未有記錄"
    }

    public static func inspect(prefix: URL, steamRelativePath: String, result: SteamLaunchResult?) -> Self {
        let snapshot = SteamDumpSnapshot.capture(prefix: prefix, steamRelativePath: steamRelativePath)
        let names = result?.newDumpNames.sorted() ?? snapshot.names?.sorted() ?? []
        let directory = try? dumpDirectory(prefix: prefix, steamRelativePath: steamRelativePath)
        let details = names.prefix(16).compactMap { name -> SteamDumpDetail? in
            guard validName(name) else { return nil }
            // Recorded names remain evidence even if the original file has disappeared.
            return SteamDumpDetail(name: name, assertion: directory.flatMap { assertion(in: $0, name: name) })
        }
        return Self(result: result, dumps: details,
                    scanComplete: result?.dumpScanComplete ?? (snapshot.names != nil),
                    truncated: names.count > 16)
    }

    private static func validName(_ name: String) -> Bool {
        let lower = name.lowercased()
        return name.utf8.count <= 255 && !name.contains("/") && !name.contains("\\") &&
            !name.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) &&
            lower.hasSuffix(".dmp") && (lower.hasPrefix("assert_") || lower.hasPrefix("crash_"))
    }

    private static func dumpDirectory(prefix: URL, steamRelativePath: String) throws -> URL {
        let steam = try ManagedPath.child(steamRelativePath, under: prefix)
        let directory = steam.deletingLastPathComponent().appending(path: "dumps")
        return try ManagedPath.child(String(directory.path.dropFirst(prefix.path.count + 1)), under: prefix)
    }

    static let maximumDumpBytes = 4 * 1024 * 1024
    private static func assertion(in directory: URL, name: String) -> String? {
        let parent = Darwin.open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard parent >= 0 else { return nil }
        defer { _ = Darwin.close(parent) }
        var info = stat()
        guard fstatat(parent, name, &info, AT_SYMLINK_NOFOLLOW) == 0,
              (info.st_mode & S_IFMT) == S_IFREG,
              info.st_size > 0, info.st_size <= maximumDumpBytes else { return nil }
        let descriptor = openat(parent, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { return nil }
        defer { _ = Darwin.close(descriptor) }
        var opened = stat()
        guard fstat(descriptor, &opened) == 0, (opened.st_mode & S_IFMT) == S_IFREG,
              opened.st_dev == info.st_dev, opened.st_ino == info.st_ino,
              opened.st_size > 0, opened.st_size <= maximumDumpBytes else { return nil }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: false)
        guard let data = try? handle.read(upToCount: maximumDumpBytes + 1),
              data.count <= maximumDumpBytes else { return nil }
        return extractAssertion(data)
    }

    // Printable ASCII runs only. This is not a minidump parser or root-cause inference.
    static func extractAssertion(_ data: Data) -> String? {
        var run = [UInt8]()
        for byte in data {
            if byte >= 32 && byte <= 126 {
                if run.count < 2048 { run.append(byte) }
            } else {
                if let match = assertionText(run) { return match }
                run.removeAll(keepingCapacity: true)
            }
        }
        return assertionText(run)
    }

    private static func assertionText(_ bytes: [UInt8]) -> String? {
        guard bytes.count >= 8 else { return nil }
        guard let text = String(bytes: bytes, encoding: .utf8) else { return nil }
        for marker in ["Assertion Failed:", "Assert("] {
            guard let range = text.range(of: marker) else { continue }
            let suffix = text[range.lowerBound...].trimmingCharacters(in: .whitespaces)
            return String(suffix.prefix(512))
        }
        return nil
    }
}
