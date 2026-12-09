// SPDX-License-Identifier: GPL-3.0-or-later
import XCTest
@testable import GameBridgeCore

final class LocalEngineSessionTests: XCTestCase {
    private let baseline = LocalEngineSelection.Key(engine: "local", revision: "1", profile: "stable")
    private let candidate = LocalEngineSelection.Key(engine: "local", revision: "2", profile: "test")

    func testCandidateCannotActivate() async throws {
        let session = LocalEngineSession(baseline: baseline)
        let decision = LocalEngineSelection.Decision(selected: candidate, reason: .fasterVerifiedCandidate)
        do {
            _ = try await session.reserve(decision: decision)
            XCTFail("Candidate accepted")
        } catch LocalEngineSession.Failure.unverifiedBaseline {}
        let state = await session.state
        XCTAssertEqual(state, .idle)
    }

    func testFailureBlocksUntilStoppedAndRestored() async throws {
        let session = LocalEngineSession(baseline: baseline)
        let decision = LocalEngineSelection.Decision(selected: baseline, reason: .verifiedBaseline)
        let lease = try await session.reserve(decision: decision)
        try await session.didStart(lease)
        try await session.didFail(lease)
        do {
            _ = try await session.reserve(decision: decision)
            XCTFail("Concurrent lease accepted")
        } catch LocalEngineSession.Failure.busy {}
        do {
            try await session.acknowledgeRollback(lease, restored: candidate, processStopped: true)
            XCTFail("Wrong engine accepted")
        } catch LocalEngineSession.Failure.baselineMismatch {}
        do {
            try await session.acknowledgeRollback(lease, restored: baseline, processStopped: false)
            XCTFail("Running process accepted")
        } catch LocalEngineSession.Failure.invalidTransition {}
        try await session.acknowledgeRollback(lease, restored: baseline, processStopped: true)
        let next = try await session.reserve(decision: decision)
        XCTAssertNotEqual(next.id, lease.id)
        do {
            try await session.didStart(lease)
            XCTFail("Stale lease accepted")
        } catch LocalEngineSession.Failure.staleLease {}
        try await session.didStart(next)
        try await session.didExit(next, processStopped: true)
        let state = await session.state
        XCTAssertEqual(state, .idle)
    }
}
