// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

/// Shared by the sidebar and setup views. Refresh never waits for wineserver to exit.
public actor RunningEnvironmentRecovery {
    public static let shared = RunningEnvironmentRecovery()
    private var observing: Set<URL> = []

    public func schedule(root: URL, environments: [RuntimeEnvironment]) {
        let canonical = root.standardizedFileURL.resolvingSymlinksInPath()
        for environment in environments where environment.status == .running {
            let prefix = environment.prefix.standardizedFileURL
            guard observing.insert(prefix).inserted else { continue }
            let id = environment.id
            // A single independent task per prefix survives view refresh and cancellation.
            // confirmIdle waits naturally; never cancel or signal Wine to force recovery.
            Task { await recover(root: canonical, id: id, prefix: prefix) }
        }
    }

    private func recover(root: URL, id: String, prefix: URL) async {
        defer { observing.remove(prefix) }
        guard let coordinator = try? EnvironmentCoordinator(root: root) else { return }
        _ = await coordinator.recoverRunningIfIdle(id: id) { lease in
            let store = try EngineStore(root: root, trustedKeys: [:])
            let engine = try await store.engine(id: lease.environment.binding.engineID)
            try await RuntimeAdapter.confirmIdle(engine: engine, lease: lease)
            return true
        }
    }
}
