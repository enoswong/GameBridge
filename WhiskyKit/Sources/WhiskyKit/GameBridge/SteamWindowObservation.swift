// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
#if os(macOS)
import CoreGraphics
#endif

public enum SteamWindowVisibility: String, Codable, Sendable {
    case visible, notVisible, unknown

    var eventKind: String {
        switch self {
        case .visible: return "steamWindowVisible"
        case .notVisible: return "steamWindowNotVisible"
        case .unknown: return "steamWindowUnknown"
        }
    }
}

struct SteamWindowSample: Sendable {
    let ownerPID: Int32
    let onScreen: Bool
    let width: Double
    let height: Double
    let layer: Int
    let alpha: Double
}

/// A candidate window is not proof of a Steam main window, login, or gameplay.
enum SteamWindowObservation {
    static func classify(_ windows: [SteamWindowSample]?, sessionPIDs: Set<Int32>,
                         excludedPID: Int32) -> SteamWindowVisibility {
        guard let windows, !sessionPIDs.isEmpty else { return .unknown }
        let visible = windows.contains {
            sessionPIDs.contains($0.ownerPID) && $0.ownerPID != excludedPID &&
                $0.onScreen && $0.layer == 0 && $0.alpha > 0 &&
                $0.width.isFinite && $0.height.isFinite && $0.width >= 100 && $0.height >= 100
        }
        return visible ? .visible : .notVisible
    }

    static func observe(clientPID: Int32) -> SteamWindowVisibility {
        #if os(macOS)
        guard let pids = sessionProcesses(clientPID: clientPID),
              let windows = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements],
                                                      kCGNullWindowID) as? [[String: Any]] else { return .unknown }
        let samples = windows.compactMap { item -> SteamWindowSample? in
            guard let pid = item[kCGWindowOwnerPID as String] as? NSNumber,
                  let bounds = item[kCGWindowBounds as String] as? [String: Any],
                  let width = bounds["Width"] as? NSNumber, let height = bounds["Height"] as? NSNumber,
                  let layer = item[kCGWindowLayer as String] as? NSNumber,
                  let alpha = item[kCGWindowAlpha as String] as? NSNumber else { return nil }
            return SteamWindowSample(ownerPID: pid.int32Value,
                onScreen: (item[kCGWindowIsOnscreen as String] as? NSNumber)?.boolValue ?? false,
                width: width.doubleValue, height: height.doubleValue,
                layer: layer.intValue, alpha: alpha.doubleValue)
        }
        // Do not infer absence when a relevant window's geometry could not be read.
        let relevant = windows.filter {
            guard let pid = $0[kCGWindowOwnerPID as String] as? NSNumber else { return false }
            return pids.contains(pid.int32Value)
        }
        guard relevant.count == samples.filter({ pids.contains($0.ownerPID) }).count else { return .unknown }
        return classify(samples, sessionPIDs: pids, excludedPID: ProcessInfo.processInfo.processIdentifier)
        #else
        return .unknown
        #endif
    }

    static func observeSteamWindows(
        process: Process, sessionID: UUID, control: @escaping @Sendable (RunnerControlEvent) -> Void
    ) -> Task<SteamWindowSummary, Never> {
        Task.detached(priority: .utility) {
            var summary = SteamWindowSummary()
            var previous: SteamWindowVisibility?
            while !Task.isCancelled, process.isRunning {
                let visibility = observe(clientPID: process.processIdentifier)
                guard !Task.isCancelled, process.isRunning else { break }
                summary.record(visibility)
                if visibility != previous {
                    control(RunnerControlEvent(sessionID: sessionID, kind: visibility.eventKind,
                                               processID: process.processIdentifier, exitStatus: nil))
                    previous = visibility
                }
                do { try await Task.sleep(for: .seconds(3)) } catch { break }
            }
            return summary
        }
    }

    #if os(macOS)
    // Scope to the actual launched Wine PID and its current descendants, not global owner names.
    // A reparented process cannot be reliably attributed by this observation.
    private static func sessionProcesses(clientPID: Int32) -> Set<Int32>? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/ps")
        process.arguments = ["-axo", "pid=,ppid="]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0, data.count <= 2 * 1024 * 1024,
              let output = String(data: data, encoding: .utf8) else { return nil }
        var children: [Int32: [Int32]] = [:]
        var found = false
        for line in output.split(separator: "\n") {
            let fields = line.split(whereSeparator: { $0.isWhitespace })
            guard fields.count == 2, let pid = Int32(fields[0]), let parent = Int32(fields[1]) else { return nil }
            if pid == clientPID { found = true }
            children[parent, default: []].append(pid)
        }
        guard found else { return nil }
        var seen: Set<Int32> = [clientPID]
        var pending = [clientPID]
        while let parent = pending.popLast() {
            for child in children[parent] ?? [] where seen.insert(child).inserted {
                pending.append(child)
            }
        }
        return seen
    }
    #endif
}
