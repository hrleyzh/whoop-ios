import Foundation

/// When the strap should buzz. Pure so every rule is tested without a strap.
struct WhoopWakePolicy: Codable, Equatable {
    static let window: TimeInterval = 20 * 60
    static let enoughSleep: TimeInterval = 7.5 * 60 * 60
    static let fullSleep: TimeInterval = 8 * 60 * 60
    static let extra: TimeInterval = 30 * 60
    private static let newNightGap: TimeInterval = 3 * 60 * 60

    private(set) var onset: TimeInterval?
    private(set) var lastAsleep: TimeInterval?
    private var latest: TimeInterval?
    private var stirs: [TimeInterval] = []

    mutating func observe(at time: TimeInterval, asleep: Bool) {
        guard time.isFinite, latest.map({ time > $0 }) ?? true else { return }
        latest = time
        if asleep {
            if lastAsleep.map({ time - $0 > Self.newNightGap }) ?? true { onset = time }
            lastAsleep = time
        } else {
            stirs = stirs.filter { time - $0 <= 180 } + [time]
        }
    }

    /// The planned time, or eight hours after falling asleep, up to half an hour later.
    func fire(planned: Date) -> Date {
        guard let onset, (0..<16 * 60 * 60).contains(planned.timeIntervalSince1970 - onset) else { return planned }
        let rested = Date(timeIntervalSince1970: ((onset + Self.fullSleep) / 900).rounded(.up) * 900)
        return max(planned, min(rested, planned.addingTimeInterval(Self.extra)))
    }

    /// Stirring near the end of enough sleep. Being up for a while already is not stirring.
    func isStirring(now: Date, fire: Date) -> Bool {
        let time = now.timeIntervalSince1970
        guard let onset, let lastAsleep, time - onset >= Self.enoughSleep, time - lastAsleep <= 15 * 60,
            (60...Self.window).contains(fire.timeIntervalSince(now))
        else { return false }
        return stirs.filter { (0...180).contains(time - $0) }.count >= 3
    }
}

/// Keeps the firm buzz armed on the strap itself, and adds one gentle buzz when he stirs shortly before it.
/// Everything is local: a dead phone or server still leaves the armed alarm.
@MainActor
final class WhoopStrapWake {
    private static let key = "WhoopCollector.wakePolicy"
    private static let cueKey = "WhoopCollector.lastWakeCueAt"
    private let send: (WhoopCommand) -> UInt8?
    private let defaults: UserDefaults
    private let clock: () -> Date
    private var policy: WhoopWakePolicy
    private var armed: Date?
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

    private func nextFire(_ now: Date) -> Date? {
        let alarm = WhoopAlarmStore.load(from: defaults)
        // Look back far enough to keep a wake that was moved later than its planned time.
        guard let recent = alarm.nextFire(after: now.addingTimeInterval(-WhoopWakePolicy.extra - 1)) else { return nil }
        let fire = policy.fire(planned: recent)
        return fire > now ? fire : alarm.nextFire(after: now)
    }

    /// The strap clears its one alarm after firing, so a new connection always sends it again.
    func arm(force: Bool = true) {
        let now = clock()
        guard let fire = nextFire(now), force || fire != armed,
            send(.setAlarm(unix: UInt32(fire.timeIntervalSince1970))) != nil
        else { return }
        armed = fire
        WhoopRuntimeDiagnostics.shared.recordEvent("strap wake sent for \(fire.formatted(.iso8601))", at: now)
    }

    func persisted(_ summary: WhoopTransportBatchSummary, worn: Bool) {
        activity.ingest(summary, worn: worn, now: clock())
        guard !summary.stillnessSamples.isEmpty else { return }
        for sample in summary.stillnessSamples { observe(sample) }
        defaults.set(try? JSONEncoder().encode(policy), forKey: Self.key)
    }

    func observe(_ sample: WhoopStillnessSample) {
        policy.observe(at: sample.timestamp, asleep: sample.sleepState == SleepState.asleep.rawValue)
    }

    func historyCompleted() {
        let now = clock()
        guard let fire = nextFire(now) else { return }
        arm(force: false)
        guard policy.isStirring(now: now, fire: fire),
            (defaults.object(forKey: Self.cueKey) as? Date).map({ now.timeIntervalSince($0) > 6 * 60 * 60 }) ?? true,
            send(.stillnessNudge) != nil
        else { return }
        defaults.set(now, forKey: Self.cueKey)
        WhoopRuntimeDiagnostics.shared.recordEvent("strap wake cue requested", at: now)
    }

    /// Stored history is the only sleep signal, so read it every minute inside the window.
    func refreshDelay(_ usual: Duration) -> Duration {
        let now = clock()
        let delay = activity.refresh(usual, now: now)
        guard let fire = nextFire(now) else { return delay }
        let untilWindow = fire.timeIntervalSince(now) - WhoopWakePolicy.window
        return min(delay, untilWindow > 60 ? .seconds(untilWindow) : .seconds(60))
    }
}
