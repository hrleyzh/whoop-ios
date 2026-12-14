@preconcurrency import CoreBluetooth
import Foundation

/// Cached strap telemetry shown on a cold start before the strap reconnects.
enum WhoopTelemetryCache {
    static func batteryLevel(_ defaults: UserDefaults = .standard) -> Int? {
        WhoopBluetoothPolicy.cachedBatteryLevel(defaults.object(forKey: WhoopCollectorKeys.cachedBatteryLevelKey))
    }

    /// When the cached heart rate was received, if a valid one is cached.
    static func heartRateDate(_ defaults: UserDefaults = .standard) -> Date? {
        guard defaults.integer(forKey: WhoopCollectorKeys.cachedHeartRateKey) > 0 else { return nil }
        return defaults.object(forKey: WhoopCollectorKeys.cachedHeartRateDateKey) as? Date
    }

    static func storeHeartRate(_ bpm: Int, at date: Date, defaults: UserDefaults = .standard) {
        defaults.set(bpm, forKey: WhoopCollectorKeys.cachedHeartRateKey)
        defaults.set(date, forKey: WhoopCollectorKeys.cachedHeartRateDateKey)
    }

    static func storeBatteryLevel(_ level: Int, defaults: UserDefaults = .standard) {
        defaults.set(level, forKey: WhoopCollectorKeys.cachedBatteryLevelKey)
        defaults.set(Date(), forKey: WhoopCollectorKeys.cachedBatteryLevelDateKey)
    }
}

/// Standard Device Information service; only the firmware revision is read.
@MainActor
enum WhoopDeviceInfo {
    static let service = CBUUID(string: "180A")
    static let firmware = CBUUID(string: "2A26")

    /// Last firmware revision the strap reported, kept across launches. Not shown in the UI.
    static var firmwareVersion: String? {
        UserDefaults.standard.string(forKey: WhoopCollectorKeys.firmwareVersionKey)
    }

    static func firmwareVersion(from data: Data) -> String? {
        let version = String(decoding: data, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines.union(.controlCharacters))
        return version.isEmpty ? nil : version
    }

    static func storeFirmware(_ data: Data, record: (String) -> Void) {
        guard let version = firmwareVersion(from: data), version != firmwareVersion else { return }
        record("Strap firmware \(version)")
        UserDefaults.standard.set(version, forKey: WhoopCollectorKeys.firmwareVersionKey)
    }
}

/// Keeps the strap's one-shot wake alarm armed. Off by default with no UI;
/// while off nothing is sent, so an alarm set elsewhere is left alone.
enum WhoopStrapAlarm {
    /// Re-arms the next occurrence on each bond and refresh (the strap clears it after firing).
    static func sync(
        now: Date = .now,
        send: (WhoopCommand) -> UInt8?,
        record: (String) -> Void
    ) {
        let alarm = WhoopAlarmStore.load()
        guard let command = alarm.command(after: now), send(command) != nil else { return }
        record(String(format: "Armed strap alarm for %02d:%02d", alarm.hour, alarm.minute))
    }
}
