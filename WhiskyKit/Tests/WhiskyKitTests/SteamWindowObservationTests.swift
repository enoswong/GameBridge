// SPDX-License-Identifier: GPL-3.0-or-later
import XCTest
@testable import WhiskyKit

final class SteamWindowObservationTests: XCTestCase {
    private func sample(owner: Int32 = 123, onScreen: Bool = true,
                        width: Double = 500, height: Double = 500) -> SteamWindowSample {
        SteamWindowSample(ownerPID: owner, onScreen: onScreen, width: width, height: height, layer: 0, alpha: 1)
    }

    func testOffscreenWineWindowIsNotVisible() {
        XCTAssertEqual(SteamWindowObservation.classify(
            [sample(onScreen: false)], sessionPIDs: [123], excludedPID: 456), .notVisible)
    }

    func testOnscreenSessionWindowIsVisible() {
        XCTAssertEqual(SteamWindowObservation.classify(
            [sample()], sessionPIDs: [123], excludedPID: 456), .visible)
    }

    func testGameBridgeAndOtherSessionWindowsAreExcluded() {
        XCTAssertEqual(SteamWindowObservation.classify(
            [sample(owner: 456), sample(owner: 789)], sessionPIDs: [123, 456], excludedPID: 456), .notVisible)
    }

    func testUnavailableObservationIsUnknown() {
        XCTAssertEqual(SteamWindowObservation.classify(nil, sessionPIDs: [123], excludedPID: 456), .unknown)
        XCTAssertEqual(SteamWindowObservation.classify([], sessionPIDs: [], excludedPID: 456), .unknown)
    }

    func testTinyWindowDoesNotCount() {
        XCTAssertEqual(SteamWindowObservation.classify(
            [sample(width: 1)], sessionPIDs: [123], excludedPID: 456), .notVisible)
    }
}
