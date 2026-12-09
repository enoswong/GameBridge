// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

/// Concrete ContentView binding. Native process observations are injected by Madeira.
@MainActor final class GameBridgeContentRuntime: MadeiraRuntimeBridge {
    enum Failure: LocalizedError {
        case launchRefused, stopEntryUnavailable, cancellationNotObserved

        var errorDescription: String? {
            switch self {
            case .launchRefused: return "Madeira refused the Steam launch request."
            case .stopEntryUnavailable: return "No verified stop entry for active Wine or a handed-off launch."
            case .cancellationNotObserved: return "Steam preparation cancellation did not reach idle."
            }
        }
    }

    private let openSteam: @MainActor () throws -> Void
    private let pending: @MainActor () -> Bool
    private let wineRunning: @MainActor () -> Bool
    private let serverRunning: @MainActor () -> Bool
    private let cancelPreparation: @MainActor () -> Bool
    var cancellationTimeout: Duration = .seconds(5)

    init(openSteam: @escaping @MainActor () throws -> Void, pending: @escaping @MainActor () -> Bool,
         wineRunning: @escaping @MainActor () -> Bool, serverRunning: @escaping @MainActor () -> Bool,
         cancelPreparation: @escaping @MainActor () -> Bool) {
        self.openSteam = openSteam
        self.pending = pending
        self.wineRunning = wineRunning
        self.serverRunning = serverRunning
        self.cancelPreparation = cancelPreparation
    }

    func requestSteam() async throws { try openSteam() }

    func requestStop() async throws {
        let initial = try observe()
        guard !initial.wineRunning, !initial.serverRunning else { throw Failure.stopEntryUnavailable }
        if initial.idle { return }
        guard cancelPreparation() else { throw Failure.stopEntryUnavailable }
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: cancellationTimeout)
        while true {
            try Task.checkCancellation()
            let state = try observe()
            guard !state.wineRunning, !state.serverRunning else { throw Failure.stopEntryUnavailable }
            if state.idle { return }
            guard clock.now < deadline else { throw Failure.cancellationNotObserved }
            try await clock.sleep(until: min(deadline, clock.now.advanced(by: .milliseconds(50))))
        }
    }

    func observe() throws -> MadeiraProcessState {
        MadeiraProcessState(wineRunning: wineRunning(), serverRunning: serverRunning(), launchPending: pending())
    }
}
