// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

enum SteamLaunchCompletion {
    struct Context: Sendable {
        let sessionID: UUID
        let environment: RuntimeEnvironment
        let steamPath: String
        let before: SteamDumpSnapshot
        let windows: SteamWindowSummaryStore
    }

    static func run(
        context: Context,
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
            if let termination = await context.windows.termination {
                do {
                    try await persist(context: context, termination: termination, recordResult: recordResult, log: log)
                } catch {
                    log("[GameBridge] Failed to save Steam exit diagnostics: " + error.localizedDescription + "\n")
                }
            }
            throw error
        }
        guard let termination = await context.windows.termination else {
            throw RuntimeError.io("Steam session ended without a terminated event")
        }
        try await persist(context: context, termination: termination, recordResult: recordResult, log: log)
        guard status == 0 else { throw RuntimeError.io("Windows Steam exited with status \(status)") }
    }

    private static func persist(
        context: Context, termination: SteamWindowSummaryStore.Termination,
        recordResult: @Sendable (SteamLaunchResult) async throws -> Void, log: @Sendable (String) -> Void
    ) async throws {
        let after = SteamDumpSnapshot.capture(prefix: context.environment.prefix, steamRelativePath: context.steamPath)
        let result = context.before.result(sessionID: context.sessionID, exitStatus: termination.status,
                                           endedAt: termination.endedAt,
                                   after: after, windowObservation: termination.summary)
        log("[GameBridge] Steam session \(context.sessionID) exited with status \(termination.status).\n")
        for name in result.newDumpNames { log("[GameBridge] New Steam dump: " + name + "\n") }
        if !result.dumpScanComplete { log("[GameBridge] Steam dump comparison unavailable.\n") }
        try await recordResult(result)
    }
}
