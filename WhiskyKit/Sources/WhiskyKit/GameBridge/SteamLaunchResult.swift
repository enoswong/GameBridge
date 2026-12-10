// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

public struct SteamLaunchResult: Codable, Equatable, Sendable {
    public let sessionID: UUID
    public let exitStatus: Int32
    public let endedAt: Date
    public let newDumpNames: [String]
    public let dumpScanComplete: Bool
    public let windowObservation: SteamWindowSummary?

    public init(sessionID: UUID, exitStatus: Int32, endedAt: Date, newDumpNames: [String],
                dumpScanComplete: Bool, windowObservation: SteamWindowSummary? = nil) {
        self.sessionID = sessionID
        self.exitStatus = exitStatus
        self.endedAt = endedAt
        self.newDumpNames = newDumpNames
        self.dumpScanComplete = dumpScanComplete
        self.windowObservation = windowObservation
    }

    public var failed: Bool { exitStatus != 0 || !newDumpNames.isEmpty }
}

/// Compare names only, never read or change binary dumps. Unknown baselines are not empty baselines.
struct SteamDumpSnapshot: Sendable {
    let names: Set<String>?

    static func capture(prefix: URL, steamRelativePath: String) -> Self {
        do {
            let steam = try ManagedPath.child(steamRelativePath, under: prefix)
            let directory = steam.deletingLastPathComponent().appending(path: "dumps")
            let relative = String(directory.path.dropFirst(prefix.path.count + 1))
            _ = try ManagedPath.child(relative, under: prefix)
            return Self(names: try scan(directory))
        } catch {
            return Self(names: nil)
        }
    }

    private static func scan(_ directory: URL) throws -> Set<String> {
        let manager = FileManager.default
        do {
            let values = try directory.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard values.isDirectory == true, values.isSymbolicLink != true else {
                throw RuntimeError.unsafePath("Steam dumps")
            }
        } catch let error as NSError where error.domain == NSCocoaErrorDomain &&
            (error.code == NSFileNoSuchFileError || error.code == NSFileReadNoSuchFileError) {
            return []
        }
        let entries = try manager.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard entries.count <= 4096 else { throw RuntimeError.io("Steam dump scan limit") }
        var names = Set<String>()
        for entry in entries {
            let name = entry.lastPathComponent
            let lower = name.lowercased()
            guard lower.hasSuffix(".dmp"), lower.hasPrefix("assert_") || lower.hasPrefix("crash_"),
                  !name.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
                continue
            }
            let values = try entry.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            if values.isRegularFile == true, values.isSymbolicLink != true { names.insert(name) }
        }
        return names
    }

    func result(sessionID: UUID, exitStatus: Int32, endedAt: Date, after: Self,
                windowObservation: SteamWindowSummary? = nil) -> SteamLaunchResult {
        let complete = names != nil && after.names != nil
        let added = complete ? (after.names ?? []).subtracting(names ?? []).sorted() : []
        return SteamLaunchResult(sessionID: sessionID, exitStatus: exitStatus, endedAt: endedAt,
                                 newDumpNames: added, dumpScanComplete: complete, windowObservation: windowObservation)
    }
}
