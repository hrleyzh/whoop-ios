import Foundation

/// Numbers the wake runs on. Launch with `--strap-tuning need=7.5,wait=60` to change some of them.
struct WhoopWakeTuning: Codable, Equatable {
    /// Hours asleep that count as enough, and how much of each hour below that lately is added back.
    var need = 7.5
    var debt = 0.25
    /// Minutes awake that count as stirring, and minutes to wait for that once he has had enough.
    var run = 2.0
    var wait = 60.0
    /// Minutes before an exact wake when stirring counts after enough sleep, and whatever the sleep.
    var window = 70.0
    var last = 5.0
    /// Minutes after midnight before which a free morning never buzzes.
    var floor = 570.0

    private static let fields: [(String, WritableKeyPath<Self, Double> & Sendable, ClosedRange<Double>)] = [
        ("need", \.need, 5...10), ("debt", \.debt, 0...1), ("run", \.run, 1...10), ("wait", \.wait, 0...180),
        ("window", \.window, 0...120), ("last", \.last, 0...30), ("floor", \.floor, 240...690),
    ]

    /// Unknown names or values out of range leave everything as it was.
    func applying(_ text: String) -> Self? {
        var result = self
        for part in text.split(separator: ",") {
            let pair = part.split(separator: "=")
            guard pair.count == 2, let value = Double(pair[1]),
                let field = Self.fields.first(where: { $0.0 == pair[0] }), field.2.contains(value)
            else { return nil }
            result[keyPath: field.1] = value
        }
        return result
    }
}

/// When the strap should buzz, from this night's own sleep. Pure so every rule is tested without a strap.
struct WhoopWakePolicy: Codable, Equatable {
    private static let newNightGap: TimeInterval = 3 * 60 * 60
    private static let longestNight: TimeInterval = 16 * 60 * 60

    private(set) var onset: TimeInterval?
    private(set) var lastAsleep: TimeInterval?
    /// Seconds asleep tonight, and the last seven nights.
    private(set) var slept: TimeInterval = 0
    private(set) var nights: [TimeInterval] = []
    private var latest: TimeInterval?
    private var awakeSince: TimeInterval?

    mutating func observe(at time: TimeInterval, asleep: Bool) {
        guard time.isFinite, latest.map({ time > $0 }) ?? true else { return }
        let step = latest.map { time - $0 } ?? 0
        latest = time
        guard asleep else {
            awakeSince = awakeSince ?? time
            return
        }
        if lastAsleep.map({ time - $0 > Self.newNightGap }) ?? true {
            if slept >= Self.newNightGap { nights = Array((nights + [slept]).suffix(7)) }
            onset = time
            slept = 0
        } else if awakeSince == nil {
            // A short hole in the samples while asleep is still sleep.
            slept += min(step, 10 * 60)
        }
        awakeSince = nil
        lastAsleep = time
    }

    func need(_ tuning: WhoopWakeTuning) -> TimeInterval {
        let base = tuning.need * 3600
        guard nights.count >= 3 else { return base }
        let average = nights.reduce(0, +) / Double(nights.count)
        return base + tuning.debt * max(0, base - average)
    }

    private func isTonight(_ limit: Date) -> Bool {
        onset.map { (0..<Self.longestNight).contains(limit.timeIntervalSince1970 - $0) } ?? false
    }

    /// A free morning: enough sleep plus the wait, never past the cap. Moves later as he lies awake.
    func fire(cap: Date, tuning: WhoopWakeTuning, calendar: Calendar = .current) -> Date {
        guard isTonight(cap), let lastAsleep else { return cap }
        let left = max(0, need(tuning) - slept)
        // Once he has had enough, more sleep no longer moves it.
        let extra = max(0, slept - need(tuning))
        let rested = Date(timeIntervalSince1970: lastAsleep + left - extra + tuning.wait * 60)
        // Already awake after enough sleep: give him until he counts as up before buzzing firmly.
        let settled = awakeSince.map { slept >= need(tuning) ? $0 + 11 * 60 : 0 } ?? 0
        let floor = calendar.startOfDay(for: cap).addingTimeInterval(tuning.floor * 60)
        let step: TimeInterval = 300
        let rounded = Date(
            timeIntervalSince1970: (max(rested.timeIntervalSince1970, settled) / step).rounded(.up) * step)
        return min(cap, max(rounded, floor))
    }

    /// Awake a couple of minutes at a moment worth getting up. Being up for a while already is not stirring.
    func isStirring(
        now: Date, fire: Date, exact: Bool, tuning: WhoopWakeTuning, calendar: Calendar = .current
    ) -> Bool {
        let time = now.timeIntervalSince1970
        let left = fire.timeIntervalSince(now)
        guard isTonight(fire), left >= 60, let lastAsleep, let latest, let awakeSince,
            slept >= Self.newNightGap, time - lastAsleep <= 15 * 60, (0...180).contains(time - latest),
            latest - awakeSince >= tuning.run * 60 - 5
        else { return false }
        if exact { return left <= tuning.last * 60 || (left <= tuning.window * 60 && slept >= need(tuning)) }
        return slept >= need(tuning) && now >= calendar.startOfDay(for: fire).addingTimeInterval(tuning.floor * 60)
    }

    /// Awake for ten minutes after enough sleep, or half an hour after less, on current samples. A short sleep only
    /// counts late in the morning, so a nap the evening before can't call the night off.
    func isUp(now: Date, fire: Date, tuning: WhoopWakeTuning) -> Bool {
        guard isTonight(fire), let lastAsleep, let latest else { return false }
        return (slept >= Self.newNightGap || fire.timeIntervalSince(now) <= 4 * 60 * 60)
            && latest - lastAsleep >= (slept >= need(tuning) ? 600 : 1800)
            && (0...20 * 60).contains(now.timeIntervalSince1970 - latest)
    }

    /// Slept through a buzz: ten minutes after it, and again until the cap.
    func again(after fire: Date, now: Date, cap: Date) -> Date? {
        guard isTonight(cap), fire <= now, let lastAsleep, let latest, awakeSince == nil,
            lastAsleep - fire.timeIntervalSince1970 >= 60, now.timeIntervalSince1970 - latest <= 20 * 60
        else { return nil }
        let rounds = (now.timeIntervalSince(fire) / 600).rounded(.down) + 1
        return min(cap, fire.addingTimeInterval(rounds * 600))
    }

    /// When stirring starts to matter, so the strap is read every minute from then.
    func watchFrom(fire: Date, exact: Bool, tuning: WhoopWakeTuning) -> Date {
        guard isTonight(fire), let lastAsleep else { return fire.addingTimeInterval(-tuning.last * 60) }
        let enough = Date(timeIntervalSince1970: lastAsleep + max(0, need(tuning) - slept))
        guard exact else { return min(fire, enough) }
        return min(
            fire.addingTimeInterval(-tuning.last * 60), max(enough, fire.addingTimeInterval(-tuning.window * 60)))
    }
}

/// Keeps the firm buzz armed on the strap itself, and adds one buzz when he stirs shortly before it.
/// Everything is local: a dead phone or server still leaves the armed alarm.
@MainActor
final class WhoopStrapWake {
    private static let key = "WhoopCollector.wakePolicy"
    private static let cueKey = "WhoopCollector.lastWakeCueAt"
    private static let armedKey = "WhoopCollector.armedWakeAt"
    private static let firedKey = "WhoopCollector.lastFirmWakeAt"
    private static let offsetKey = "WhoopCollector.strapClockOffset"
    /// Sending the next wake replaces the one about to buzz, so leave it alone until it surely has.
    private static let grace: TimeInterval = 180
    private let send: (WhoopCommand) -> UInt8?
    private let defaults: UserDefaults
    private let clock: () -> Date
    private var policy: WhoopWakePolicy
    private var armed: Date?
    private var armedOffset: TimeInterval = 0
    /// Seconds the strap's clock runs behind. It buzzes by its own clock.
    private var offset: TimeInterval { defaults.double(forKey: Self.offsetKey) }
    private let activity: MorningStatus

    init(
        send: @escaping (WhoopCommand) -> UInt8?, defaults: UserDefaults = .standard,
        clock: @escaping () -> Date = { .now }
    ) {
        self.send = send
        self.defaults = defaults
        self.clock = clock
        activity = MorningStatus(defaults: defaults)
        policy =
            defaults.data(forKey: Self.key).flatMap { try? JSONDecoder().decode(WhoopWakePolicy.self, from: $0) }
            ?? WhoopWakePolicy()
    }

    private struct Wake: Equatable {
        let fire: Date
        let exact: Bool
    }

    private var tuning: WhoopWakeTuning { WhoopAlarmStore.load(from: defaults).tuning ?? .init() }

    private func next(_ now: Date) -> Wake? {
        let alarm = WhoopAlarmStore.load(from: defaults)
        let exact = alarm.dates?.filter { $0 > now }.min().map { Wake(fire: $0, exact: true) }
        return [exact, nextFree(now, alarm)].compactMap(\.self).min { $0.fire < $1.fire }
    }

    /// The daily time is only the latest a free morning may go.
    private func nextFree(_ now: Date, _ alarm: WhoopAlarm) -> Wake? {
        guard let cap = alarm.nextDaily(after: now) else { return nil }
        let fire = policy.fire(cap: cap, tuning: tuning)
        // Done for today: it buzzed, or he is up. Falling back asleep brings it back at the next history read.
        let today = fire > now ? fire : policy.again(after: fire, now: now, cap: cap)
        let done = today == nil || policy.isUp(now: now, fire: cap, tuning: tuning)
        return (done ? alarm.nextDaily(after: cap) : today).map { Wake(fire: $0, exact: false) }
    }

    /// The strap clears its one alarm after firing, so a new connection always sends it again.
    func arm(force: Bool = true) {
        let now = clock()
        if let last = defaults.object(forKey: Self.armedKey) as? Date, last <= now {
            defaults.set(last, forKey: Self.firedKey)
            if now.timeIntervalSince(last) < Self.grace { return }
        }
        guard let fire = next(now)?.fire, force || fire != armed || abs(offset - armedOffset) > 5,
            send(.setAlarm(unix: UInt32(fire.timeIntervalSince1970 - offset))) != nil
        else { return }
        armed = fire
        armedOffset = offset
        defaults.set(fire, forKey: Self.armedKey)
        WhoopRuntimeDiagnostics.shared.recordEvent("strap wake sent for \(fire.formatted(.iso8601))", at: now)
    }

    func persisted(_ summary: WhoopTransportBatchSummary, worn: Bool, clockOffset: TimeInterval?) {
        if let clockOffset, abs(clockOffset) < 24 * 60 * 60 { defaults.set(clockOffset, forKey: Self.offsetKey) }
        activity.ingest(summary, worn: worn, now: clock())
        for name in summary.clockEnvelopes.compactMap({ Self.outcome($0, offset: offset) }) {
            WhoopRuntimeDiagnostics.shared.recordEvent(name, at: clock())
        }
        guard !summary.stillnessSamples.isEmpty else { return }
        for sample in summary.stillnessSamples { observe(sample) }
        defaults.set(try? JSONEncoder().encode(policy), forKey: Self.key)
    }

    /// What the strap says it did. A sent alarm alone proves neither storage nor a buzz.
    nonisolated static func outcome(_ envelope: WhoopPacketEnvelope, offset: TimeInterval = 0) -> String? {
        let bytes = [UInt8](envelope.packet)
        guard envelope.integrityIsValid, bytes.count >= 16 else { return nil }
        if bytes[8] == 36, bytes[10] == 66 {
            return bytes[12] == 1 && bytes[14] == 1
                ? "strap wake accepted" : "strap wake rejected \(bytes[12]).\(bytes[14])"
        }
        guard bytes[8] == 48, bytes[10] == 57 else { return nil }
        let seconds = (0..<4).reduce(UInt32(0)) { $0 | UInt32(bytes[12 + $1]) << ($1 * 8) }
        return "strap wake buzzed at \(Date(timeIntervalSince1970: TimeInterval(seconds) + offset).formatted(.iso8601))"
    }

    func observe(_ sample: WhoopStillnessSample) {
        policy.observe(at: sample.timestamp + offset, asleep: sample.sleepState == SleepState.asleep.rawValue)
    }

    func historyCompleted() {
        let now = clock()
        guard let wake = next(now) else { return }
        arm(force: false)
        guard policy.isStirring(now: now, fire: wake.fire, exact: wake.exact, tuning: tuning),
            // One cue a morning, and none once the firm buzz has gone.
            [Self.cueKey, Self.firedKey].allSatisfy({ key in
                (defaults.object(forKey: key) as? Date).map { now.timeIntervalSince($0) > 6 * 60 * 60 } ?? true
            }),
            send(.wakeCue) != nil
        else { return }
        defaults.set(now, forKey: Self.cueKey)
        WhoopRuntimeDiagnostics.shared.recordEvent("strap wake cue requested", at: now)
    }

    /// Stored history is the only sleep signal, so read it every minute inside the window.
    func refreshDelay(_ usual: Duration) -> Duration {
        let now = clock()
        let delay = activity.refresh(usual, now: now)
        guard let wake = next(now) else { return delay }
        let wait = policy.watchFrom(fire: wake.fire, exact: wake.exact, tuning: tuning).timeIntervalSince(now)
        return min(delay, .seconds(max(60, wait)))
    }
}
