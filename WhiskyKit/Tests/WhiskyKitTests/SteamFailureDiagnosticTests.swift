// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import XCTest
@testable import WhiskyKit

final class SteamFailureDiagnosticTests: XCTestCase {
    private let steamPath = "Steam/Steam.exe"

    func testHistoricalDumpsHaveNoInventedExitCodeOrSession() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let dumps = root.appending(path: "Steam/dumps")
        try FileManager.default.createDirectory(at: dumps, withIntermediateDirectories: true)
        let assertion = "Assertion Failed: CSteamEngine::BMainLoop appears to have stalled "
            + "> 15 seconds without event signalled"
        let fatal = "Assert( fatal stalled cross-thread pipe. )"
        for (name, text) in [("assert_steam.exe.dmp", assertion), ("crash_steam.exe.dmp", fatal)] {
            let bytes = Data([0, 255]) + Data(text.utf8) + Data([0])
            try bytes.write(to: dumps.appending(path: name))
        }
        let diagnostic = SteamFailureDiagnostic.inspect(prefix: root, steamRelativePath: steamPath, result: nil)
        XCTAssertNil(diagnostic.exitStatus)
        XCTAssertNil(diagnostic.result)
        XCTAssertTrue(diagnostic.scanComplete)
        XCTAssertEqual(diagnostic.dumps.map(\.name), ["assert_steam.exe.dmp", "crash_steam.exe.dmp"])
        XCTAssertEqual(diagnostic.dumps.compactMap(\.assertion), [assertion, fatal])
    }

    func testOversizeAndLinkedDumpContentsAreNotRead() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let dumps = root.appending(path: "Steam/dumps")
        try FileManager.default.createDirectory(at: dumps, withIntermediateDirectories: true)
        let large = dumps.appending(path: "assert_large.dmp")
        let text = Data("Assertion Failed: not for display".utf8)
        try (text + Data(count: SteamFailureDiagnostic.maximumDumpBytes)).write(to: large)
        let outside = root.appending(path: "outside")
        try text.write(to: outside)
        let link = dumps.appending(path: "crash_link.dmp")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside)
        let result = SteamLaunchResult(sessionID: UUID(), exitStatus: 42, endedAt: Date(),
                                       newDumpNames: [large.lastPathComponent, link.lastPathComponent],
                                       dumpScanComplete: true)
        let diagnostic = SteamFailureDiagnostic.inspect(prefix: root, steamRelativePath: steamPath, result: result)
        XCTAssertEqual(diagnostic.exitStatus, 42)
        XCTAssertEqual(diagnostic.dumps.count, 2)
        XCTAssertTrue(diagnostic.dumps.allSatisfy { $0.assertion == nil })
        let historical = SteamFailureDiagnostic.inspect(prefix: root, steamRelativePath: steamPath, result: nil)
        XCTAssertEqual(historical.dumps.map(\.name), [large.lastPathComponent])
        XCTAssertEqual(try Data(contentsOf: outside), text)
    }

    func testRecordedSessionOnlyShowsItsNamesAndBoundsText() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let dumps = root.appending(path: "Steam/dumps")
        try FileManager.default.createDirectory(at: dumps, withIntermediateDirectories: true)
        let text = "Assertion Failed: " + String(repeating: "x", count: 800)
        for name in ["assert_old.dmp", "assert_new.dmp"] {
            try Data(text.utf8).write(to: dumps.appending(path: name))
        }
        let result = SteamLaunchResult(sessionID: UUID(), exitStatus: 42, endedAt: Date(),
                                       newDumpNames: ["assert_new.dmp"], dumpScanComplete: true)
        let diagnostic = SteamFailureDiagnostic.inspect(prefix: root, steamRelativePath: steamPath, result: result)
        XCTAssertEqual(diagnostic.result, result)
        XCTAssertEqual(diagnostic.dumps.map(\.name), ["assert_new.dmp"])
        XCTAssertEqual(diagnostic.dumps.first?.assertion, String(text.prefix(512)))
        XCTAssertNil(SteamFailureDiagnostic.extractAssertion(Data("ordinary binary text".utf8)))
    }
}
