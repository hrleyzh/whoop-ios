import XCTest

@testable import Whoop

final class WhoopAlarmPlannerTests: XCTestCase {
    private var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/Toronto")!
        return calendar
    }

    private func date(_ day: Int, _ hour: Int, _ minute: Int = 0) -> Date {
        calendar.date(from: DateComponents(year: 2026, month: 12, day: day, hour: hour, minute: minute))!
    }

    private func daily(updatedAt: Date?) -> WhoopAlarm {
        WhoopAlarm(isEnabled: true, hour: 7, minute: 30, updatedAt: updatedAt)
    }

    func testNewerOutsideRequestReplacesOnlyItsOccurrence() {
        let request = WhoopOutsideAlarmRequest(id: "a", at: date(9, 6), requestedAt: date(8, 22))
        let phone = daily(updatedAt: date(1, 12))
        let plan = WhoopAlarmPlanner.plan(phone: phone, request: request, strap: nil, now: date(8, 23), calendar: calendar)
        XCTAssertEqual(plan, WhoopAlarmPlan(at: date(9, 6), source: .outside, requestID: "a"))

        // After it rang, the daily alarm comes back; it was never overwritten.
        let after = WhoopAlarmPlanner.plan(phone: phone, request: request, strap: nil, now: date(9, 6, 3), calendar: calendar)
        XCTAssertEqual(after, WhoopAlarmPlan(at: date(9, 7, 30), source: .phone, requestID: nil))
        XCTAssertEqual(WhoopAlarmPlanner.state(phone: phone, request: request, strap: nil, now: date(9, 6, 3)), .passed)
    }

    func testPhoneChangeAfterRequestWins() {
        let request = WhoopOutsideAlarmRequest(id: "a", at: date(9, 6), requestedAt: date(8, 20))
        let phone = daily(updatedAt: date(8, 21))
        XCTAssertEqual(WhoopAlarmPlanner.state(phone: phone, request: request, strap: nil, now: date(8, 22)), .superseded)
        let plan = WhoopAlarmPlanner.plan(phone: phone, request: request, strap: nil, now: date(8, 22), calendar: calendar)
        XCTAssertEqual(plan.source, .phone)
    }

    func testOnlyAnAcknowledgedMatchingStrapAlarmCountsAsApplied() {
        let request = WhoopOutsideAlarmRequest(id: "b", at: date(9, 6), requestedAt: date(8, 22))
        let phone = daily(updatedAt: nil)
        XCTAssertEqual(WhoopAlarmPlanner.state(phone: phone, request: request, strap: nil, now: date(8, 23)), .waiting)

        let older = WhoopStrapAlarm(at: date(9, 6), source: .outside, requestID: "a", since: date(8, 21), checkedAt: date(8, 21))
        XCTAssertEqual(WhoopAlarmPlanner.state(phone: phone, request: request, strap: older, now: date(8, 23)), .waiting)

        let otherTime = WhoopStrapAlarm(at: date(9, 7), source: .outside, requestID: "b", since: date(8, 22), checkedAt: date(8, 22))
        XCTAssertEqual(WhoopAlarmPlanner.state(phone: phone, request: request, strap: otherTime, now: date(8, 23)), .waiting)

        let exact = WhoopStrapAlarm(at: date(9, 6), source: .outside, requestID: "b", since: date(8, 22), checkedAt: date(8, 22))
        XCTAssertEqual(WhoopAlarmPlanner.state(phone: phone, request: request, strap: exact, now: date(8, 23)), .applied)
    }

    func testWithdrawnRequestFallsBackToPhoneOrOff() {
        let request = WhoopOutsideAlarmRequest(id: "c", at: nil, requestedAt: date(8, 22))
        XCTAssertEqual(WhoopAlarmPlanner.state(phone: daily(updatedAt: nil), request: request, strap: nil, now: date(8, 23)), .cleared)
        let off = WhoopAlarm(isEnabled: false, hour: 7, minute: 0)
        let plan = WhoopAlarmPlanner.plan(phone: off, request: request, strap: nil, now: date(8, 23), calendar: calendar)
        XCTAssertEqual(plan, WhoopAlarmPlan(at: nil, source: nil, requestID: nil))
        XCTAssertEqual(plan.command, .disableAlarm)
    }

    func testOlderSavedAlarmWithoutTimestampDecodes() throws {
        let data = Data(#"{"isEnabled":true,"hour":7,"minute":0}"#.utf8)
        let alarm = try JSONDecoder().decode(WhoopAlarm.self, from: data)
        XCTAssertNil(alarm.updatedAt)
    }
}
