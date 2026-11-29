// SPDX-License-Identifier: GPL-3.0-or-later
// Compact table-like fixture assertions keep the policy cases readable.
import XCTest
@testable import GameBridgeCore

final class LocalEngineSelectionTests: XCTestCase {
    typealias Policy = LocalEngineSelection
    let base = Policy.Key(engine: "madeira", revision: "a", profile: "dxmt")
    let fast = Policy.Key(engine: "proton-port", revision: "b", profile: "metal")
    func context(_ gameBuild: String = "1") -> Policy.Context {
        .init(platform: .iPhone, device: "iPhone17", osBuild: "27.3", appBuild: "app1", game: "test",
              gameBuild: gameBuild, scenario: "scene", quality: "720p", conditions: "unplugged",
              architecture: .x64, graphics: .d3d11)
    }
    func engine(_ key: Policy.Key, ready: Bool = true, local: Bool = true,
                platform: Policy.Platform = .iPhone) -> Policy.Engine {
        .init(key: key, platform: platform, architectures: [.x64], graphics: [.d3d11], local: local,
              ready: ready, authorized: true, jitReady: true, requiredFeaturesVerified: true)
    }
    func report(_ key: Policy.Key, fps: Double = 40, p95: Double = 30, memory: Double = 1000,
                stable: Bool = true, count: Int = 4, sameID: Bool = false, gameBuild: String = "1") -> Policy.Evidence {
        .init(key: key, context: context(gameBuild), runs: (0..<count).map { index in
            .init(id: sameID ? "same" : "\(index)", cold: index == 0, seconds: 1800, shownFPS: fps, p95ms: p95,
                  peakMiB: memory, playable: true, stable: stable, authorized: true,
                  inputAudioSaveOK: true, thermalOK: true)
        })
    }
    func choose(_ reports: [Policy.Evidence], _ engines: [Policy.Engine]? = nil) -> Policy.Decision {
        Policy.select(context: context(), baseline: base, engines: engines ?? [engine(base), engine(fast)],
                 evidence: reports, minimumFPS: 30, memoryBudgetMiB: 4000)
    }
    func testFasterCandidate() {
        XCTAssertEqual(choose([report(base), report(fast, fps: 48)]).selected, fast)
    }

    func testLowerP95Candidate() {
        XCTAssertEqual(choose([report(base), report(fast, p95: 24)]).selected, fast)
    }

    func testNoBaseline() {
        XCTAssertNil(choose([report(fast, fps: 100)]).selected)
    }

    func testNoEvidence() {
        XCTAssertNil(choose([]).selected)
    }

    func testSmallGain() {
        XCTAssertEqual(choose([report(base), report(fast, fps: 42)]).selected, base)
    }

    func testFrameTimeRegression() {
        XCTAssertEqual(choose([report(base), report(fast, fps: 60, p95: 40)]).selected, base)
    }

    func testMemoryRegression() {
        XCTAssertEqual(choose([report(base), report(fast, fps: 60, memory: 1200)]).selected, base)
    }

    func testUnstable() {
        XCTAssertEqual(choose([report(base), report(fast, fps: 60, stable: false)]).selected, base)
    }

    func testInsufficientRepeats() {
        XCTAssertEqual(choose([report(base), report(fast, fps: 60, count: 3)]).selected, base)
    }

    func testDuplicateRuns() {
        XCTAssertEqual(choose([report(base), report(fast, fps: 60, sameID: true)]).selected, base)
    }

    func testWrongGameBuild() {
        XCTAssertEqual(choose([report(base), report(fast, fps: 60, gameBuild: "2")]).selected, base)
    }

    func testResearchUnavailable() {
        XCTAssertEqual(choose([report(base), report(fast, fps: 60)],
                               [engine(base), engine(fast, ready: false)]).selected,
                       base)
    }

    func testRemoteEngine() {
        XCTAssertEqual(choose([report(base), report(fast, fps: 60)],
                               [engine(base), engine(fast, local: false)]).selected,
                       base)
    }

    func testMacEvidenceNotiPhone() {
        XCTAssertEqual(choose([report(base), report(fast, fps: 60)],
                               [engine(base), engine(fast, platform: .mac)]).selected,
                       base)
    }

    func testNonfinite() {
        XCTAssertEqual(choose([report(base), report(fast, fps: .infinity)]).selected, base)
    }

    func testAmbiguousEngine() {
        XCTAssertEqual(choose([report(base), report(fast, fps: 60)],
                               [engine(base), engine(fast), engine(fast)]).selected,
                       base)
    }

    func testAmbiguousReport() {
        XCTAssertEqual(choose([report(base), report(fast, fps: 60), report(fast, fps: 60)]).selected, base)
    }
}
