import Foundation

/// Daily wake time kept armed on the strap. The strap stores a single one-shot
/// alarm, so the next occurrence is re-sent on every connect. When disabled the
/// strap alarm is cleared instead, which also silences alarms left behind by
/// the official app.
struct WhoopAlarm: Codable, Equatable {
    var isEnabled: Bool
    var hour: Int
    var minute: Int
    /// When the wearer last changed it on the phone. Older saves have none.
    var updatedAt: Date? = nil

    static let `default` = WhoopAlarm(isEnabled: false, hour: 7, minute: 0)

    func nextFire(after now: Date, calendar: Calendar = .current) -> Date? {
        guard isEnabled else { return nil }
        return calendar.nextDate(
            after: now,
            matching: DateComponents(hour: hour, minute: minute, second: 0),
            matchingPolicy: .nextTime
        )
    }

    func command(after now: Date, calendar: Calendar = .current) -> WhoopCommand {
        guard let fire = nextFire(after: now, calendar: calendar) else { return .disableAlarm }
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
}

/// One alarm requested from outside the phone (Kap), for a single occurrence.
/// `at == nil` withdraws the outside alarm; the phone's own alarm then applies.
struct WhoopOutsideAlarmRequest: Codable, Equatable, Sendable {
    let id: String
    let at: Date?
    let requestedAt: Date
}

enum WhoopAlarmSource: String, Codable, Sendable {
    case phone, outside
}

/// What the strap acknowledged receiving, never what was merely asked for.
struct WhoopStrapAlarm: Codable, Equatable, Sendable {
    /// `nil` means the strap was told to have no alarm.
    let at: Date?
    let source: WhoopAlarmSource?
    let requestID: String?
    /// First acknowledgement of this exact value.
    var since: Date
    /// Latest acknowledgement of this exact value.
    var checkedAt: Date

    func sameValue(as plan: WhoopAlarmPlan) -> Bool {
        at == plan.at && source == plan.source && requestID == plan.requestID
    }
}

struct WhoopAlarmPlan: Equatable, Sendable {
    let at: Date?
    let source: WhoopAlarmSource?
    let requestID: String?

    var command: WhoopCommand {
        guard let at else { return .disableAlarm }
        return .setAlarm(unix: UInt32(at.timeIntervalSince1970))
    }
}

enum WhoopOutsideAlarmState: String, Codable, Sendable {
    /// Active and the phone is trying to put it on the strap.
    case waiting
    /// The strap acknowledged exactly this request's time.
    case applied
    /// The wearer changed the alarm on the phone after this request.
    case superseded
    /// Its time has passed; the phone's own alarm applies again.
    case passed
    /// The request withdrew the outside alarm.
    case cleared
}

/// Decides what the strap should hold. A newer phone change beats an older
/// outside request; an outside request replaces only its own occurrence.
enum WhoopAlarmPlanner {
    /// The outside alarm stays on the strap until shortly after it rings.
    static let ringGrace: TimeInterval = 2 * 60

    static func state(
        phone: WhoopAlarm, request: WhoopOutsideAlarmRequest, strap: WhoopStrapAlarm?, now: Date
    ) -> WhoopOutsideAlarmState {
        if let changed = phone.updatedAt, changed > request.requestedAt { return .superseded }
        guard let at = request.at else { return .cleared }
        if now >= at.addingTimeInterval(ringGrace) { return .passed }
        if let strap, strap.requestID == request.id, strap.at == at { return .applied }
        return .waiting
    }

    static func plan(
        phone: WhoopAlarm, request: WhoopOutsideAlarmRequest?, strap: WhoopStrapAlarm?,
        now: Date, calendar: Calendar = .current
    ) -> WhoopAlarmPlan {
        if let request, let at = request.at,
            [.waiting, .applied].contains(state(phone: phone, request: request, strap: strap, now: now))
        {
            return WhoopAlarmPlan(at: at, source: .outside, requestID: request.id)
        }
        if let fire = phone.nextFire(after: now, calendar: calendar) {
            return WhoopAlarmPlan(at: fire, source: .phone, requestID: nil)
        }
        return WhoopAlarmPlan(at: nil, source: nil, requestID: nil)
    }
}

enum WhoopAlarmBookkeeping {
    private static let requestKey = "WhoopCollector.outsideAlarmRequest"
    private static let requestSeenKey = "WhoopCollector.outsideAlarmRequestSeenAt"
    private static let strapKey = "WhoopCollector.strapAlarm"

    static func loadRequest(_ defaults: UserDefaults = .standard) -> (WhoopOutsideAlarmRequest, Date)? {
        guard let data = defaults.data(forKey: requestKey),
            let request = try? JSONDecoder().decode(WhoopOutsideAlarmRequest.self, from: data),
            let seen = defaults.object(forKey: requestSeenKey) as? Date
        else { return nil }
        return (request, seen)
    }

    static func saveRequest(_ request: WhoopOutsideAlarmRequest, seenAt: Date, _ defaults: UserDefaults = .standard) {
        defaults.set(try? JSONEncoder().encode(request), forKey: requestKey)
        defaults.set(seenAt, forKey: requestSeenKey)
    }

    static func loadStrap(_ defaults: UserDefaults = .standard) -> WhoopStrapAlarm? {
        defaults.data(forKey: strapKey).flatMap { try? JSONDecoder().decode(WhoopStrapAlarm.self, from: $0) }
    }

    static func saveStrap(_ strap: WhoopStrapAlarm?, _ defaults: UserDefaults = .standard) {
        if let strap {
            defaults.set(try? JSONEncoder().encode(strap), forKey: strapKey)
        } else {
            defaults.removeObject(forKey: strapKey)
        }
    }
}

/// Uploaded with the strap status. Times are Unix milliseconds; absent keys
/// mean "none" (for `strap.at`, the strap was told to hold no alarm).
struct WhoopAlarmReport: Encodable, Equatable, Sendable {
    struct Phone: Encodable, Equatable, Sendable {
        let enabled: Bool
        let hour: Int
        let minute: Int
        let updatedAt: Double?
    }

    struct Request: Encodable, Equatable, Sendable {
        let id: String
        let at: Double?
        let requestedAt: Double
        let seenAt: Double
        let state: String
    }

    struct Strap: Encodable, Equatable, Sendable {
        let at: Double?
        let source: String?
        let requestId: String?
        let since: Double
        let checkedAt: Double
    }

    let phone: Phone
    let request: Request?
    let strap: Strap?
    let lastError: String?
    let lastErrorAt: Double?
}
