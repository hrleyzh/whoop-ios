import Foundation

/// Daily wake time kept armed on the strap (protocol work by William Zeng).
/// The strap stores a single one-shot alarm, so the next occurrence is re-sent
/// on every connect. Off by default and not exposed in the UI: launch the app
/// with `--strap-alarm HH:MM` or `--strap-alarm off`. While off the app sends
/// nothing, so an alarm set elsewhere is left alone.
struct WhoopAlarm: Codable, Equatable {
    var isEnabled: Bool
    var hour: Int
    var minute: Int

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

    /// The command that keeps the strap in step, or nil while the alarm is off.
    func command(after now: Date, calendar: Calendar = .current) -> WhoopCommand? {
        guard let fire = nextFire(after: now, calendar: calendar) else { return nil }
        return .setAlarm(unix: UInt32(fire.timeIntervalSince1970))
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

    /// Applies a `--strap-alarm` launch argument before the strap connects.
    static func applyLaunchArguments(_ arguments: [String] = ProcessInfo.processInfo.arguments) {
        if let alarm = WhoopAlarm.fromLaunchArguments(arguments) { save(alarm) }
    }
}
