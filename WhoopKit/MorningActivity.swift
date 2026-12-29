import Foundation

/// An activity estimate only. Never used to score sleep, finalize a night or change an alarm.
struct MorningActivity: Codable {
    struct Minute: Codable {
        let index: Int
        var count = 0
        var asleep = 0
        var awake = 0
        var movement = 0
        var vigorous = 0
        var beats = 0
        var readings = 0

        mutating func add(_ sample: WhoopStillnessSample) {
            count += 1
            if sample.sleepState == 2 { asleep += 1 }
            if sample.sleepState < 2 { awake += 1 }
            if sample.acceleration >= 0.1 { movement += 1 }
            if sample.acceleration >= 0.3 { vigorous += 1 }
            if (30...220).contains(sample.heartRate) {
                beats += sample.heartRate
                readings += 1
            }
        }
    }

    struct Evidence: Codable, Equatable, Sendable {
        let end: Int
        let strong: Bool
    }

    private var latest = -1
    private var current = Minute(index: -1)
    private var history: [Minute] = []
    private(set) var evidence: Evidence?

    mutating func observe(_ sample: WhoopStillnessSample) {
        guard (0...4_294_967_295).contains(sample.timestamp), sample.receivedAt.isFinite,
            sample.timestamp <= sample.receivedAt + 5, (0...32).contains(sample.acceleration),
            (0...3).contains(sample.sleepState), Int(sample.timestamp) > latest
        else { return }
        latest = Int(sample.timestamp)
        let index = latest / 60
        if current.index != index {
            if current.count > 0 { close(current) }
            current = Minute(index: index)
        }
        current.add(sample)
    }

    /// One second per observation. A missing minute breaks the window. Require
    /// a personal baseline from the two hours immediately preceding the window.
    mutating func close(_ minute: Minute) {
        history.removeAll { $0.index <= minute.index - 125 }
        history.append(minute)
        let recent = history.suffix(5)
        guard recent.count == 5, recent.first?.index == minute.index - 4,
            recent.allSatisfy({ $0.count >= 45 && $0.readings >= 30 }),
            recent.reduce(0, { $0 + $1.asleep }) <= 5
        else { return }
        let baseline = history.dropLast(5).filter { $0.asleep >= 45 && $0.readings >= 30 }
        guard baseline.count >= 20 else { return }
        func pulse(_ minutes: some Sequence<Minute>) -> Double {
            Double(minutes.reduce(0, { $0 + $1.beats })) / Double(minutes.reduce(0, { $0 + $1.readings }))
        }
        let rise = pulse(recent) - pulse(baseline)
        let moving = recent.filter { $0.movement >= 4 }.count
        let strong =
            (moving >= 4 && rise >= 8 && recent.reduce(0, { $0 + $1.vigorous }) >= 5)
            || (moving >= 3 && recent.reduce(0, { $0 + $1.awake }) >= 180)
        guard strong || (moving >= 3 && rise >= 6) || (moving >= 4 && recent.reduce(0, { $0 + $1.movement }) >= 60)
        else { return }
        let end = (minute.index + 1) * 60
        if !strong, let evidence, evidence.strong, end - evidence.end < 1200 { return }
        evidence = Evidence(end: end, strong: strong)
    }

    func fresh(at now: Date, calendar: Calendar = .current) -> Evidence? {
        guard let evidence, (0...1200).contains(now.timeIntervalSince1970 - Double(evidence.end)),
            let start = calendar.date(bySettingHour: 4, minute: 0, second: 0, of: now),
            Double(evidence.end) >= start.timeIntervalSince1970 + 300, calendar.component(.hour, from: now) < 12
        else { return nil }
        return evidence
    }

    func refresh(_ usual: Duration, at now: Date, calendar: Calendar = .current) -> Duration {
        let hour = calendar.component(.hour, from: now)
        guard (4..<12).contains(hour), fresh(at: now, calendar: calendar)?.strong != true,
            history.contains(where: { $0.asleep >= 45 && now.timeIntervalSince1970 - Double($0.index * 60) < 7200 })
        else { return usual }
        return min(usual, .seconds(90))
    }
}
