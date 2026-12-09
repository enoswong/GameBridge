// SPDX-License-Identifier: GPL-3.0-or-later
import XCTest
@testable import GameBridgeCore

@MainActor private final class LifecycleFixture: MadeiraRuntimeBridge {
    var state = MadeiraProcessState(wineRunning: false, serverRunning: false, launchPending: false)
    var afterStart: [MadeiraProcessState] = []
    var afterStop: [MadeiraProcessState] = []
    private var observations: [MadeiraProcessState] = []
    var startRequests = 0
    var stopRequests = 0

    func requestSteam() async throws {
        startRequests += 1
        observations = afterStart
    }

    func requestStop() async throws {
        stopRequests += 1
        observations = afterStop
    }

    func observe() throws -> MadeiraProcessState {
        if !observations.isEmpty { state = observations.removeFirst() }
        return state
    }
}

final class MadeiraProcessControlTests: XCTestCase {
    private let key = LocalEngineSelection.Key(engine: "fixture", revision: "1", profile: "stable")

    @MainActor func testRequestAloneDoesNotConfirmStart() async throws {
        let bridge = LifecycleFixture()
        bridge.afterStart = [.init(wineRunning: false, serverRunning: false, launchPending: true)]
        let control = MadeiraProcessControl(baseline: key, runtime: bridge, timeout: .milliseconds(10))
        do {
            try await control.startBaseline(key)
            XCTFail("Unobserved launch accepted")
        } catch MadeiraProcessControl.Failure.startNotObserved {}
        XCTAssertEqual(bridge.startRequests, 1)
        let stopped = try await control.isStopped()
        XCTAssertFalse(stopped)
    }

    @MainActor func testStartAndStopObserveBothFlags() async throws {
        let bridge = LifecycleFixture()
        bridge.afterStart = [
            .init(wineRunning: false, serverRunning: true, launchPending: true),
            .init(wineRunning: true, serverRunning: true, launchPending: false)
        ]
        bridge.afterStop = [
            .init(wineRunning: false, serverRunning: true, launchPending: false),
            .init(wineRunning: false, serverRunning: false, launchPending: false)
        ]
        let control = MadeiraProcessControl(baseline: key, runtime: bridge,
                                            timeout: .seconds(1), interval: .milliseconds(1))
        let initiallyStopped = try await control.isStopped()
        XCTAssertTrue(initiallyStopped)
        try await control.startBaseline(key)
        let running = try await control.isStopped()
        XCTAssertFalse(running)
        try await control.stop()
        let stopped = try await control.isStopped()
        XCTAssertTrue(stopped)
        XCTAssertEqual(bridge.stopRequests, 1)
    }

    @MainActor func testStopTimeoutWithServerStillRunning() async throws {
        let bridge = LifecycleFixture()
        bridge.state = .init(wineRunning: false, serverRunning: true, launchPending: false)
        let control = MadeiraProcessControl(baseline: key, runtime: bridge, timeout: .milliseconds(10))
        do {
            try await control.stop()
            XCTFail("Running server accepted as stopped")
        } catch MadeiraProcessControl.Failure.stopNotObserved {}
    }

    @MainActor func testUnavailableRuntimeFailsClosed() async throws {
        let control = MadeiraProcessControl(baseline: key, runtime: UnavailableMadeiraRuntime())
        do {
            _ = try await control.isStopped()
            XCTFail("Missing runtime reported idle")
        } catch MadeiraProcessControl.Failure.runtimeUnavailable {}
    }
}
