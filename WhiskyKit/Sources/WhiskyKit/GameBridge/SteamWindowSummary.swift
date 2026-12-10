// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

public struct SteamWindowSummary: Codable, Equatable, Sendable {
    public private(set) var count = 0
    public private(set) var first: SteamWindowVisibility?
    public private(set) var last: SteamWindowVisibility?
    public private(set) var everVisible = false
    public private(set) var everUnknown = false

    public init() {}

    mutating func record(_ visibility: SteamWindowVisibility) {
        if count == 0 { first = visibility }
        count += 1
        last = visibility
        everVisible = everVisible || visibility == .visible
        everUnknown = everUnknown || visibility == .unknown
    }

    public var diagnosticText: String {
        if count == 0 { return "今次 session 視窗觀察：未有觀察。" }
        if everVisible { return "今次 session 視窗觀察：期間曾偵測到可見候選視窗（未經人手確認係 Steam 主畫面）。" }
        if everUnknown { return "今次 session 視窗觀察：未能判斷。" }
        return "今次 session 視窗觀察：期間未見可見 Steam 視窗。"
    }
}

// A launch-local mailbox; written only after joining the observation task.
actor SteamWindowSummaryStore {
    struct Termination: Sendable {
        let status: Int32
        let endedAt: Date
        let summary: SteamWindowSummary
    }

    private(set) var termination: Termination?
    func saveTermination(status: Int32, summary: SteamWindowSummary, endedAt: Date = Date()) {
        termination = Termination(status: status, endedAt: endedAt, summary: summary)
    }
}
