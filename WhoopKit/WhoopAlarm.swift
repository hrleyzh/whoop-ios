import Foundation

/// Latest daily wake kept armed on the strap (protocol work by William Zeng).
/// The strap stores a single one-shot alarm, so the next occurrence is re-sent
/// on every connect. Off by default and not exposed in the UI: launch the app
/// with `--strap-alarm HH:MM` or `--strap-alarm off`. While off the app sends
/// nothing, so an alarm set elsewhere is left alone.
/// `--strap-dates 1800000000,1800086400` (or `off`) adds exact one-off wakes. Each
/// replaces that day's daily wake, then the daily time carries on by itself.
struct WhoopAlarm: Codable, Equatable {
    var isEnabled: Bool
    var hour: Int
    var minute: Int
    var dates: [Date]?
    var tuning: WhoopWakeTuning?

    static let `default` = WhoopAlarm(isEnabled: false, hour: 7, minute: 0)

    /// The alarm a `--strap-alarm HH:MM|off` launch argument asks for, if any.
    static func fromLaunchArguments(_ arguments: [String]) -> WhoopAlarm? {
        guard let flag = arguments.firstIndex(of: "--strap-alarm"), arguments.indices.contains(flag + 1) else {
            return nil
        }
        let value = arguments[flag + 1]
        if value == "off" { return .default }
        let parts = value.split(separator: ":").compactMap { Int($0) }
        guard parts.count == 2, (0..<24).contains(parts[0]), (0..<60).contains(parts[1]) else { return nil }
        return WhoopAlarm(isEnabled: true, hour: parts[0], minute: parts[1])
    }

    func nextFire(after now: Date, calendar: Calendar = .current) -> Date? {
        guard isEnabled else { return nil }
        return calendar.nextDate(
            after: now,
            matching: DateComponents(hour: hour, minute: minute, second: 0),
            matchingPolicy: .nextTime
        )
    }

    /// The next daily wake on a day without its own exact wake.
    func nextDaily(after now: Date, calendar: Calendar = .current) -> Date? {
        var from = now
        for _ in 0..<14 {
            guard let fire = nextFire(after: from, calendar: calendar) else { return nil }
            guard (dates ?? []).contains(where: { calendar.isDate($0, inSameDayAs: fire) }) else { return fire }
            from = fire
        }
        return nil
    }

    /// The dates a `--strap-dates EPOCH,EPOCH|off` launch argument asks for, or nil when absent or malformed.
    static func dates(fromLaunchArguments arguments: [String]) -> [Date]? {
        guard let flag = arguments.firstIndex(of: "--strap-dates"), arguments.indices.contains(flag + 1) else {
            return nil
        }
        let value = arguments[flag + 1]
        if value == "off" { return [] }
        let parts = value.split(separator: ",")
        let seconds = parts.compactMap { UInt32($0) }
        guard !parts.isEmpty, seconds.count == parts.count else { return nil }
        return seconds.sorted().map { Date(timeIntervalSince1970: TimeInterval($0)) }
    }
}

enum WhoopAlarmStore {
    private static let key = "WhoopCollector.alarm"

    static func load(from defaults: UserDefaults = .standard) -> WhoopAlarm {
        guard let data = defaults.data(forKey: key),
            let alarm = try? JSONDecoder().decode(WhoopAlarm.self, from: data)
        else { return .default }
        return alarm
    }

    static func save(_ alarm: WhoopAlarm, to defaults: UserDefaults = .standard) {
        defaults.set(try? JSONEncoder().encode(alarm), forKey: key)
    }

    /// Applies `--strap-alarm`, `--strap-dates` and `--strap-tuning` before the strap connects. Each leaves the others alone.
    static func applyLaunchArguments(
        _ arguments: [String] = ProcessInfo.processInfo.arguments, to defaults: UserDefaults = .standard
    ) {
        let daily = WhoopAlarm.fromLaunchArguments(arguments)
        let dates = WhoopAlarm.dates(fromLaunchArguments: arguments)
        let stored = load(from: defaults)
        let tuning = arguments.firstIndex(of: "--strap-tuning").flatMap {
            arguments.indices.contains($0 + 1) ? WhoopWakeTuning().applying(arguments[$0 + 1]) : nil
        }
        guard daily != nil || dates != nil || tuning != nil else { return }
        var alarm = daily ?? stored
        alarm.tuning = tuning ?? stored.tuning
        alarm.dates = dates ?? stored.dates
        save(alarm, to: defaults)
    }
}
