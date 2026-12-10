// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import SwiftUI
import WhiskyKit

extension SetupView {
    @MainActor func refresh() async {
        defer { loaded = true }
        rosettaInstalled = Rosetta2.isRosettaInstalled
        do {
            let store = try EngineStore(root: GameBridgePaths.dataRoot, trustedKeys: [:])
            engines = try await store.installedEngines()
            let coordinator = try EnvironmentCoordinator(root: GameBridgePaths.dataRoot)
            environments = try await coordinator.environments()
            await RunningEnvironmentRecovery.shared.schedule(root: GameBridgePaths.dataRoot, environments: environments)
            archived = try await coordinator.archivedEnvironments()
            steamDiagnostics = await failureDiagnostics(coordinator: coordinator, environments: environments)
            if !engines.contains(where: { $0.manifest.id == selectedEngine }) {
                selectedEngine = engines.first?.manifest.id ?? "" }
            if selection == nil {
                selectedEnvironment = environments.first(where: { $0.steamRelativePath != nil })?.id
                    ?? environments.last?.id ?? ""
            }
            if loadFailed { message = "" }
            loadFailed = false
            if showAdvancedSettings, let environment = selection, environment.status == .ready,
               let steamPath = environment.steamRelativePath {
                let games = await Task.detached(priority: .utility) {
                    try? SteamLibraryScanner.scanLaunchableWindows(
                        prefix: environment.prefix, steamRelativePath: steamPath
                    )
                }.value
                if !Task.isCancelled, selection?.id == environment.id {
                    libraryEnvironment = environment.id
                    gameLibrary = games
                }
            }
        } catch {
            loadFailed = true
            message = "未能讀取 Steam 設定，請重試。"
        }
    }

    private func failureDiagnostics(
        coordinator: EnvironmentCoordinator, environments: [RuntimeEnvironment]
    ) async -> [String: SteamFailureDiagnostic] {
        var diagnostics: [String: SteamFailureDiagnostic] = [:]
        for environment in environments where environment.status == .needsAttention {
            guard let path = environment.steamRelativePath else { continue }
            let result = try? await coordinator.lastSteamLaunch(id: environment.id)
            diagnostics[environment.id] = await Task.detached(priority: .utility) {
                SteamFailureDiagnostic.inspect(prefix: environment.prefix, steamRelativePath: path, result: result)
            }.value
        }
        return diagnostics
    }

    @ViewBuilder func steamFailureDetails(_ diagnostic: SteamFailureDiagnostic) -> some View {
        if let result = diagnostic.result {
            Text("上次記錄的 Steam 退出碼：\(result.exitStatus)").foregroundStyle(.secondary)
            Text(result.endedAt.formatted()).font(.caption)
            Text("Session: " + result.sessionID.uuidString).font(.caption).textSelection(.enabled)
        } else {
            Text("退出碼：未有記錄").foregroundStyle(.secondary)
        }
        Text(diagnostic.windowObservationText).font(.caption)
        if !diagnostic.scanComplete {
            Text("未能完整讀取或比較 Steam dump。").font(.caption)
        }
        if diagnostic.dumps.isEmpty {
            Text("未有可列出的 assert／crash dump。").font(.caption)
        } else {
            Text(diagnostic.result == nil ? "現有 dump（未能確認屬於邊次 session）：" : "記錄中的本次新增 dump：")
                .font(.caption)
            ForEach(diagnostic.dumps) { dump in
                Text(dump.name).font(.caption).textSelection(.enabled)
                if let assertion = dump.assertion {
                    Text(assertion).font(.caption).textSelection(.enabled)
                }
            }
        }
        if diagnostic.truncated {
            Text("只顯示首 16 個 dump。").font(.caption)
        }
    }

    @MainActor func launchSteam(in environment: String, appID: UInt32? = nil, verifyFiles: Bool = false) async {
        guard !busy else { return }
        lastLaunch = (environment, appID)
        failedLaunchEnvironment = nil
        let arguments = ["launch", "--environment", environment] + (appID.map { ["--app-id", String($0)] } ?? [])
        let libraryRepair = appID == nil && autoRepairLibrary ? ["--repair-library"] : []
        await run(arguments + libraryRepair + (verifyFiles ? ["--verify-files"] : []))
    }

    @MainActor @discardableResult func run(_ arguments: [String]) async -> Bool {
        guard !busy else { return false }
        guard let executable = Bundle.main.url(forResource: "WhiskyCmd", withExtension: nil) else {
            message = "此版本缺少執行元件，請重新安裝 GameBridge。"
            return false
        }
        let isBootstrap = arguments.first == "bootstrap"
        let isLaunch = arguments.first == "launch"
        busy = true; message = ""; log = ""
        bootstrapStage = isBootstrap ? .checkingRequirements : nil
        let operation = UUID()
        operationID = operation
        defer {
            if operationID == operation {
                busy = false
                bootstrapStage = nil
            }
        }
        do {
            let process = Process()
            process.executableURL = executable
            process.arguments = ["runtime"] + arguments
            let (status, preparedEnvironment) = try await readEvents(
                process.runStream(name: "GameBridge helper", fileHandle: nil),
                command: arguments.first, operation: operation
            )
            let succeeded = status == 0 && (!isBootstrap || preparedEnvironment != nil)
            if operationID == operation {
                if succeeded {
                    if !isLaunch, !isBootstrap { message = "操作已完成。" }
                } else {
                    reportFailure(arguments)
                }
            }
            await refresh()
            if operationID == operation, succeeded, let id = preparedEnvironment {
                selectedEnvironment = id
                busy = false
                await launchSteam(in: id)
            }
            return succeeded
        } catch {
            if operationID == operation {
                log = String((log + "\n" + error.localizedDescription).suffix(16000))
                reportFailure(arguments)
            }
            return false
        }
    }

    @MainActor private func appendOutput(_ text: String, audit: Bool) {
        guard audit else {
            log = String((log + text).suffix(16_000))
            return
        }
        let limit = 1_000_000
        guard log.count <= limit else { return }
        let remaining = limit - log.count
        log += text.prefix(remaining)
        if text.count > remaining { log += "\n已達顯示上限，可用命令列讀取完整報告。\n" }
    }

    @MainActor private func readEvents(
        _ events: AsyncStream<ProcessOutput>, command: String?, operation: UUID
    ) async -> (status: Int32?, preparedEnvironment: String?) {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        var status: Int32?
        var preparedEnvironment: String?
        var standardOutput = ""
        for await event in events {
            switch event {
            case .terminated(let child):
                status = child.terminationStatus
            case .error(let text) where operationID == operation:
                appendOutput(text, audit: command == "audit-legacy")
            case .message(let text) where operationID == operation:
                appendOutput(text, audit: command == "audit-legacy")
                guard command == "bootstrap" || command == "launch" else { continue }
                standardOutput += text
                while let newline = standardOutput.firstIndex(of: "\n") {
                    let line = Data(standardOutput[..<newline].utf8)
                    standardOutput.removeSubrange(...newline)
                    if command == "bootstrap" {
                        preparedEnvironment = readBootstrapEvent(line, decoder: decoder) ?? preparedEnvironment
                    } else if let control = try? decoder.decode(RunnerControlEvent.self, from: line) {
                        await receiveLaunchEvent(control, operation: operation)
                    }
                }
            default:
                break
            }
        }
        return (status, preparedEnvironment)
    }

    @MainActor private func receiveLaunchEvent(_ event: RunnerControlEvent, operation: UUID) async {
        guard operationID == operation else { return }
        if event.kind == "clientStarted" {
            message = "Steam 程序已建立，尚未確認可見視窗。"
            // The helper keeps its lease until Steam and Wine exit.
            await refresh()
            if operationID == operation { busy = false }
            return
        }
        if event.kind == "clientExited", let status = event.exitStatus {
            message = "Steam 程序已退出（退出碼 \(status)），正在確認 Wine 閒置。"
            return
        }
        if event.kind == "postSteamMaintenance" { busy = true }
        let messages = [
            "steamWindowNotVisible": "Steam 程序運行中，但未見可見 Steam 視窗。",
            "steamWindowVisible": "已偵測到可見 Steam 視窗（未經人手確認係 Steam 主畫面）。",
            "steamWindowUnknown": "Steam 程序運行中；未能判斷視窗是否可見。",
            "postSteamMaintenance": "Steam 已退出，正在處理新安裝或更新的遊戲…",
            "auditingSteamLibrary": "正在檢查已安裝的 Steam 遊戲…",
            "steamLibraryAuditNotice": "部分遊戲需進一步檢查，可在進階設定查看記錄。",
            "steamLibraryAuditFinished": "已完成本次依賴檢查。",
            "repairingGameDependencies": "正在補齊遊戲所需元件…",
            "someDependenciesUnresolved": "部份元件仍未齊全，請查看記錄。",
            "verifyingGameFiles": "Windows Steam 將驗證遊戲檔案，完成後可在 Steam 開始遊戲。",
            "gameDependenciesReady": ""
        ]
        if let status = messages[event.kind] { message = status }
    }

    private func readBootstrapEvent(_ line: Data, decoder: JSONDecoder) -> String? {
        if let stages = try? decoder.decode([String: BootstrapStage].self, from: line),
           let stage = stages["bootstrapStage"] {
            bootstrapStage = stage
            return nil
        }
        return (try? decoder.decode(RuntimeEnvironment.self, from: line))?.id
    }

    private func reportFailure(_ arguments: [String]) {
        switch arguments.first {
        case "bootstrap":
            message = "Steam 設定未完成。請確認網絡、磁碟空間及 macOS 的安裝提示，然後繼續設定。"
        case "launch":
            failedLaunchEnvironment = arguments.dropFirst(2).first
            message = "未能啟動 Steam 或遊戲。請先在 Steam 選單結束 Steam，再重試。"
        case "recover":
            message = "未能恢復 Steam。請確認已從 Steam 選單結束，再重試。"
        default:
            message = "操作未完成，可在進階設定查看執行記錄。"
        }
    }
}
