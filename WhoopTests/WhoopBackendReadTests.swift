import SQLite3
import XCTest

@testable import Whoop

final class WhoopBackendReadTests: XCTestCase {
    func testScalarEmptyNullAndZeroAreDistinctAndBindingsChecked() throws {
        var candidate: OpaquePointer?
        XCTAssertEqual(sqlite3_open(":memory:", &candidate), SQLITE_OK)
        let database = try XCTUnwrap(candidate)
        defer { sqlite3_close(database) }
        XCTAssertEqual(try SQLiteRead.integer(database, sql: "SELECT 0"), .value(0))
        XCTAssertEqual(try SQLiteRead.integer(database, sql: "SELECT NULL"), .null)
        XCTAssertEqual(try SQLiteRead.integer(database, sql: "SELECT 1 WHERE 0"), .noRow)
        XCTAssertThrowsError(try SQLiteRead.requiredInteger(database, sql: "SELECT NULL"))
        XCTAssertThrowsError(try SQLiteRead.integer(database, sql: "SELECT 1 UNION ALL SELECT 2"))
        XCTAssertThrowsError(try SQLiteRead.integer(database, sql: "SELECT ?"))
        XCTAssertThrowsError(try SQLiteRead.integer(database, sql: "SELECT missing"))
        XCTAssertEqual(try SQLiteRead.integer(database, sql: "SELECT length(?)", bindings: [.blob(Data())]), .value(0))
        XCTAssertEqual(try SQLiteRead.text(database, sql: "SELECT ?", bindings: [.text("value")]), .value("value"))
    }

    func testFailureAfterFourRowsNeverReturnsPrefixAndFinalizesStatement() throws {
        var candidate: OpaquePointer?
        XCTAssertEqual(sqlite3_open(":memory:", &candidate), SQLITE_OK)
        let database = try XCTUnwrap(candidate)
        defer { sqlite3_close(database) }
        XCTAssertEqual(
            sqlite3_create_function_v2(
                database, "fail_on_five", 1, SQLITE_UTF8, nil,
                { context, _, arguments in
                    let value = sqlite3_value_int(arguments?[0])
                    if value == 5 {
                        sqlite3_result_error(context, "injected row five failure", -1)
                    } else {
                        sqlite3_result_int(context, value)
                    }
                }, nil, nil, nil), SQLITE_OK)
        let sql =
            "WITH RECURSIVE n(x) AS (VALUES(1) UNION ALL SELECT x+1 FROM n WHERE x<8) SELECT fail_on_five(x) FROM n"
        XCTAssertThrowsError(try SQLiteRead.rows(database, sql: sql, map: { sqlite3_column_int($0, 0) }))
        XCTAssertNil(sqlite3_next_stmt(database, nil))
        XCTAssertEqual(try SQLiteRead.requiredInteger(database, sql: "SELECT 12"), 12)
    }

    func testFailedHistoricalBackfillCannotWriteCompletionMarkerOrPublishPartialSleep() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = WhoopStore(
            databaseURL: directory.appendingPathComponent("fixture.sqlite3"), runBackgroundDecoding: false)
        defer {
            store.shutdownForTesting()
            try? FileManager.default.removeItem(at: directory)
        }
        try store.queue.sync {
            let database = try XCTUnwrap(store.database)
            XCTAssertTrue(store.execute("DELETE FROM whoop_store_metadata WHERE key='local-sleep-score-backfill'"))
            XCTAssertTrue(store.execute("ALTER TABLE whoop_historical_sample RENAME TO retained_history"))
            XCTAssertFalse(store.backfillLocalSleepScoresIfNeeded())
            XCTAssertEqual(try store.metadataValue(database: database, key: "local-sleep-score-backfill"), .noRow)
            let snapshot = store.analyzeLatestSleep(includeProvisional: true)
            XCTAssertNil(snapshot.finalizedRecord)
            XCTAssertFalse(snapshot.evaluatedProvisional)
            XCTAssertThrowsError(try store.scalarInt(database, sql: "SELECT COUNT(*) FROM missing"))
        }
    }

    func testModelOnlyUpdateIsAtomicAndPreservesPublishedInputs() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = WhoopStore(
            databaseURL: directory.appendingPathComponent("fixture.sqlite3"), runBackgroundDecoding: false)
        defer {
            store.shutdownForTesting()
            try? FileManager.default.removeItem(at: directory)
        }
        try store.queue.sync {
            let database = try XCTUnwrap(store.database)
            let previous = "whoop5_local_prior_materialized_6"
            let key = "local-sleep-score-backfill"
            for day in 1...3 {
                let record = DailyHealthRecord(
                    dateKey: "2026-01-0\(day)", sleepScore: 77, sleepDurationMinutes: 410,
                    hrvRMSSDMilliseconds: 58, restingHeartRateBPM: 55, sleepID: "s\(day)", cycleID: nil,
                    source: day == 1 ? "whoop_api" : previous, sourceArchive: nil, sourceUpdatedAt: "stamp",
                    sleepStartMinute: 15, sleepEndMinute: 450, sleepEfficiencyPercentage: 94)
                XCTAssertTrue(store.upsertDailyHealthRecord(record, database: database))
            }
            XCTAssertTrue(store.setMetadataValue(database: database, key: key, value: previous))
            XCTAssertTrue(store.execute("ALTER TABLE whoop_historical_sample RENAME TO retained_history"))
            let score = SleepScoreModelBundle.Prediction(
                score: 81, sleepNeedMinutes: 500,
                consistencyPercentage: 85, sufficiencyPercentage: 82)
            var count = 0
            XCTAssertFalse(
                store.rescoreMaterializedSleep(database: database, previousSource: previous) { _ in
                    count += 1
                    return count == 2 ? nil : score
                })
            XCTAssertEqual(count, 2)
            XCTAssertEqual(try store.metadataValue(database: database, key: key), .value(previous))
            XCTAssertEqual(
                try SQLiteRead.requiredInteger(
                    database, sql: "SELECT COUNT(*) FROM daily_health_metric WHERE sleep_score = 77"), 3)
            XCTAssertTrue(store.rescoreMaterializedSleep(database: database, previousSource: previous) { _ in score })
            XCTAssertEqual(try store.metadataValue(database: database, key: key), .value(WhoopStore.localSource))
            let rows = try SQLiteRead.integer(
                database,
                sql: """
                    SELECT COUNT(*) FROM daily_health_metric WHERE hrv_rmssd_milliseconds = 58
                    AND resting_heart_rate_bpm = 55 AND sleep_duration_minutes = 410 AND sleep_efficiency_percentage = 94
                    AND ((source = 'whoop_api' AND sleep_score = 77 AND source_updated_at = 'stamp')
                      OR (source = ? AND sleep_score = 81 AND sleep_need_minutes = 500))
                    """, bindings: [.text(WhoopStore.localSource)])
            XCTAssertEqual(rows, .value(3))
            XCTAssertFalse(store.backfillLocalSleepScoresIfNeeded())
        }
    }
}
