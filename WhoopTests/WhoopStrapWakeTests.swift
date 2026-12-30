import XCTest

@testable import Whoop

final class WhoopStrapWakeTests: XCTestCase {
    private let tuning = WhoopWakeTuning()
    private let day = Calendar.current.startOfDay(for: Date(timeIntervalSince1970: 1_800_000_000))
    private func at(_ hour: Double) -> Date { day.addingTimeInterval(hour * 3600) }

    private func sleep(_ policy: inout WhoopWakePolicy, from start: Double, to end: Double) {
        for time in stride(from: at(start).timeIntervalSince1970, to: at(end).timeIntervalSince1970, by: 6) {
            policy.observe(at: time, asleep: true)
        }
    }

    private func awake(_ policy: inout WhoopWakePolicy, from start: Double, minutes: Double) {
        for second in 1...Int(minutes * 60) {
            policy.observe(at: at(start).timeIntervalSince1970 + Double(second), asleep: false)
        }
    }

    private func night(from start: Double, to end: Double) -> WhoopWakePolicy {
        var policy = WhoopWakePolicy()
        sleep(&policy, from: start, to: end)
        return policy
    }

    func testAFreeMorningFollowsTheNightNotTheClock() {
        let cap = at(11.5)
        XCTAssertEqual(WhoopWakePolicy().fire(cap: cap, tuning: tuning), cap)
        // Same answer all night, 7.5 hours asleep plus an hour.
        for end in [3.0, 6, 8.5, 9.5] {
            XCTAssertEqual(
                night(from: 1.5, to: end).fire(cap: cap, tuning: tuning).timeIntervalSince(at(10)), 0, accuracy: 301)
        }
        XCTAssertEqual(night(from: 5, to: 9).fire(cap: cap, tuning: tuning), cap)
        XCTAssertEqual(night(from: -2, to: 7).fire(cap: cap, tuning: tuning), at(9.5))
        // Forty minutes awake in the night are added back.
        var broken = night(from: 1.5, to: 4)
        awake(&broken, from: 4, minutes: 39)
        sleep(&broken, from: 4 + 40.0 / 60, to: 7)
        XCTAssertEqual(
            broken.fire(cap: cap, tuning: tuning).timeIntervalSince(at(10 + 40.0 / 60)), 0, accuracy: 301)
    }

    func testShortNightsRaiseTheNeed() {
        var policy = WhoopWakePolicy()
        for index in 0..<4 { sleep(&policy, from: Double(index * 24 + 2), to: Double(index * 24 + 7) + 0.5) }
        XCTAssertEqual(policy.nights.count, 3)
        XCTAssertEqual(policy.need(tuning) / 3600, 8, accuracy: 0.02)
        XCTAssertEqual(night(from: 2, to: 7).need(tuning) / 3600, 7.5)
    }

    func testStirringCountsAfterEnoughSleepOrJustBeforeAnExactWake() {
        var rested = night(from: 1.5, to: 9.6)
        awake(&rested, from: 9.6, minutes: 1)
        XCTAssertFalse(rested.isStirring(now: at(9.6 + 1.0 / 60), fire: at(10), exact: false, tuning: tuning))
        awake(&rested, from: 9.6, minutes: 2.1)
        let now = at(9.6 + 2.1 / 60)
        XCTAssertTrue(rested.isStirring(now: now, fire: at(10), exact: false, tuning: tuning))
        XCTAssertTrue(rested.isStirring(now: now, fire: at(10.5), exact: true, tuning: tuning))
        XCTAssertFalse(rested.isStirring(now: now, fire: at(11.5), exact: true, tuning: tuning))
        XCTAssertFalse(rested.isStirring(now: now.addingTimeInterval(240), fire: at(10), exact: false, tuning: tuning))

        var short = night(from: 4, to: 9.6)
        awake(&short, from: 9.6, minutes: 2.1)
        XCTAssertFalse(short.isStirring(now: now, fire: at(10), exact: true, tuning: tuning))
        XCTAssertTrue(short.isStirring(now: now, fire: at(9.7), exact: true, tuning: tuning))

        var early = night(from: -2, to: 7)
        awake(&early, from: 7, minutes: 2.1)
        XCTAssertFalse(early.isStirring(now: at(7 + 2.1 / 60), fire: at(9.5), exact: false, tuning: tuning))
    }

    func testBuzzesAgainOnlyWhileStillAsleep() {
        var policy = night(from: 1.5, to: 10.1)
        XCTAssertEqual(policy.again(after: at(10), now: at(10.1), cap: at(11.5)), at(10).addingTimeInterval(600))
        XCTAssertNil(night(from: 1.5, to: 10).again(after: at(10), now: at(10.01), cap: at(11.5)))
        awake(&policy, from: 10.1, minutes: 1)
        XCTAssertNil(policy.again(after: at(10), now: at(10.12), cap: at(11.5)))
    }

    func testBeingUpNeedsHalfAnHourOnCurrentSamples() {
        var policy = night(from: 2, to: 9)
        awake(&policy, from: 9, minutes: 20)
        XCTAssertFalse(policy.isUp(now: at(9.34), fire: at(11), tuning: tuning))
        awake(&policy, from: 9, minutes: 31)
        XCTAssertTrue(policy.isUp(now: at(9.52), fire: at(11), tuning: tuning))
        XCTAssertFalse(policy.isUp(now: at(10), fire: at(11), tuning: tuning))
        XCTAssertFalse(policy.isUp(now: at(9.52), fire: at(35), tuning: tuning))
        var rested = night(from: 1, to: 9)
        awake(&rested, from: 9, minutes: 11)
        XCTAssertTrue(rested.isUp(now: at(9.19), fire: at(11), tuning: tuning))
    }

    func testAShortSecondSleepStillCountsAsUpLateInTheMorning() {
        var policy = night(from: 0.75, to: 3.5)
        awake(&policy, from: 3.5, minutes: 214)
        sleep(&policy, from: 7.1, to: 8.4)
        awake(&policy, from: 8.4, minutes: 31)
        XCTAssertTrue(policy.isUp(now: at(8.93), fire: at(11.5), tuning: tuning))
        var nap = night(from: -2, to: -1.8)
        awake(&nap, from: -1.8, minutes: 31)
        XCTAssertFalse(nap.isUp(now: at(-1.27), fire: at(11.5), tuning: tuning))
    }

    func testTheFirmBuzzWaitsWhileHeIsAlreadyAwake() {
        var policy = night(from: 1.5, to: 10)
        let before = policy.fire(cap: at(11.5), tuning: tuning)
        awake(&policy, from: 10, minutes: 3)
        let after = policy.fire(cap: at(11.5), tuning: tuning)
        XCTAssertTrue(after >= at(10).addingTimeInterval(11 * 60))
        XCTAssertTrue(after > before)
        XCTAssertTrue(after <= at(10.35))
    }

    func testTuningRejectsAnythingItDoesNotKnow() {
        XCTAssertEqual(WhoopWakeTuning().applying("need=7,wait=90")?.need, 7)
        XCTAssertEqual(WhoopWakeTuning().applying("need=7,wait=90")?.wait, 90)
        for bad in ["need=20", "sleep=7", "need", "need=x"] { XCTAssertNil(WhoopWakeTuning().applying(bad)) }
    }

    @MainActor
    func testAnExactWakeReplacesOnlyThatDaysDailyWake() throws {
        let suite = "strap-dates-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let calendar = Calendar.current
        let midnight = calendar.startOfDay(for: Date(timeIntervalSince1970: 1_800_000_000))
        let exact = try XCTUnwrap(calendar.date(bySettingHour: 9, minute: 59, second: 0, of: midnight))
        let nextDay = try XCTUnwrap(calendar.date(byAdding: .day, value: 1, to: midnight))
        let daily = try XCTUnwrap(calendar.date(bySettingHour: 11, minute: 0, second: 0, of: nextDay))
        WhoopAlarmStore.applyLaunchArguments(["Whoop", "--strap-alarm", "11:00"], to: defaults)
        WhoopAlarmStore.applyLaunchArguments(
            ["Whoop", "--strap-dates", "\(Int(exact.timeIntervalSince1970))"], to: defaults)
        XCTAssertEqual(WhoopAlarmStore.load(from: defaults).hour, 11)

        var now = midnight.addingTimeInterval(1800)
        var sent: [WhoopCommand] = []
        let wake = WhoopStrapWake(
            send: {
                sent.append($0)
                return 1
            }, defaults: defaults, clock: { now })
        // Asleep late enough that a daily wake would move. An exact one doesn't.
        for second in stride(from: 3.0 * 3600, to: 9 * 3600, by: 6) {
            let time = midnight.timeIntervalSince1970 + second
            wake.observe(.init(timestamp: time, receivedAt: time, acceleration: 0, sleepState: 2))
        }
        wake.arm()
        now = exact.addingTimeInterval(181)
        wake.arm()
        XCTAssertEqual(
            sent,
            [
                .setAlarm(unix: UInt32(exact.timeIntervalSince1970)),
                .setAlarm(unix: UInt32(daily.timeIntervalSince1970)),
            ])
        WhoopAlarmStore.applyLaunchArguments(["Whoop", "--strap-alarm", "10:45"], to: defaults)
        XCTAssertEqual(WhoopAlarmStore.load(from: defaults).dates, [exact])
        WhoopAlarmStore.applyLaunchArguments(["Whoop", "--strap-dates", "off"], to: defaults)
        XCTAssertEqual(WhoopAlarmStore.load(from: defaults).dates, [])
        XCTAssertNil(WhoopAlarm.dates(fromLaunchArguments: ["Whoop", "--strap-dates", "1800000000,x"]))
    }

    @MainActor
    func testASlowStrapClockGetsItsOwnTimeAndIsNotOverwritten() throws {
        let suite = "strap-clock-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        WhoopAlarmStore.save(WhoopAlarm(isEnabled: true, hour: 11, minute: 0), to: defaults)
        var now = at(9)
        var sent: [WhoopCommand] = []
        func strap() -> WhoopStrapWake {
            WhoopStrapWake(
                send: {
                    sent.append($0)
                    return 1
                }, defaults: defaults, clock: { now })
        }
        let wake = strap()
        wake.arm()
        wake.persisted(.init(envelopes: []), worn: true, clockOffset: 76)
        wake.historyCompleted()
        let today = UInt32(at(11).timeIntervalSince1970)
        XCTAssertEqual(sent, [.setAlarm(unix: today), .setAlarm(unix: today - 76)])
        // A read, a reconnect and a relaunch right after the wake must not replace it.
        sent = []
        now = at(11).addingTimeInterval(40)
        wake.historyCompleted()
        wake.arm()
        strap().arm()
        XCTAssertTrue(sent.isEmpty)
        now = at(11).addingTimeInterval(200)
        wake.arm()
        XCTAssertEqual(sent, [.setAlarm(unix: UInt32(at(35).timeIntervalSince1970) - 76)])
    }

    @MainActor
    func testNoCueOnceTheFirmBuzzHasGone() throws {
        let suite = "strap-cue-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        WhoopAlarmStore.save(WhoopAlarm(isEnabled: true, hour: 11, minute: 30), to: defaults)
        var now = at(1.5)
        var sent: [WhoopCommand] = []
        let wake = WhoopStrapWake(
            send: {
                sent.append($0)
                return 1
            }, defaults: defaults, clock: { now })
        func feed(until end: Date, state: Int) {
            while now < end {
                now += 1
                let time = now.timeIntervalSince1970
                wake.observe(.init(timestamp: time, receivedAt: time, acceleration: 0, sleepState: state))
            }
            wake.historyCompleted()
        }
        feed(until: at(9.9), state: 2)
        guard case .setAlarm(let unix)? = sent.last else { return XCTFail("no wake armed") }
        let fire = Date(timeIntervalSince1970: Double(unix))
        feed(until: fire.addingTimeInterval(20), state: 2)
        feed(until: fire.addingTimeInterval(200), state: 0)
        XCTAssertFalse(sent.contains(.wakeCue))
    }

    private static func envelope(_ bytes: [UInt8]) -> WhoopPacketEnvelope {
        .proprietary(
            packet: Data(bytes), peripheralID: UUID(), characteristicUUID: "synthetic",
            offloadSessionID: nil, deliveredAt: .now, proprietaryOrdinal: 1)
    }

    func testReadsWhatTheStrapReports() {
        func outcome(_ hex: String) -> String? {
            var bytes = stride(from: 0, to: hex.count, by: 2).compactMap { offset -> UInt8? in
                let start = hex.index(hex.startIndex, offsetBy: offset)
                return UInt8(hex[start..<hex.index(start, offsetBy: 2)], radix: 16)
            }
            WhoopTestFrameFactory.finishChecksums(&bytes)
            return WhoopStrapWake.outcome(Self.envelope(bytes))
        }
        XCTAssertEqual(outcome("aa010c0001002711248b42010104010000000000"), "strap wake accepted")
        XCTAssertEqual(outcome("aa010c0001002711248b4201000a010000000000")?.hasPrefix("strap wake rejected"), true)
        XCTAssertEqual(
            outcome("aa011400010021b1300039000000346b000000000000000000000000")?.hasPrefix("strap wake buzzed at"), true
        )
        XCTAssertNil(outcome("aa011400010021b1300038000000346b000000000000000000000000"))
    }

    func testBriefWakeKeepsTheOnsetAndANewNightResetsIt() {
        var policy = night(from: 1, to: 4)
        policy.observe(at: at(5).timeIntervalSince1970, asleep: true)
        XCTAssertEqual(policy.onset, at(1).timeIntervalSince1970)
        policy.observe(at: at(25).timeIntervalSince1970, asleep: true)
        XCTAssertEqual(policy.onset, at(25).timeIntervalSince1970)
        XCTAssertEqual(policy.slept, 0)
    }

    @MainActor
    func testArmsTheStrapCuesOnceAndStaysSilentWhileOff() throws {
        let suite = "strap-wake-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var sent: [WhoopCommand] = []
        var now = Date.now
        let wake = WhoopStrapWake(
            send: {
                sent.append($0)
                return 1
            }, defaults: defaults, clock: { now })
        wake.arm()
        wake.historyCompleted()
        XCTAssertTrue(sent.isEmpty)
        XCTAssertEqual(wake.refreshDelay(.seconds(900)), .seconds(900))

        WhoopAlarmStore.save(WhoopAlarm(isEnabled: true, hour: 11, minute: 30), to: defaults)
        now = at(0)
        wake.arm()
        XCTAssertEqual(sent, [.setAlarm(unix: UInt32(at(11.5).timeIntervalSince1970))])
        XCTAssertEqual(wake.refreshDelay(.seconds(900)), .seconds(900))
        sent = []
        func feed(from start: Double, seconds: Int, state: Int) {
            for second in 1...seconds {
                let time = at(start).timeIntervalSince1970 + Double(second)
                wake.observe(.init(timestamp: time, receivedAt: time, acceleration: 0, sleepState: state))
            }
        }
        feed(from: 1.5, seconds: 29_000, state: 2)
        now = at(1.5).addingTimeInterval(29_000)
        wake.historyCompleted()
        guard case .setAlarm(let unix)? = sent.first else { return XCTFail("no wake armed") }
        XCTAssertEqual(Double(unix), at(10).timeIntervalSince1970, accuracy: 301)
        XCTAssertEqual(sent.count, 1)
        XCTAssertEqual(wake.refreshDelay(.seconds(900)), .seconds(60))
        feed(from: 1.5 + 29_000.0 / 3600, seconds: 125, state: 0)
        now = now.addingTimeInterval(125)
        wake.historyCompleted()
        wake.historyCompleted()
        XCTAssertEqual(sent.dropFirst(), [.wakeCue])
        // Up ten minutes later: nothing more today.
        sent = []
        feed(from: 1.5 + 29_125.0 / 3600, seconds: 610, state: 3)
        now = now.addingTimeInterval(610)
        wake.historyCompleted()
        XCTAssertEqual(sent, [.setAlarm(unix: UInt32(at(35.5).timeIntervalSince1970))])
    }
}
