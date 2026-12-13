// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Vorssaint

import Foundation

/// Reply shared by the app and the privileged helper for battery charge limit.
struct BatteryChargeLimitStatus: Codable, Equatable, Sendable {
    /// Whether this Mac exposes the Intel `BCLM` SMC key.
    let supported: Bool
    /// The limit currently stored in the SMC, if it could be read.
    let limit: Int?
    /// Whether the last write request was accepted and read back.
    let succeeded: Bool

    static let unsupported = BatteryChargeLimitStatus(supported: false, limit: nil, succeeded: false)
}

enum BatteryChargeLimitPolicy {
    /// Intel firmware accepts 20...100, but very low limits are of little use
    /// and below 50 some models ignore the value. Match AlDente/bclm defaults.
    static let minimumLimit = 50
    static let maximumLimit = 100
    static let step = 5
    static let defaultLimit = 80
    /// Intel SMC `BCLM` compares against raw battery capacity (`CurrentCapacity / MaxCapacity`),
    /// whereas macOS displays a scaled UI percentage (`UISoc`) that reads ~3% higher.
    /// Subtracting 3 when < 100% aligns the stop threshold with the macOS menu bar
    /// (same compensation used by `bclm` and AlDente).
    static let smcOffset = 3
    private static let persistedLimitPath = "/var/db/vorssaint-battery-charge-limit"

    static func validLimit(_ limit: Int) -> Bool {
        (minimumLimit...maximumLimit).contains(limit) && limit.isMultiple(of: step)
    }

    static func smcTarget(forUserLimit limit: Int) -> Int {
        guard limit < maximumLimit else { return maximumLimit }
        return max(20, limit - smcOffset)
    }

    static func userLimit(forSMCValue raw: Int) -> Int {
        guard raw < maximumLimit else { return maximumLimit }
        let adjusted = raw + smcOffset
        if validLimit(adjusted) { return adjusted }
        return min(maximumLimit, max(minimumLimit, raw))
    }

    static func savePersistedUserLimit(_ limit: Int?) {
        guard let limit, limit < maximumLimit, validLimit(limit) else {
            try? FileManager.default.removeItem(atPath: persistedLimitPath)
            return
        }
        try? "\(limit)\n".write(toFile: persistedLimitPath, atomically: true, encoding: .utf8)
    }

    static func loadPersistedUserLimit() -> Int? {
        guard let text = try? String(contentsOfFile: persistedLimitPath, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines),
              let limit = Int(text),
              limit < maximumLimit,
              validLimit(limit) else { return nil }
        return limit
    }
}

enum BatteryChargeLimitIPC {
    static func encode(_ status: BatteryChargeLimitStatus) -> Data {
        (try? JSONEncoder().encode(status))
            ?? Data(#"{"supported":false,"succeeded":false}"#.utf8)
    }

    static func decode(_ data: Data) -> BatteryChargeLimitStatus? {
        try? JSONDecoder().decode(BatteryChargeLimitStatus.self, from: data)
    }
}

