import CryptoKit
import Foundation
import OSLog
import SQLite3

/// Local sleep and recovery score backfills and analysis.
extension WhoopStore {
    /// Replays retained raw sleep-state evidence for each materialization
    /// version. Without this, an app update would fix future nights but leave
    /// the handful of locally scored pre-update nights on the old duration-only
    /// formula forever merely because they fell outside the 48-hour live window.
    /// Returns whether any night was rewritten, so Recovery can follow.
    @discardableResult
    func backfillLocalSleepScoresIfNeeded() -> Bool {
        guard let database,
            let marker = try? metadataValue(database: database, key: "local-sleep-score-backfill"),
            marker != .value(Self.localSource)
        else { return false }
        if case .value(let previous) = marker,
            previous.hasPrefix(Self.localSourcePrefix), previous.hasSuffix(Self.sleepMaterialization),
            let model = Self.bundledSleepScoreModel
        {
            return rescoreMaterializedSleep(database: database, previousSource: previous, predict: model.prediction)
        }
        let sql = """
            SELECT \(Self.historicalRowColumns)
            FROM whoop_historical_sample
            WHERE peripheral_id = (
                SELECT peripheral_id FROM whoop_historical_sample
                ORDER BY sample_at DESC LIMIT 1
            )
            ORDER BY sample_at ASC
            """
        guard let rows = try? SQLiteRead.rows(database, sql: sql, map: Self.historicalRow) else { return false }
        guard let latest = rows.last, execute("BEGIN IMMEDIATE") else { return false }
        let ranges = WhoopBackfillPlanner.indexedSleepRanges(
            in: rows,
            timestamp: { $0.timestamp },
            isAsleep: { $0.sleepState == .asleep }
        )
        do {
            var rewrote = false
            for range in ranges {
                let session = Array(rows[range.sessionRange])
                let group = range.asleepIndices.map { rows[$0] }
                guard let first = group.first, let last = group.last else { continue }
                let cadence = Self.cadenceSeconds(of: session)
                let candidate = SleepCandidate(
                    sessionRows: session,
                    asleepRows: group,
                    firstSleep: first,
                    lastSleep: last,
                    latest: latest,
                    latestSampleIsCurrent: false,
                    cadenceSeconds: cadence,
                    sleepSeconds: Self.elapsedSeconds(across: group, cadence: cadence),
                    bridgedSleepSeconds: WhoopQuietUpPolicy.bridgedSleepSeconds(
                        session: session, cadence: cadence),
                    sessionCoverage: Self.observedFraction(of: session, cadence: cadence),
                    wakeSeconds: 0
                )
                guard candidate.meetsEvidenceGates,
                    try Self.shouldDerive(candidate: candidate, database: database)
                else { continue }
                guard
                    updateLocalSleepScore(
                        try derivedRecord(for: candidate, now: .now), database: database
                    )
                else {
                    execute("ROLLBACK")
                    return false
                }
                rewrote = true
            }
            guard
                setMetadataValue(
                    database: database, key: "local-sleep-score-backfill", value: Self.localSource
                ), execute("COMMIT")
            else {
                execute("ROLLBACK")
                return false
            }
            return rewrote
        } catch {
            execute("ROLLBACK")
            return false
        }
    }

    /// When only the model changes, the published duration, timing and efficiency
    /// already passed the evidence gates. Read one row per night, preserving the
    /// observations and official scores. A failed pass keeps the old marker.
    func rescoreMaterializedSleep(
        database: OpaquePointer, previousSource: String,
        predict: ([Double]) -> SleepScoreModelBundle.Prediction?
    ) -> Bool {
        guard execute("BEGIN IMMEDIATE") else { return false }
        var committed = false
        defer { if !committed { _ = execute("ROLLBACK") } }
        let read = """
            SELECT date_key, sleep_duration_minutes, sleep_efficiency_percentage,
                   sleep_start_minute, sleep_end_minute
            FROM daily_health_metric WHERE source = ? ORDER BY date_key
            """
        let write = """
            UPDATE daily_health_metric
            SET sleep_score = ?, sleep_need_minutes = ?, sleep_consistency_percentage = ?,
                sleep_sufficiency_percentage = ?, source = ?, source_updated_at = ?, imported_at = ?
            WHERE date_key = ? AND source = ?
            """
        do {
            let nights: [SleepScoreNight] = try SQLiteRead.rows(
                database, sql: read, bindings: [.text(previousSource)]
            ) { row in
                guard let key = textColumn(row, 0), DayKey(rawValue: key) != nil,
                    let duration = doubleColumn(row, 1), let efficiency = doubleColumn(row, 2),
                    let start = doubleColumn(row, 3), let end = doubleColumn(row, 4)
                else { throw StoreError.queryFailed("Missing materialized sleep input") }
                return SleepScoreNight(
                    dateKey: key, durationMinutes: duration,
                    efficiencyPercentage: efficiency, startMinute: start, endMinute: end)
            }
            var pointer: OpaquePointer?
            guard sqlite3_prepare_v2(database, write, -1, &pointer, nil) == SQLITE_OK,
                let statement = pointer
            else { return false }
            defer { sqlite3_finalize(statement) }
            let now = Date()
            let stamp = ISO8601DateFormatter().string(from: now)
            for night in nights {
                let history = try scoreHistory(before: night.dateKey)
                let features = SleepScoreFeatureBuilder.features(current: night, history: history)
                guard let result = predict(features) else { return false }
                sqlite3_reset(statement)
                sqlite3_bind_double(statement, 1, result.score)
                sqlite3_bind_double(statement, 2, result.sleepNeedMinutes)
                sqlite3_bind_double(statement, 3, result.consistencyPercentage)
                sqlite3_bind_double(statement, 4, result.sufficiencyPercentage)
                bind(Self.localSource, to: 5, in: statement)
                bind(stamp, to: 6, in: statement)
                sqlite3_bind_double(statement, 7, now.timeIntervalSince1970)
                bind(night.dateKey, to: 8, in: statement)
                bind(previousSource, to: 9, in: statement)
                guard sqlite3_step(statement) == SQLITE_DONE, sqlite3_changes(database) == 1 else { return false }
            }
            guard setMetadataValue(database: database, key: "local-sleep-score-backfill", value: Self.localSource)
            else { return false }
            committed = execute("COMMIT")
            return committed && !nights.isEmpty
        } catch {
            return false
        }
    }

    func rebuildRecoveryMetricsIfNeeded(force: Bool = false) {
        guard let database, let model = Self.bundledRecoveryScoreModel else { return }
        guard let recoveryMarker = try? metadataValue(database: database, key: "local-recovery-score-backfill") else {
            return
        }
        if !force, recoveryMarker == .value(model.version) {
            return
        }
        guard let (records, stepsByDate) = recoveryInputs(database: database),
            execute("BEGIN IMMEDIATE")
        else { return }

        let upsertSQL = """
            INSERT INTO whoop_daily_recovery_metric
            (date_key, score, confidence, hrv_component, rhr_component,
             sleep_component, steps_component, hrv_baseline, rhr_baseline,
             sleep_baseline, steps_baseline, input_json, model_version, derived_at)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(date_key) DO UPDATE SET
                score = excluded.score, confidence = excluded.confidence,
                hrv_component = excluded.hrv_component,
                rhr_component = excluded.rhr_component,
                sleep_component = excluded.sleep_component,
                steps_component = excluded.steps_component,
                hrv_baseline = excluded.hrv_baseline,
                rhr_baseline = excluded.rhr_baseline,
                sleep_baseline = excluded.sleep_baseline,
                steps_baseline = excluded.steps_baseline,
                input_json = excluded.input_json,
                model_version = excluded.model_version,
                derived_at = excluded.derived_at
            """
        var upsertStatementPointer: OpaquePointer?
        guard sqlite3_prepare_v2(database, upsertSQL, -1, &upsertStatementPointer, nil) == SQLITE_OK,
            let upsertStatement = upsertStatementPointer
        else {
            execute("ROLLBACK")
            return
        }
        let encoder = JSONEncoder()
        var rollingHistory = WhoopRollingRecoveryHistory()
        for record in records {
            let features = RecoveryScoreFeatureBuilder.features(
                current: record,
                history: rollingHistory.records,
                stepsByDate: stepsByDate
            )
            rollingHistory.append(record)
            guard
                let features, let prediction = model.prediction(features),
                let inputs = try? encoder.encode(features.map { $0.isFinite ? Optional($0) : nil }),
                let inputJSON = String(data: inputs, encoding: .utf8)
            else { continue }
            bind(record.dateKey, to: 1, in: upsertStatement)
            sqlite3_bind_double(upsertStatement, 2, prediction.score)
            sqlite3_bind_double(upsertStatement, 3, prediction.confidence)
            sqlite3_bind_double(upsertStatement, 4, prediction.hrvComponent)
            sqlite3_bind_double(upsertStatement, 5, prediction.rhrComponent)
            sqlite3_bind_double(upsertStatement, 6, prediction.sleepComponent)
            sqlite3_bind_double(upsertStatement, 7, prediction.stepsComponent)
            bind(prediction.hrvBaseline, to: 8, in: upsertStatement)
            bind(prediction.rhrBaseline, to: 9, in: upsertStatement)
            bind(prediction.sleepBaseline, to: 10, in: upsertStatement)
            bind(prediction.stepsBaseline, to: 11, in: upsertStatement)
            bind(inputJSON, to: 12, in: upsertStatement)
            bind(model.version, to: 13, in: upsertStatement)
            sqlite3_bind_double(upsertStatement, 14, Date().timeIntervalSince1970)
            guard sqlite3_step(upsertStatement) == SQLITE_DONE else {
                sqlite3_finalize(upsertStatement)
                execute("ROLLBACK")
                return
            }
            sqlite3_reset(upsertStatement)
            sqlite3_clear_bindings(upsertStatement)
        }
        sqlite3_finalize(upsertStatement)
        guard
            setMetadataValue(
                database: database, key: "local-recovery-score-backfill", value: model.version
            ), execute("COMMIT")
        else {
            execute("ROLLBACK")
            return
        }
    }

    /// Every eligible night in date order plus steps by day, shared by the stored
    /// backfill and the in-progress night so both score Recovery identically.
    func recoveryInputs(
        database: OpaquePointer
    ) -> (records: [DailyHealthRecord], stepsByDate: [String: Double])? {
        let healthSQL = """
            SELECT date_key, sleep_score, sleep_duration_minutes,
                   hrv_rmssd_milliseconds, resting_heart_rate_bpm,
                   sleep_id, cycle_id, source, source_archive, source_updated_at,
                   sleep_start_at, sleep_end_at, sleep_start_minute, sleep_end_minute,
                   sleep_need_minutes, sleep_consistency_percentage,
                   sleep_efficiency_percentage, sleep_sufficiency_percentage
            FROM daily_health_metric
            WHERE sleep_score IS NOT NULL AND sleep_duration_minutes IS NOT NULL
              AND hrv_rmssd_milliseconds IS NOT NULL
              AND resting_heart_rate_bpm IS NOT NULL
              AND sleep_start_minute IS NOT NULL AND sleep_end_minute IS NOT NULL
              AND sleep_efficiency_percentage IS NOT NULL
            ORDER BY date_key ASC
            """
        var healthStatementPointer: OpaquePointer?
        guard sqlite3_prepare_v2(database, healthSQL, -1, &healthStatementPointer, nil) == SQLITE_OK,
            let healthStatement = healthStatementPointer
        else { return nil }
        var records: [DailyHealthRecord] = []
        var result = sqlite3_step(healthStatement)
        while result == SQLITE_ROW {
            guard let dateKey = textColumn(healthStatement, 0),
                let source = textColumn(healthStatement, 7),
                let sourceUpdatedAt = textColumn(healthStatement, 9)
            else {
                result = sqlite3_step(healthStatement)
                continue
            }
            records.append(
                DailyHealthRecord(
                    dateKey: dateKey,
                    sleepScore: doubleColumn(healthStatement, 1),
                    sleepDurationMinutes: doubleColumn(healthStatement, 2),
                    hrvRMSSDMilliseconds: doubleColumn(healthStatement, 3),
                    restingHeartRateBPM: doubleColumn(healthStatement, 4),
                    sleepID: textColumn(healthStatement, 5),
                    cycleID: int64Column(healthStatement, 6),
                    source: source,
                    sourceArchive: textColumn(healthStatement, 8),
                    sourceUpdatedAt: sourceUpdatedAt,
                    sleepStartAt: textColumn(healthStatement, 10),
                    sleepEndAt: textColumn(healthStatement, 11),
                    sleepStartMinute: doubleColumn(healthStatement, 12),
                    sleepEndMinute: doubleColumn(healthStatement, 13),
                    sleepNeedMinutes: doubleColumn(healthStatement, 14),
                    sleepConsistencyPercentage: doubleColumn(healthStatement, 15),
                    sleepEfficiencyPercentage: doubleColumn(healthStatement, 16),
                    sleepSufficiencyPercentage: doubleColumn(healthStatement, 17)
                ))
            result = sqlite3_step(healthStatement)
        }
        sqlite3_finalize(healthStatement)
        guard result == SQLITE_DONE else { return nil }

        let stepsSQL = """
            SELECT date_key, step_count FROM (
                SELECT date_key, official_steps AS step_count
                FROM whoop_official_daily_metric WHERE official_steps IS NOT NULL
                UNION ALL
                SELECT l.date_key, l.step_count FROM whoop_daily_step_metric l
                WHERE NOT EXISTS (
                    SELECT 1 FROM whoop_official_daily_metric o
                    WHERE o.date_key = l.date_key AND o.official_steps IS NOT NULL
                )
            )
            """
        var stepsStatementPointer: OpaquePointer?
        guard sqlite3_prepare_v2(database, stepsSQL, -1, &stepsStatementPointer, nil) == SQLITE_OK,
            let stepsStatement = stepsStatementPointer
        else { return nil }
        var stepsByDate: [String: Double] = [:]
        result = sqlite3_step(stepsStatement)
        while result == SQLITE_ROW {
            if let dateKey = textColumn(stepsStatement, 0) {
                stepsByDate[dateKey] = Double(sqlite3_column_int64(stepsStatement, 1))
            }
            result = sqlite3_step(stepsStatement)
        }
        sqlite3_finalize(stepsStatement)
        guard result == SQLITE_DONE else { return nil }
        return (records, stepsByDate)
    }

    /// `historyThrough` exists for replaying a retained database at a past
    /// instant; live analysis reads everything the strap has delivered.
    func analyze(now: Date, historyThrough: Date? = nil) throws -> SleepAnalysis {
        let rows = try recentHistoricalRows(now: now, through: historyThrough)
        guard let latest = rows.last else { return .noData }
        let latestDate = Date(timeIntervalSince1970: latest.timestamp)
        let sampleIsCurrent = abs(now.timeIntervalSince(latestDate)) <= 30 * 60
        let detectorReportsSleeping = WhoopAutomaticSleepPolicy.reportsSleeping(
            latestState: latest.sleepState,
            latestSampleIsCurrent: sampleIsCurrent
        )
        let candidates = Self.sleepCandidates(in: rows, latest: latest, latestSampleIsCurrent: sampleIsCurrent)
        if detectorReportsSleeping { return .sleeping(latestDate, candidates.last) }
        return .awake(latestDate, candidates)
    }

    /// Every sleep in the rows, oldest first.
    static func sleepCandidates(
        in rows: [HistoricalRow], latest: HistoricalRow, latestSampleIsCurrent: Bool
    ) -> [SleepCandidate] {
        let asleepRows = rows.filter { $0.sleepState == .asleep }
        var candidates: [SleepCandidate] = []
        for session in groupedAsleepRows(asleepRows) {
            guard let firstSleep = session.first, let lastSleep = session.last else { continue }
            let sessionRows = rows.filter {
                $0.timestamp >= firstSleep.timestamp && $0.timestamp <= lastSleep.timestamp
            }
            let cadence = cadenceSeconds(of: sessionRows)
            let wakeRows = rows.filter {
                $0.timestamp > lastSleep.timestamp && $0.sleepState != .asleep
            }
            candidates.append(
                SleepCandidate(
                    sessionRows: sessionRows,
                    asleepRows: session,
                    firstSleep: firstSleep,
                    lastSleep: lastSleep,
                    latest: latest,
                    latestSampleIsCurrent: latestSampleIsCurrent,
                    cadenceSeconds: cadence,
                    // State 3 ("up") may bridge two state-2 runs into one night,
                    // but is not sleep by itself. Group with the asleep rows and
                    // measure with them; only an `up` stretch that still looks
                    // like sleep is added back, by `WhoopQuietUpPolicy`.
                    sleepSeconds: elapsedSeconds(across: session, cadence: cadence),
                    bridgedSleepSeconds: WhoopQuietUpPolicy.bridgedSleepSeconds(
                        session: sessionRows, cadence: cadence),
                    sessionCoverage: observedFraction(of: sessionRows, cadence: cadence),
                    wakeSeconds: elapsedSeconds(across: wakeRows, cadence: cadence)
                ))
        }
        return candidates
    }

    /// Automatic path. Explicit awake finalizes immediately; current `up`
    /// finalizes provisionally. Both remain gated on a coherent completed
    /// offload and can grow if sleep resumes within ninety minutes,
    /// or within two hours after a completed main sleep on the same morning.
    func analyzeLatestSleep(
        now: Date = .now,
        allowAutomaticFinalization: Bool = false,
        includeProvisional: Bool = false,
        historyThrough: Date? = nil
    ) -> WhoopSleepSnapshot {
        do {
            return try analyzeLatestSleepThrowing(
                now: now, allowAutomaticFinalization: allowAutomaticFinalization,
                includeProvisional: includeProvisional, historyThrough: historyThrough)
        } catch {
            Self.logger.error(
                "Sleep read failed; retaining published metrics: \(error.localizedDescription, privacy: .public)")
            return WhoopSleepSnapshot(
                isSleeping: false, sampleAt: nil, finalizedRecord: nil, evaluatedProvisional: false)
        }
    }

    private func analyzeLatestSleepThrowing(
        now: Date, allowAutomaticFinalization: Bool,
        includeProvisional: Bool, historyThrough: Date?
    ) throws -> WhoopSleepSnapshot {
        switch try analyze(now: now, historyThrough: historyThrough) {
        case .noData:
            return WhoopSleepSnapshot(
                isSleeping: false,
                sampleAt: nil,
                finalizedRecord: nil,
                evaluatedProvisional: includeProvisional
            )

        case .sleeping(let sampleAt, let candidate):
            return WhoopSleepSnapshot(
                isSleeping: true,
                sampleAt: sampleAt,
                finalizedRecord: nil,
                provisional: includeProvisional
                    ? try provisionalDay(for: candidate, isSleeping: true, now: now) : nil,
                evaluatedProvisional: includeProvisional
            )

        case .awake(let sampleAt, let candidates):
            guard let database else {
                return WhoopSleepSnapshot(
                    isSleeping: false,
                    sampleAt: sampleAt,
                    finalizedRecord: nil
                )
            }

            // Only a completed history offload may bank a night, and the four
            // primary metrics are written together. The persisted completion
            // marker also makes this safe immediately after an app relaunch;
            // a newer partial chunk invalidates it until the next COMPLETE.
            let coherentHistory =
                allowAutomaticFinalization
                && completedOffloadCoversLatestHistory(database: database)
            var publishable: [DailyHealthRecord] = []
            for candidate in candidates
            where coherentHistory
                && candidate.meetsEvidenceGates
                && candidate.meetsAutomaticWakeGate
            {
                guard try Self.shouldDerive(candidate: candidate, database: database) else { continue }
                let record = try derivedRecord(for: candidate, now: now)
                guard record.hasCompletePrimarySleepMetrics else { continue }
                publishable.append(record)
            }
            var newest: DailyHealthRecord?
            if !publishable.isEmpty, execute("BEGIN IMMEDIATE") {
                let succeeded = publishable.allSatisfy {
                    upsertLocalDailyHealthRecord($0, database: database)
                }
                if succeeded, execute("COMMIT") {
                    newest = publishable.last
                } else {
                    execute("ROLLBACK")
                }
            }
            if newest != nil {
                rebuildRecoveryMetricsIfNeeded(force: true)
                deriveMissingRespiratoryRates()
            }

            return WhoopSleepSnapshot(
                isSleeping: false,
                sampleAt: sampleAt,
                finalizedRecord: newest,
                provisional: includeProvisional
                    ? try provisionalDay(for: candidates.last, isSleeping: false, now: now) : nil,
                evaluatedProvisional: includeProvisional
            )
        }
    }

    func completedOffloadCoversLatestHistoryForTesting() -> Bool {
        queue.sync { [self] in
            guard let database else { return false }
            return completedOffloadCoversLatestHistory(database: database)
        }
    }
}
