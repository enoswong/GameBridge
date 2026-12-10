// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import XCTest
@testable import WhiskyKit

final class SteamWindowSummaryTests: XCTestCase {
    func testSummaryIncludesEverySampleAndVisibleTakesPrecedence() {
        var summary = SteamWindowSummary()
        for sample in [SteamWindowVisibility.notVisible, .notVisible, .unknown, .visible, .notVisible] {
            summary.record(sample)
        }
        XCTAssertEqual(summary.count, 5)
        XCTAssertEqual(summary.first, .notVisible)
        XCTAssertEqual(summary.last, .notVisible)
        XCTAssertTrue(summary.everVisible)
        XCTAssertTrue(summary.everUnknown)
        XCTAssertTrue(summary.diagnosticText.contains("曾偵測到可見候選視窗"))
    }

    func testAbsentUnknownAndEmptyAreDistinct() {
        var summary = SteamWindowSummary()
        XCTAssertEqual(summary.count, 0)
        XCTAssertNil(summary.first)
        XCTAssertNil(summary.last)
        XCTAssertEqual(summary.diagnosticText, "今次 session 視窗觀察：未有觀察。")
        summary.record(.notVisible)
        summary.record(.notVisible)
        XCTAssertEqual(summary.count, 2)
        XCTAssertEqual(summary.diagnosticText, "今次 session 視窗觀察：期間未見可見 Steam 視窗。")
        summary.record(.unknown)
        XCTAssertEqual(summary.diagnosticText, "今次 session 視窗觀察：未能判斷。")
        XCTAssertFalse(summary.everVisible)
    }

    func testLegacyJSONAndNewResultRoundTripHaveDifferentPresentation() throws {
        let legacy = """
        {"sessionID":"00000000-0000-0000-0000-000000000001","exitStatus":42,"endedAt":0,
        "newDumpNames":[],"dumpScanComplete":true}
        """
        let old = try JSONDecoder().decode(SteamLaunchResult.self, from: Data(legacy.utf8))
        XCTAssertNil(old.windowObservation)
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let path = "Steam/Steam.exe"
        for result in [nil, old] {
            let diagnostic = SteamFailureDiagnostic.inspect(prefix: root, steamRelativePath: path, result: result)
            XCTAssertEqual(diagnostic.windowObservationText, "視窗觀察：未有記錄")
        }
        var summary = SteamWindowSummary()
        summary.record(.notVisible)
        let new = SteamLaunchResult(sessionID: old.sessionID, exitStatus: old.exitStatus,
                                    endedAt: old.endedAt, newDumpNames: [], dumpScanComplete: true,
                                    windowObservation: summary)
        let decoded = try JSONDecoder().decode(SteamLaunchResult.self, from: JSONEncoder().encode(new))
        XCTAssertEqual(decoded, new)
        let diagnostic = SteamFailureDiagnostic.inspect(prefix: root, steamRelativePath: path, result: decoded)
        XCTAssertEqual(diagnostic.windowObservationText, summary.diagnosticText)
    }
}
