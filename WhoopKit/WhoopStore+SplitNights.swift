import Foundation
import SQLite3

/// Nights left blank, or stored with their long break counted as sleep.
extension WhoopStore {
    static let missedSplitNightKey = "missed-split-nights"
    /// 2: nights the first pass stored with a quiet break counted as sleep.
    static let missedSplitNightVersion = "2"
    static let missedSplitNightWindow: TimeInterval = 21 * 24 * 60 * 60

    /// Runs once per version, from samples already on the phone. Adds days that
    /// have no night and rewrites split nights; other stored nights are never
    /// touched. The newest sleep is left to live analysis, which may still see it
    /// continue.
    @discardableResult
    func publishMissedSplitNightsIfNeeded(now: Date = .now) -> Bool {
        guard let database,
            let marker = try? metadataValue(database: database, key: Self.missedSplitNightKey),
            marker != .value(Self.missedSplitNightVersion),
            completedOffloadCoversLatestHistory(database: database),
            let rows = try? recentHistoricalRows(now: now, window: Self.missedSplitNightWindow),
            let latest = rows.last
        else { return false }
        let settled = Self.sleepCandidates(in: rows, latest: latest, latestSampleIsCurrent: false).filter {
            $0.meetsEvidenceGates
                && $0.secondsSinceLastAsleep > WhoopAutomaticSleepPolicy.splitNightReopenWindow
        }
        guard execute("BEGIN IMMEDIATE") else { return false }
        do {
            var published = false
            for candidate in settled
            where try candidate.isSplitNight || !hasNight(on: candidate.dateKey, database: database) {
                let record = try derivedRecord(for: candidate, now: now)
                guard record.hasCompletePrimarySleepMetrics else { continue }
                guard upsertLocalDailyHealthRecord(record, database: database) else {
                    execute("ROLLBACK")
                    return false
                }
                published = true
            }
            guard
                setMetadataValue(
                    database: database, key: Self.missedSplitNightKey, value: Self.missedSplitNightVersion),
                execute("COMMIT")
            else {
                execute("ROLLBACK")
                return false
            }
            return published
        } catch {
            execute("ROLLBACK")
            return false
        }
    }

    private func hasNight(on dateKey: String, database: OpaquePointer) throws -> Bool {
        let stored = try SQLiteRead.text(
            database, sql: "SELECT date_key FROM daily_health_metric WHERE date_key = ? LIMIT 1",
            bindings: [.text(dateKey)])
        return stored != .noRow
    }
}
