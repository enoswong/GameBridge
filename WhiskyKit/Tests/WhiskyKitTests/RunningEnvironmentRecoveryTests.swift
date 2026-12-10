// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import XCTest
@testable import WhiskyKit

final class RunningEnvironmentRecoveryTests: XCTestCase {
    private let steamPath = "drive_c/Steam/Steam.exe"

    private func running(_ coordinator: EnvironmentCoordinator, withSteam: Bool = true) async throws
        -> RuntimeEnvironment {
        let record = try await coordinator.create(
            name: "interrupted", manifest: RuntimeFixture.manifest(), backend: .dxmt, synchronization: "none")
        let lease = try await coordinator.lease(id: record.id)
        defer { withExtendedLifetime(lease) {} }
        if withSteam {
            let executable = record.prefix.appending(path: steamPath)
            try FileManager.default.createDirectory(
                at: executable.deletingLastPathComponent(), withIntermediateDirectories: true)
            var header = Data(repeating: 0, count: 128)
            header[0] = 0x4d; header[1] = 0x5a; header[0x3c] = 64
            header[64] = 0x50; header[65] = 0x45; header[68] = 0x4c; header[69] = 0x01
            try header.write(to: executable)
            try await coordinator.attachSteam(relativePath: steamPath, lease: lease)
        }
        try await coordinator.markStatus(.running, lease: lease)
        return try await coordinator.environment(id: record.id)
    }

    func testIdleRunningRecordBecomesReadyAndCanAcquireLaunchLease() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let coordinator = try EnvironmentCoordinator(root: root)
        let record = try await running(coordinator)
        let reopened = try EnvironmentCoordinator(root: root)
        let recovered = await reopened.recoverRunningIfIdle(id: record.id) { lease in
            XCTAssertEqual(lease.environment.id, record.id)
            XCTAssertEqual(lease.environment.prefix, record.prefix)
            return true
        }
        XCTAssertTrue(recovered)
        let lease = try await coordinator.lease(id: record.id)
        XCTAssertEqual(lease.environment.status, .ready)
        XCTAssertEqual(lease.environment.steamRelativePath, steamPath)
        _ = try WindowsSteamCommand(prefix: lease.environment.prefix, steamRelativePath: steamPath, appID: nil)
        withExtendedLifetime(lease) {}
    }

    func testIdleRunningRecordWithoutSteamBecomesCreated() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let coordinator = try EnvironmentCoordinator(root: root)
        let record = try await running(coordinator, withSteam: false)
        let recovered = await coordinator.recoverRunningIfIdle(id: record.id) { _ in true }
        XCTAssertTrue(recovered)
        let lease = try await coordinator.lease(id: record.id)
        XCTAssertEqual(lease.environment.status, .created)
        XCTAssertNil(lease.environment.steamRelativePath)
        withExtendedLifetime(lease) {}
    }

    func testActiveOrFailedObservationRetainsRunningRecord() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let coordinator = try EnvironmentCoordinator(root: root)
        let record = try await running(coordinator)
        let active = await coordinator.recoverRunningIfIdle(id: record.id) { _ in false }
        XCTAssertFalse(active)
        let unknown = await coordinator.recoverRunningIfIdle(id: record.id) { _ in
            throw RuntimeError.io("observation unavailable")
        }
        XCTAssertFalse(unknown)
        let persisted = try await coordinator.environment(id: record.id)
        XCTAssertEqual(persisted.status, .running)
        XCTAssertEqual(persisted.steamRelativePath, steamPath)
        do {
            _ = try await coordinator.lease(id: record.id)
            XCTFail("Unconfirmed running environment became launchable")
        } catch {
            XCTAssertEqual(error as? RuntimeError, .environmentBusy)
        }
    }

    func testBusyLeaseSkipsObservationAndDoesNotChangeRecord() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let coordinator = try EnvironmentCoordinator(root: root)
        let record = try await running(coordinator)
        let owner = try await coordinator.recoveryLease(id: record.id)
        defer { withExtendedLifetime(owner) {} }
        let reopened = try EnvironmentCoordinator(root: root)
        let recovered = await reopened.recoverRunningIfIdle(id: record.id) { _ in
            XCTFail("Refresh observed an environment owned by another writer")
            return true
        }
        XCTAssertFalse(recovered)
        let persisted = try await reopened.environment(id: record.id)
        XCTAssertEqual(persisted.status, .running)
    }

    func testRecoveryHoldsLeaseWhileObservingAndRejectsInvalidSteam() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let coordinator = try EnvironmentCoordinator(root: root)
        let record = try await running(coordinator)
        try FileManager.default.removeItem(at: record.prefix.appending(path: steamPath))
        let reopened = try EnvironmentCoordinator(root: root)
        let recovered = await coordinator.recoverRunningIfIdle(id: record.id) { _ in
            do {
                _ = try await reopened.recoveryLease(id: record.id)
                XCTFail("Recovery released its lease during observation")
            } catch {
                XCTAssertEqual(error as? RuntimeError, .environmentBusy)
            }
            return true
        }
        XCTAssertFalse(recovered)
        let persisted = try await coordinator.environment(id: record.id)
        XCTAssertEqual(persisted.status, .running)
    }

    func testNeedsAttentionExplicitRecoveryRequiresIdleAndAllowsRetry() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let coordinator = try EnvironmentCoordinator(root: root)
        let record = try await running(coordinator)
        var owner: EnvironmentLease? = try await coordinator.recoveryLease(id: record.id)
        try await coordinator.markStatus(.needsAttention, lease: XCTUnwrap(owner))
        owner = nil
        do {
            _ = try await coordinator.recoverEnvironment(id: record.id) { _ in
                throw RuntimeError.io("idle not confirmed")
            }
            XCTFail("Unconfirmed environment recovered")
        } catch { XCTAssertEqual(error as? RuntimeError, .io("idle not confirmed")) }
        let failed = try await coordinator.environment(id: record.id)
        XCTAssertEqual(failed.status, .needsAttention)
        let recovered = try await coordinator.recoverEnvironment(id: record.id) { _ in
            // Exercise the same explicit recovery method used by WhiskyCmd.
        }
        XCTAssertEqual(recovered.status, .ready)
        let launch = try await coordinator.lease(id: record.id)
        XCTAssertEqual(launch.environment.status, .ready)
        withExtendedLifetime(launch) {}
    }

    func testRefreshDoesNotRecoverOtherStates() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let coordinator = try EnvironmentCoordinator(root: root)
        let record = try await coordinator.create(
            name: "created", manifest: RuntimeFixture.manifest(), backend: .dxmt, synchronization: "none")
        let recovered = await coordinator.recoverRunningIfIdle(id: record.id) { _ in
            XCTFail("Refresh observed a non-running environment")
            return true
        }
        XCTAssertFalse(recovered)
        let persisted = try await coordinator.environment(id: record.id)
        XCTAssertEqual(persisted.status, .created)
    }
}
