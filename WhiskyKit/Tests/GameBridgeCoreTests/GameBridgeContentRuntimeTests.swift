// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import CryptoKit
import XCTest
@testable import GameBridgeCore

@MainActor private final class PreparationFixture {
    var task: Task<Void, Never>?
    var preparing = false
    var wineRunning = false
    var serverRunning = false
    var cancelRequests = 0
    var launches = 0

    func start() {
        preparing = true
        task = Task { @MainActor in
            defer {
                task = nil
                preparing = false
            }
            do {
                try await Task.sleep(for: .seconds(60))
                try Task.checkCancellation()
                task = nil
                launches += 1
            } catch {
                // Cancellation never hands off the launch.
            }
        }
    }

    func cancel() -> Bool {
        cancelRequests += 1
        guard let task else { return false }
        task.cancel()
        return true
    }

    func bridge() -> GameBridgeContentRuntime {
        GameBridgeContentRuntime(openSteam: { self.start() }, pending: { self.preparing },
                                 wineRunning: { self.wineRunning }, serverRunning: { self.serverRunning },
                                 cancelPreparation: { self.cancel() })
    }
}

final class GameBridgeContentRuntimeTests: XCTestCase {
    @MainActor func testCancelPreparationDoesNotLaunchOrTouchRollbackFiles() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data().write(to: root.appendingPathComponent(".gamebridge-research-fixture"))
        let names = ["xtajit64.dll", "xtajit.dll"]
        for name in names {
            try Data(name.utf8).write(to: root.appendingPathComponent(name))
        }
        _ = try ResearchFileRollback(root: root).prepare()
        let paths = names + names.map { ".rollback/" + $0 } + [".rollback/journal.json"]
        func hashes() throws -> [String] {
            try paths.map {
                SHA256.hash(data: try Data(contentsOf: root.appendingPathComponent($0))).description
            }
        }
        let before = try hashes()
        let fixture = PreparationFixture()
        let bridge = fixture.bridge()
        try await bridge.requestSteam()
        defer { fixture.task?.cancel() }
        XCTAssertTrue(try bridge.observe().launchPending)
        try await bridge.requestStop()
        XCTAssertTrue(try bridge.observe().idle)
        XCTAssertEqual(fixture.cancelRequests, 1)
        XCTAssertEqual(fixture.launches, 0)
        XCTAssertEqual(try hashes(), before)
    }

    @MainActor func testActiveWineOrServerRefusesCancellation() async throws {
        for (wine, server) in [(true, false), (false, true), (true, true)] {
            let fixture = PreparationFixture()
            fixture.preparing = true
            fixture.wineRunning = wine
            fixture.serverRunning = server
            let bridge = fixture.bridge()
            do {
                try await bridge.requestStop()
                XCTFail("Active Wine accepted as stopped")
            } catch GameBridgeContentRuntime.Failure.stopEntryUnavailable {}
            XCTAssertEqual(fixture.cancelRequests, 0)
        }
    }

    @MainActor func testHandedOffPendingLaunchRefusesCancellation() async throws {
        let fixture = PreparationFixture()
        fixture.preparing = true
        let bridge = fixture.bridge()
        do {
            try await bridge.requestStop()
            XCTFail("Unowned pending launch accepted as cancelled")
        } catch GameBridgeContentRuntime.Failure.stopEntryUnavailable {}
        XCTAssertFalse(try bridge.observe().idle)
    }

    @MainActor func testHandedOffJITWaitFailsClosedAndRetainsJournal() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data().write(to: root.appendingPathComponent(".gamebridge-research-fixture"))
        let journal = root.appendingPathComponent("session.json")
        let key = LocalEngineSelection.Key(engine: "fixture", revision: "1", profile: "stable")
        let record = try JSONEncoder().encode(key)
        try record.write(to: journal)
        for (wine, server) in [(false, false), (true, false), (false, true), (true, true)] {
            let fixture = PreparationFixture()
            // Pending JIT handoff: there is no preparation Task left to cancel.
            fixture.preparing = true
            fixture.wineRunning = wine
            fixture.serverRunning = server
            let bridge = fixture.bridge()
            let block = GameBridgeContentRuntime.jitWaitCancellationBlock(wineRunning: wine, serverRunning: server)
            XCTAssertEqual(block, wine || server ? .activeWine : .withdrawalUnavailable)
            do {
                try await bridge.requestStop()
                XCTFail("Handed-off JIT wait was accepted as cancelled")
            } catch GameBridgeContentRuntime.Failure.stopEntryUnavailable {}
            XCTAssertTrue(try bridge.observe().launchPending)
            XCTAssertFalse(try bridge.observe().idle)
            XCTAssertEqual(fixture.cancelRequests, wine || server ? 0 : 1)
            XCTAssertEqual(fixture.launches, 0)
            XCTAssertEqual(try Data(contentsOf: journal), record)
            XCTAssertEqual(try LocalEngineLaunchCoordinator.recordedBaseline(at: journal), key)
        }
    }

    @MainActor func testWineAppearingDuringCancellationIsNotSuccess() async throws {
        let fixture = PreparationFixture()
        fixture.preparing = true
        let bridge = GameBridgeContentRuntime(
            openSteam: {}, pending: { fixture.preparing },
            wineRunning: { fixture.wineRunning }, serverRunning: { fixture.serverRunning },
            cancelPreparation: {
                fixture.cancelRequests += 1
                fixture.preparing = false
                fixture.wineRunning = true
                return true
            })
        do {
            try await bridge.requestStop()
            XCTFail("Wine activity after cancellation request accepted as idle")
        } catch GameBridgeContentRuntime.Failure.stopEntryUnavailable {}
        XCTAssertEqual(fixture.cancelRequests, 1)
        XCTAssertFalse(try bridge.observe().idle)
    }

    @MainActor func testCancellationTimeoutAndIdleNoOp() async throws {
        let fixture = PreparationFixture()
        try await fixture.bridge().requestStop()
        XCTAssertEqual(fixture.cancelRequests, 0)
        let bridge = GameBridgeContentRuntime(openSteam: {}, pending: { true }, wineRunning: { false },
                                              serverRunning: { false }, cancelPreparation: { true })
        bridge.cancellationTimeout = .milliseconds(10)
        do {
            try await bridge.requestStop()
            XCTFail("Pending preparation accepted as cancelled")
        } catch GameBridgeContentRuntime.Failure.cancellationNotObserved {}
    }
}
