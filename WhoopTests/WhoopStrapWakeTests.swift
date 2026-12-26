import XCTest

@testable import Whoop

final class WhoopStrapWakeTests: XCTestCase {
    private let day = Date(timeIntervalSince1970: 1_800_000_000 - 1_800_000_000.truncatingRemainder(dividingBy: 86_400))
    private func at(_ hour: Double) -> Date { day.addingTimeInterval(hour * 3600) }

    private func night(from start: Double, to end: Double) -> WhoopWakePolicy {
        var policy = WhoopWakePolicy()
        for time in stride(from: at(start).timeIntervalSince1970, to: at(end).timeIntervalSince1970, by: 6) {
            policy.observe(at: time, asleep: true)
        }
        return policy
    }

    func testLateNightMovesTheWakeAtMostHalfAnHour() {
        XCTAssertEqual(night(from: 2, to: 9).fire(planned: at(11)), at(11))
        XCTAssertEqual(night(from: 3.1, to: 9).fire(planned: at(11)), at(11.25))
        XCTAssertEqual(night(from: 5, to: 9).fire(planned: at(11)), at(11.5))
        XCTAssertEqual(WhoopWakePolicy().fire(planned: at(11)), at(11))
    }

    func testStirringNeedsTheWindowEnoughSleepAndSeveralSamples() {
        var policy = night(from: 2, to: 10.75)
        let now = at(10.76)
        XCTAssertFalse(policy.isStirring(now: now, fire: at(11)))
        for step in 1...3 { policy.observe(at: at(10.75).timeIntervalSince1970 + Double(step) * 6, asleep: false) }
        XCTAssertTrue(policy.isStirring(now: now, fire: at(11)))
        XCTAssertFalse(policy.isStirring(now: now, fire: at(12)))
        XCTAssertFalse(policy.isStirring(now: at(11), fire: at(11)))

        var short = night(from: 4, to: 10.75)
        for step in 1...3 { short.observe(at: at(10.75).timeIntervalSince1970 + Double(step) * 6, asleep: false) }
        XCTAssertFalse(short.isStirring(now: now, fire: at(11)))
    }

    func testBriefWakeKeepsTheOnsetAndANewNightResetsIt() {
        var policy = night(from: 1, to: 4)
        policy.observe(at: at(5).timeIntervalSince1970, asleep: true)
        XCTAssertEqual(policy.onset, at(1).timeIntervalSince1970)
        policy.observe(at: at(25).timeIntervalSince1970, asleep: true)
        XCTAssertEqual(policy.onset, at(25).timeIntervalSince1970)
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

        WhoopAlarmStore.save(WhoopAlarm(isEnabled: true, hour: 11, minute: 0), to: defaults)
        let fire = try XCTUnwrap(WhoopAlarm(isEnabled: true, hour: 11, minute: 0).nextFire(after: now))
        now = fire.addingTimeInterval(-9 * 3600)
        wake.arm()
        XCTAssertEqual(sent, [.setAlarm(unix: UInt32(fire.timeIntervalSince1970))])
        sent = []
        for second in stride(from: 0.0, to: 8.75 * 3600, by: 6) {
            let time = now.timeIntervalSince1970 + second
            wake.observe(.init(timestamp: time, receivedAt: time, acceleration: 0, sleepState: 2))
        }
        now = fire.addingTimeInterval(-14 * 60)
        for step in 1...4 {
            let time = now.timeIntervalSince1970 - 30 + Double(step) * 6
            wake.observe(.init(timestamp: time, receivedAt: time, acceleration: 1, sleepState: 0))
        }
        wake.historyCompleted()
        wake.historyCompleted()
        XCTAssertEqual(sent, [.stillnessNudge])
        XCTAssertEqual(wake.refreshDelay(.seconds(900)), .seconds(60))
    }
}
