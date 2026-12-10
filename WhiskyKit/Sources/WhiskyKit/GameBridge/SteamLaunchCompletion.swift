// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

enum SteamLaunchCompletion {
    static func run(
        sessionID: UUID, environment: RuntimeEnvironment, steamPath: String,
        before: SteamDumpSnapshot, windows: SteamWindowSummaryStore,
        recordResult: @Sendable (SteamLaunchResult) async throws -> Void,
        log: @Sendable (String) -> Void,
        operation: () async throws -> Int32
    ) async throws {
        let status: Int32
        do {
            status = try await operation()
        } catch {
            // Only a genuine terminated event can supply an exit code. Preserve the session error
            // even if the diagnostic write itself fails.
            if let termination = await windows.termination {
                do {
                    try await persist(sessionID: sessionID, environment: environment, steamPath: steamPath,
                                      before: before, termination: termination, recordResult: recordResult, log: log)
                } catch {
                    log("[GameBridge] Failed to save Steam exit diagnostics: " + error.localizedDescription + "\n")
                }
            }
            throw error
        }
        guard let termination = await windows.termination else {
            throw RuntimeError.io("Steam session ended without a terminated event")
        }
        try await persist(sessionID: sessionID, environment: environment, steamPath: steamPath,
                          before: before, termination: termination, recordResult: recordResult, log: log)
        guard status == 0 else { throw RuntimeError.io("Windows Steam exited with status \(status)") }
    }

    private static func persist(
        sessionID: UUID, environment: RuntimeEnvironment, steamPath: String,
        before: SteamDumpSnapshot, termination: SteamWindowSummaryStore.Termination,
        recordResult: @Sendable (SteamLaunchResult) async throws -> Void, log: @Sendable (String) -> Void
    ) async throws {
        let after = SteamDumpSnapshot.capture(prefix: environment.prefix, steamRelativePath: steamPath)
        let result = before.result(sessionID: sessionID, exitStatus: termination.status, endedAt: termination.endedAt,
                                   after: after, windowObservation: termination.summary)
        log("[GameBridge] Steam session \(sessionID) exited with status \(termination.status).\n")
        for name in result.newDumpNames { log("[GameBridge] New Steam dump: " + name + "\n") }
        if !result.dumpScanComplete { log("[GameBridge] Steam dump comparison unavailable.\n") }
        try await recordResult(result)
    }
}
