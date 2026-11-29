// SPDX-License-Identifier: GPL-3.0-or-later
// Pure policy: numeric comparisons and bounded candidate evaluation intentionally stay together.
// swiftlint:disable line_length function_parameter_count function_body_length cyclomatic_complexity
import Foundation

// Policy only. The trusted platform adapter must supply real local capabilities and evidence.
// No executable paths, commands, credentials or engine activation are part of this contract.
public enum LocalEngineSelection {
    public enum Platform: String, Codable, Sendable { case iPhone, iPad, mac }
    public enum Architecture: String, Codable, Sendable { case x86, x64, arm64 }
    public enum Graphics: String, Codable, Sendable { case d3d9, d3d11, d3d12, openGL, vulkan }
    public struct Key: Hashable, Codable, Sendable {
        public let engine, revision, profile: String
        public init(engine: String, revision: String, profile: String) {
            self.engine = engine
            self.revision = revision
            self.profile = profile
        }
    }
    public struct Context: Equatable, Codable, Sendable {
        public let platform: Platform
        public let device, osBuild, appBuild, game, gameBuild, scenario, quality, conditions: String
        public let architecture: Architecture
        public let graphics: Graphics
        public init(platform: Platform, device: String, osBuild: String, appBuild: String, game: String,
                    gameBuild: String, scenario: String, quality: String, conditions: String,
                    architecture: Architecture, graphics: Graphics) {
            self.platform = platform
            self.device = device
            self.osBuild = osBuild
            self.appBuild = appBuild
            self.game = game
            self.gameBuild = gameBuild
            self.scenario = scenario
            self.quality = quality
            self.conditions = conditions
            self.architecture = architecture
            self.graphics = graphics
        }
        fileprivate var valid: Bool {
            [device, osBuild, appBuild, game, gameBuild, scenario, quality, conditions].allSatisfy { !$0.isEmpty }
        }
    }
    public struct Engine: Codable, Sendable {
        public let key: Key
        public let platform: Platform
        public let architectures: Set<Architecture>
        public let graphics: Set<Graphics>
        public let local, ready, authorized, jitReady, requiredFeaturesVerified: Bool
        public init(key: Key, platform: Platform, architectures: Set<Architecture>, graphics: Set<Graphics>,
                    local: Bool, ready: Bool, authorized: Bool, jitReady: Bool, requiredFeaturesVerified: Bool) {
            self.key = key
            self.platform = platform
            self.architectures = architectures
            self.graphics = graphics
            self.local = local
            self.ready = ready
            self.authorized = authorized
            self.jitReady = jitReady
            self.requiredFeaturesVerified = requiredFeaturesVerified
        }
    }
    public struct Run: Codable, Sendable {
        public let id: String
        public let cold: Bool
        public let seconds, shownFPS, p95ms, peakMiB: Double
        public let playable, stable, authorized, inputAudioSaveOK, thermalOK: Bool
        public init(id: String, cold: Bool, seconds: Double, shownFPS: Double, p95ms: Double, peakMiB: Double,
                    playable: Bool, stable: Bool, authorized: Bool, inputAudioSaveOK: Bool, thermalOK: Bool) {
            self.id = id
            self.cold = cold
            self.seconds = seconds
            self.shownFPS = shownFPS
            self.p95ms = p95ms
            self.peakMiB = peakMiB
            self.playable = playable
            self.stable = stable
            self.authorized = authorized
            self.inputAudioSaveOK = inputAudioSaveOK
            self.thermalOK = thermalOK
        }
    }
    public struct Evidence: Codable, Sendable {
        public let key: Key
        public let context: Context
        public let runs: [Run]
        public init(key: Key, context: Context, runs: [Run]) {
            self.key = key
            self.context = context
            self.runs = runs
        }
    }
    public enum Reason: String, Codable, Sendable { case verifiedBaseline, fasterVerifiedCandidate, noVerifiedBaseline }
    public struct Decision: Equatable, Codable, Sendable {
        public let selected: Key?
        public let reason: Reason
    }
    private struct Metrics {
        let fps, p95, memory: Double
    }
    private static func median(_ values: [Double]) -> Double {
        let sorted = values.sorted()
        let middle = sorted.count / 2
        return sorted.count % 2 == 0 ? sorted[middle - 1] / 2 + sorted[middle] / 2 : sorted[middle]
    }
    private static func metrics(_ evidence: Evidence, floor: Double, budget: Double) -> Metrics? {
        let runs = evidence.runs
        guard (4...32).contains(runs.count), Set(runs.map(\.id)).count == runs.count,
              runs.filter(\.cold).count == 1, runs.filter({ !$0.cold }).count >= 3,
              runs.allSatisfy({ run in
                  !run.id.isEmpty && run.seconds.isFinite && run.seconds >= 1800 &&
                  run.shownFPS.isFinite && run.shownFPS >= floor && run.shownFPS <= 1000 &&
                  run.p95ms.isFinite && run.p95ms > 0 && run.peakMiB.isFinite &&
                  run.peakMiB > 0 && run.peakMiB <= budget && run.playable && run.stable &&
                  run.authorized && run.inputAudioSaveOK && run.thermalOK
              }) else { return nil }
        let warm = runs.filter { !$0.cold }
        guard let peak = runs.map(\.peakMiB).max() else { return nil }
        return Metrics(fps: median(warm.map(\.shownFPS)), p95: median(warm.map(\.p95ms)),
                       memory: peak)
    }
    /// Only a measured baseline or a measured improvement can be selected automatically.
    /// A missing baseline is not permission to launch an experimental engine.
    public static func select(context: Context, baseline: Key, engines: [Engine], evidence: [Evidence],
                              minimumFPS: Double, memoryBudgetMiB: Double) -> Decision {
        let unknown = Decision(selected: nil, reason: .noVerifiedBaseline)
        guard context.valid, minimumFPS.isFinite, minimumFPS > 0, memoryBudgetMiB.isFinite,
              memoryBudgetMiB > 0, engines.count <= 64, evidence.count <= 64 else { return unknown }
        func qualified(_ key: Key) -> Metrics? {
            guard !key.engine.isEmpty, !key.revision.isEmpty, !key.profile.isEmpty else { return nil }
            let matching = engines.filter { $0.key == key }
            guard matching.count == 1, let engine = matching.first, engine.platform == context.platform,
                  engine.architectures.contains(context.architecture), engine.graphics.contains(context.graphics),
                  engine.local, engine.ready, engine.authorized, engine.jitReady, engine.requiredFeaturesVerified else { return nil }
            let reports = evidence.filter { $0.key == key && $0.context == context }
            guard reports.count == 1, let report = reports.first else { return nil }
            return metrics(report, floor: minimumFPS, budget: memoryBudgetMiB)
        }
        guard let original = qualified(baseline) else { return unknown }
        let candidates = engines.filter { $0.key != baseline }.compactMap { engine -> (Key, Metrics)? in
            guard let result = qualified(engine.key), result.memory <= original.memory * 1.10,
                  result.fps >= original.fps * 0.95, result.p95 <= original.p95 * 1.05,
                  result.fps >= original.fps * 1.10 || result.p95 <= original.p95 * 0.85 else { return nil }
            return (engine.key, result)
        }.sorted { left, right in
            if left.1.fps != right.1.fps { return left.1.fps > right.1.fps }
            if left.1.p95 != right.1.p95 { return left.1.p95 < right.1.p95 }
            if left.1.memory != right.1.memory { return left.1.memory < right.1.memory }
            if left.0.engine != right.0.engine { return left.0.engine < right.0.engine }
            if left.0.revision != right.0.revision { return left.0.revision < right.0.revision }
            return left.0.profile < right.0.profile
        }
        if let winner = candidates.first { return Decision(selected: winner.0, reason: .fasterVerifiedCandidate) }
        return Decision(selected: baseline, reason: .verifiedBaseline)
    }
}
