// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Vorssaint

import Foundation

/// Intel-only SMC access for the battery charge limit. Writes only a
/// validated percentage to `BCLM` (and the matching `BFCL` LED threshold when
/// present). There is no arbitrary key entry point. Requires root.
final class BatteryChargeLimitHardware {
    private let client: SMCClient
    private let limitKey: SMCClient.Key?
    private let ledKey: SMCClient.Key?

    init?() {
        guard let client = SMCClient() else { return nil }
        self.client = client
        if let key = client.key(named: "BCLM"), key.dataSize == 1,
           client.readBytes(key)?.count == 1 {
            limitKey = key
        } else {
            limitKey = nil
        }
        if let key = client.key(named: "BFCL"), key.dataSize == 1 {
            ledKey = key
        } else {
            ledKey = nil
        }
    }

    var isSupported: Bool { limitKey != nil }

    static let hasChargeLimitKey: Bool = {
        BatteryChargeLimitHardware()?.isSupported == true
    }()

    func currentRawLimit() -> Int? {
        guard let limitKey, let bytes = client.readBytes(limitKey), bytes.count == 1 else {
            return nil
        }
        return Int(bytes[0])
    }

    func currentLimit() -> Int? {
        guard let raw = currentRawLimit() else { return nil }
        return BatteryChargeLimitPolicy.userLimit(forSMCValue: raw)
    }

    func status(succeeded: Bool) -> BatteryChargeLimitStatus {
        guard isSupported else { return .unsupported }
        return BatteryChargeLimitStatus(supported: true, limit: currentLimit(),
                                        succeeded: succeeded)
    }

    /// Writes the user limit (applying the Intel SMC offset) and verifies it by reading it back.
    func setLimit(_ limit: Int) -> Bool {
        guard let limitKey, BatteryChargeLimitPolicy.validLimit(limit) else { return false }
        let targetRaw = BatteryChargeLimitPolicy.smcTarget(forUserLimit: limit)
        var written = false
        for attempt in 0..<5 {
            if (try? client.writeBytes([UInt8(targetRaw)], to: limitKey)) != nil,
               currentRawLimit() == targetRaw {
                written = true
                break
            }
            if attempt < 4 { Thread.sleep(forTimeInterval: 0.05) }
        }
        guard written else { return false }
        BatteryChargeLimitPolicy.savePersistedUserLimit(limit)
        // MagSafe LED turns green at BFCL. Keep it just under the limit so
        // the LED reports "charged" once charging stops. Best effort only.
        if let ledKey {
            let led = limit >= BatteryChargeLimitPolicy.maximumLimit ? 100 : max(0, targetRaw - 5)
            _ = try? client.writeBytes([UInt8(led)], to: ledKey)
        }
        return true
    }
}

