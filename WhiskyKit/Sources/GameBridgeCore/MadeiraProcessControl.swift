// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

/// Main-actor boundary for the actual Madeira ContentView and Wine bridge.
/// requestSteam must invoke gameBridgeOpenSteam (which prepares the desktop
/// bootstrap and calls launchLibraryEntry). Returning only acknowledges a request.
@MainActor public protocol MadeiraRuntimeBridge: Sendable {
    func requestSteam() async throws
    func requestStop() async throws
    func observe() throws -> MadeiraProcessState
}

public struct MadeiraProcessState: Sendable {
    public let wineRunning: Bool
    public let serverRunning: Bool
    /// Includes outstanding preparation, JIT and launch requests.
    public let launchPending: Bool

    public init(wineRunning: Bool, serverRunning: Bool, launchPending: Bool) {
        self.wineRunning = wineRunning
        self.serverRunning = serverRunning
        self.launchPending = launchPending
    }

    public var idle: Bool { !wineRunning && !serverRunning && !launchPending }
}

/// Unlinked portable builds must fail closed, including status queries.
public struct UnavailableMadeiraRuntime: MadeiraRuntimeBridge {
    public init() {}
    public func requestSteam() async throws { throw MadeiraProcessControl.Failure.runtimeUnavailable }
    public func requestStop() async throws { throw MadeiraProcessControl.Failure.runtimeUnavailable }
    public func observe() throws -> MadeiraProcessState { throw MadeiraProcessControl.Failure.runtimeUnavailable }
}

/// A bounded observation adapter, not a Steam readiness or gameplay assertion.
/// Compose with ResearchRollbackProcessControl for actual file recovery.
public actor MadeiraProcessControl: LocalEngineProcessControl, ResearchIdleObservation {
    public enum Failure: Error {
        case runtimeUnavailable, wrongBaseline, busy, notIdle, startNotObserved, stopNotObserved, rollbackUnavailable
    }

    private let baseline: LocalEngineSelection.Key
    private nonisolated let runtime: any MadeiraRuntimeBridge
    private let timeout: Duration
    private let interval: Duration
    private var busy = false

    public init(baseline: LocalEngineSelection.Key, runtime: any MadeiraRuntimeBridge,
                timeout: Duration = .seconds(120), interval: Duration = .milliseconds(100)) {
        self.baseline = baseline
        self.runtime = runtime
        self.timeout = timeout
        self.interval = max(interval, .milliseconds(1))
    }

    public func startBaseline(_ key: LocalEngineSelection.Key) async throws {
        guard key == baseline else { throw Failure.wrongBaseline }
        guard !busy else { throw Failure.busy }
        busy = true
        defer { busy = false }
        guard try await runtime.observe().idle else { throw Failure.notIdle }
        try Task.checkCancellation()
        try await runtime.requestSteam()
        try await waitForState(starting: true)
    }

    public func stop() async throws {
        guard !busy else { throw Failure.busy }
        busy = true
        defer { busy = false }
        if try await runtime.observe().idle { return }
        try await runtime.requestStop()
        try await waitForState(starting: false)
    }

    private func waitForState(starting: Bool) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        while true {
            try Task.checkCancellation()
            let state = try await runtime.observe()
            try Task.checkCancellation()
            if starting ? (state.wineRunning && state.serverRunning && !state.launchPending) : state.idle {
                return
            }
            guard clock.now < deadline else {
                throw starting ? Failure.startNotObserved : Failure.stopNotObserved
            }
            try await clock.sleep(until: min(deadline, clock.now.advanced(by: interval)))
        }
    }

    @MainActor
    func researchIsStopped() throws -> Bool {
        try runtime.observe().idle
    }

    public func isStopped() async throws -> Bool {
        try await runtime.observe().idle
    }

    public func restoreBaseline(_ key: LocalEngineSelection.Key) async throws {
        throw Failure.rollbackUnavailable
    }

    public func verifyBaseline(_ key: LocalEngineSelection.Key) async throws -> Bool {
        throw Failure.rollbackUnavailable
    }
}
