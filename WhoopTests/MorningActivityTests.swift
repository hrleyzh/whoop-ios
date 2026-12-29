import XCTest

@testable import Whoop

final class MorningActivityTests: XCTestCase {
    private let start = 30_000_000 - 30_000_000 % 1440 + 420
    private var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        return calendar
    }

    private func at(_ minutes: Int) -> Date { Date(timeIntervalSince1970: Double((start + minutes) * 60)) }

    private func replay(
        minutes: Int = 5, baseline: Int = 20, moving: Int = 4, rise: Int = 8, missing: Int? = nil, state: Int = 3
    ) -> MorningActivity {
        var activity = MorningActivity()
        for minute in -baseline...minutes where minute != missing {
            for second in 0..<60 {
                let time = at(minute).timeIntervalSince1970 + Double(second)
                let sample = WhoopStillnessSample(
                    timestamp: time, receivedAt: time + 30,
                    acceleration: (0..<moving).contains(minute) && second < 8 ? 0.4 : 0,
                    sleepState: minute < 0 ? 2 : state, heartRate: minute < 0 ? 60 : 60 + rise)
                activity.observe(sample)
                activity.observe(sample)
            }
        }
        return activity
    }

    func testNeedsSustainedEvidenceAndRecentSleep() {
        XCTAssertNil(replay(minutes: 4).evidence)
        XCTAssertNil(replay(baseline: 19).evidence)
        XCTAssertNil(replay(moving: 0).evidence)
        XCTAssertNil(replay(rise: 0).evidence)
        XCTAssertNil(replay(missing: 2).evidence)
        XCTAssertNil(replay(state: 2).evidence)
        XCTAssertEqual(replay(moving: 3).evidence?.strong, false)
        XCTAssertEqual(replay().evidence?.strong, true)
        XCTAssertEqual(replay(moving: 3, rise: 0, state: 0).evidence?.strong, true)
    }

    func testEvidenceExpiresAndSurvivesRestart() throws {
        let saved = try JSONEncoder().encode(replay())
        let activity = try JSONDecoder().decode(MorningActivity.self, from: saved)
        XCTAssertNil(activity.fresh(at: at(4), calendar: calendar))
        XCTAssertEqual(activity.fresh(at: at(6), calendar: calendar)?.end, (start + 5) * 60)
        XCTAssertNil(activity.fresh(at: at(26), calendar: calendar))
        XCTAssertNil(activity.fresh(at: at(1446), calendar: calendar))
    }

    func testFasterMorningUpdatesRespectEarlierRequests() {
        let quiet = replay(moving: 0)
        XCTAssertEqual(quiet.refresh(.seconds(900), at: at(6), calendar: calendar), .seconds(90))
        XCTAssertEqual(quiet.refresh(.seconds(30), at: at(6), calendar: calendar), .seconds(30))
        XCTAssertEqual(quiet.refresh(.seconds(900), at: at(306), calendar: calendar), .seconds(900))
        XCTAssertEqual(replay().refresh(.seconds(900), at: at(6), calendar: calendar), .seconds(900))
    }
}
