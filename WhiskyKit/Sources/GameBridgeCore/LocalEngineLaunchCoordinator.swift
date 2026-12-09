// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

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
    public enum Failure: Error { case recoveryRequired, notRestored, busy, invalidJournal }
    private let session: LocalEngineSession
    private let baseline: LocalEngineSelection.Key
    private let control: any LocalEngineProcessControl
    private let journal: URL
    private var active: LocalEngineSession.Lease?
    private var busy = false

    public init(baseline: LocalEngineSelection.Key, control: any LocalEngineProcessControl, journal: URL) {
        self.baseline = baseline
        self.control = control
        self.journal = journal
        self.session = LocalEngineSession(baseline: baseline)
    }

    /// Read only a regular, bounded journal. A dangling symlink is not an absent journal.
    public static func recordedBaseline(at journal: URL) throws -> LocalEngineSelection.Key? {
        let attributes: [FileAttributeKey: Any]
        do {
            attributes = try FileManager.default.attributesOfItem(atPath: journal.path)
        } catch let error as NSError where error.domain == NSCocoaErrorDomain &&
            error.code == NSFileNoSuchFileError {
            return nil
        } catch {
            throw Failure.invalidJournal
        }
        guard attributes[.type] as? FileAttributeType == .typeRegular,
              let size = attributes[.size] as? NSNumber, size.intValue <= 16 * 1024,
              let data = try? Data(contentsOf: journal), data.count <= 16 * 1024,
              let key = try? JSONDecoder().decode(LocalEngineSelection.Key.self, from: data),
              !key.engine.isEmpty, !key.revision.isEmpty, !key.profile.isEmpty else {
            throw Failure.invalidJournal
        }
        return key
    }

    public func launch(_ decision: LocalEngineSelection.Decision) async throws {
        guard !busy, active == nil else { throw Failure.busy }
        busy = true
        defer { busy = false }
        guard !FileManager.default.fileExists(atPath: journal.path) else { throw Failure.recoveryRequired }
        let lease = try await session.reserve(decision: decision)
        active = lease
        do {
            guard try await control.isStopped(), try await control.verifyBaseline(baseline) else {
                throw Failure.notRestored
            }
            try JSONEncoder().encode(baseline).write(to: journal, options: .atomic)
            try await control.startBaseline(baseline)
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
        let recorded = try Self.recordedBaseline(at: journal)
        guard active != nil || recorded != nil else { return }
        if let recorded {
            guard recorded == baseline else { throw Failure.notRestored }
        }
        try await control.stop()
        guard try await control.isStopped() else { throw Failure.notRestored }
        try await control.restoreBaseline(baseline)
        guard try await control.verifyBaseline(baseline) else { throw Failure.notRestored }
        if let lease = active {
            if case .running = await session.state { try await session.didFail(lease) }
            try await session.acknowledgeRollback(lease, restored: baseline, processStopped: true)
            active = nil
        }
        // Never remove a replaced or invalid recovery marker.
        if let recorded {
            guard try Self.recordedBaseline(at: journal) == recorded else { throw Failure.invalidJournal }
            try FileManager.default.removeItem(at: journal)
        }
    }

    public func finish() async throws {
        guard !busy, let lease = active else { throw Failure.busy }
        busy = true
        defer { busy = false }
        guard try await control.isStopped() else { throw Failure.notRestored }
        try await session.didExit(lease, processStopped: true)
        active = nil
        try FileManager.default.removeItem(at: journal)
    }
}
