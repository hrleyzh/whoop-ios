import Foundation
import Security

/// A dedicated, local-only group. Never publish samples, a personal baseline or sleep history.
@MainActor
final class MorningStatus {
    private static let key = "MorningActivity.v1"
    private let defaults: UserDefaults
    private let writer = DispatchQueue(label: "MorningStatus.writer", qos: .utility)
    private var activity: MorningActivity
    private var lastSavedMinute: Int?
    private var worn = true

    init(defaults: UserDefaults) {
        self.defaults = defaults
        activity =
            defaults.data(forKey: Self.key).flatMap {
                try? JSONDecoder().decode(MorningActivity.self, from: $0)
            } ?? MorningActivity()
    }

    func ingest(_ summary: WhoopTransportBatchSummary, worn: Bool, now: Date) {
        if !worn {
            if self.worn {
                activity = MorningActivity()
                defaults.removeObject(forKey: Self.key)
                lastSavedMinute = nil
            }
            self.worn = false
            return
        }
        self.worn = true
        guard let last = summary.stillnessSamples.last, last.timestamp.isFinite,
            (0...4_294_967_295).contains(last.timestamp), now.timeIntervalSince1970 - last.timestamp <= 7800
        else { return }
        for sample in summary.stillnessSamples { activity.observe(sample) }
        let minute = Int(last.timestamp) / 60
        guard minute != lastSavedMinute else { return }
        lastSavedMinute = minute
        defaults.set(try? JSONEncoder().encode(activity), forKey: Self.key)
        guard let signal = activity.fresh(at: now),
            let group = Bundle.main.object(forInfoDictionaryKey: "MorningAccessGroup") as? String,
            group.hasSuffix(".local.morning-status")
        else { return }
        writer.async { Self.write(signal, group: group) }
    }

    func refresh(_ usual: Duration, now: Date) -> Duration { activity.refresh(usual, at: now) }

    nonisolated private static func write(_ signal: MorningActivity.Evidence, group: String) {
        guard let data = try? JSONEncoder().encode(signal) else { return }
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword, kSecAttrAccessGroup as String: group,
            kSecAttrService as String: "local.morning-status.v1", kSecAttrAccount as String: "activity",
        ]
        let attrs: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        if SecItemUpdate(query as CFDictionary, attrs as CFDictionary) == errSecItemNotFound {
            query.merge(attrs) { _, new in new }
            SecItemAdd(query as CFDictionary, nil)
        }
    }
}
