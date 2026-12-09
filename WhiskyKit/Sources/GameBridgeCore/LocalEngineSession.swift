// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

/// Launcher-side reservation only. Never changes the installed engine or launches a process.
public actor LocalEngineSession {
    public typealias Key = LocalEngineSelection.Key

    public struct Lease: Equatable, Sendable {
        public let id: UUID
        public let engine: Key
    }

    public enum Failure: Error, Equatable {
        case busy, unverifiedBaseline, staleLease, invalidTransition, baselineMismatch
    }

    public enum State: Equatable, Sendable {
        case idle
        case preparing(Lease)
        case running(Lease)
        case rollbackRequired(Lease)
    }

    public let baseline: Key
    public private(set) var state: State = .idle

    public init(baseline: Key) {
        self.baseline = baseline
    }

    /// Candidate recommendations are deliberately ignored. Only a verified baseline may be reserved.
    public func reserve(decision: LocalEngineSelection.Decision) throws -> Lease {
        guard state == .idle else { throw Failure.busy }
        guard decision.reason == .verifiedBaseline, decision.selected == baseline else {
            throw Failure.unverifiedBaseline
        }
        let lease = Lease(id: UUID(), engine: baseline)
        state = .preparing(lease)
        return lease
    }

    public func didStart(_ lease: Lease) throws {
        guard case .preparing(let current) = state else { throw Failure.invalidTransition }
        guard current == lease else { throw Failure.staleLease }
        state = .running(lease)
    }

    /// Caller must stop the process and restore the baseline before acknowledging recovery.
    public func didFail(_ lease: Lease) throws {
        switch state {
        case .preparing(let current), .running(let current):
            guard current == lease else { throw Failure.staleLease }
            state = .rollbackRequired(lease)
        default: throw Failure.invalidTransition
        }
    }

    public func didExit(_ lease: Lease, processStopped: Bool) throws {
        guard case .running(let current) = state else { throw Failure.invalidTransition }
        guard current == lease else { throw Failure.staleLease }
        guard processStopped else { throw Failure.invalidTransition }
        state = .idle
    }

    public func acknowledgeRollback(_ lease: Lease, restored: Key, processStopped: Bool) throws {
        guard case .rollbackRequired(let current) = state else { throw Failure.invalidTransition }
        guard current == lease else { throw Failure.staleLease }
        guard restored == baseline else { throw Failure.baselineMismatch }
        guard processStopped else { throw Failure.invalidTransition }
        state = .idle
    }
}
