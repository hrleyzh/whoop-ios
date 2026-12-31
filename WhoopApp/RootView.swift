import SwiftUI

struct RootView: View {
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var history = HealthHistoryModel()
    @State private var log = ManualLogStore.forLaunch()
    @State private var sheet: DashboardSheet?
    var whoopCollector: WhoopCollector
    var powerPackMonitor: WhoopPowerPackMonitor
    let replicaCoordinator: WhoopReplicaCoordinator

    private var publishedDay: PublishedDashboardDay {
        if let previewDay = WhoopLaunchOverrides.previewDay, !sleepMetricsArePending {
            return PublishedDashboardDay(
                healthRecords: history.snapshot.healthRecords.filter { $0.dateKey == previewDay },
                stepRecords: history.snapshot.stepRecords.filter { $0.dateKey == previewDay },
                recoveryRecords: history.snapshot.recoveryRecords.filter { $0.dateKey == previewDay }
            )
        }
        return DashboardCurrentDayPolicy.displayedDay(
            snapshot: history.snapshot,
            provisional: provisionalDay,
            metricsArePending: sleepMetricsArePending
        )
    }

    private var provisionalDay: WhoopProvisionalDay? {
        WhoopLaunchOverrides.provisionalDay ?? whoopCollector.provisionalSleep.day
    }

    private var sleepMetricsArePending: Bool {
        #if DEBUG
            if ProcessInfo.processInfo.environment["WHOOP_MOCK_SLEEPING"] == "1" {
                return true
            }
        #endif
        return whoopCollector.isSleeping
    }

    private var batteryLevel: Int? {
        WhoopLaunchOverrides.batteryLevel ?? whoopCollector.batteryLevel
    }

    private var isCharging: Bool {
        WhoopLaunchOverrides.isCharging || whoopCollector.isCharging
    }

    private var isConnected: Bool {
        WhoopLaunchOverrides.isConnected || whoopCollector.isConnected
    }

    private var powerPackBatteryLevel: Int? {
        WhoopLaunchOverrides.powerPackBatteryLevel ?? powerPackMonitor.batteryLevel
    }

    var body: some View {
        TimelineView(.periodic(from: .now, by: 60)) { context in
            dashboard(currentDate: context.date)
        }
        .preferredColorScheme(.dark)
        .sheet(item: $sheet) {
            DashboardSheetContent(sheet: $0, snapshot: history.snapshot, log: log, collector: whoopCollector)
        }
        .onAppear { if sheet == nil { sheet = WhoopLaunchOverrides.previewSheet } }
        .onChange(of: whoopCollector.heartRate) { _, bpm in
            if let bpm { log.record(heartRate: bpm) }
        }
        .task(id: log.live?.id) { await MockHeartRate.run(log) }
        .task(id: scenePhase) {
            guard scenePhase == .active else { return }
            history.reload()
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(60))
                guard !Task.isCancelled else { return }
                history.reload()
            }
        }
        .onAppear {
            history.onReload = { syncWeb() }
            whoopCollector.onAlarmReportChange = { syncWeb() }
            WebSync.shared.onAlarmRequest = { whoopCollector.applyOutsideAlarm($0) }
        }
        .onChange(of: scenePhase) { _, phase in
            guard phase == .active else {
                WhoopStore.shared.flushStorageTelemetry()
                if phase == .background {
                    whoopCollector.prepareForBackground()
                    replicaCoordinator.prepareForBackground()
                }
                return
            }
            WhoopRuntimeDiagnostics.shared.recordEvent("foreground")
            whoopCollector.refreshHistoricalData()
            powerPackMonitor.refresh()
            replicaCoordinator.requestSync(reason: .foreground)
        }
        .onReceive(NotificationCenter.default.publisher(for: .whoopDailyHealthUpdated)) {
            notification in
            // In the background, reload quietly so the website still gets new scores.
            guard scenePhase == .active else {
                history.reload()
                return
            }
            guard let update = notification.object as? WhoopHealthHistoryUpdate else {
                history.reload()
                return
            }
            if case .dayPublished(let record) = update {
                withAnimation(.smooth(duration: 0.42)) {
                    history.merge(record)
                }
            }
            history.reload()
        }
        .onReceive(NotificationCenter.default.publisher(for: .whoopHistoryOffloadCompleted)) { _ in
            history.reload()
        }
    }

    private func dashboard(currentDate: Date) -> some View {
        let referenceDate = publishedDay.date ?? currentDate
        let today = DayKey(date: currentDate, timeZone: .current).rawValue
        let projection = DashboardCardProjection(
            snapshot: history.snapshot.overlaying(provisionalDay),
            published: publishedDay, referenceDate: referenceDate
        ).withStrainFloor(log.strainFloor(on: today), on: today)
        return ZStack {
            Theme.Palette.canvas.ignoresSafeArea()

            ScrollView {
                VStack(alignment: .leading, spacing: Theme.Layout.spacing) {
                    DashboardHeader(
                        referenceDate: referenceDate,
                        errorMessage: history.errorMessage,
                        batteryLevel: batteryLevel,
                        isCharging: isCharging,
                        isConnected: isConnected,
                        powerPackBatteryLevel: powerPackBatteryLevel,
                        powerPackIsCharging: powerPackMonitor.isCharging,
                        isPowerPackConnected: WhoopLaunchOverrides.powerPackBatteryLevel != nil
                            || powerPackMonitor.isConnected,
                        strapName: whoopCollector.deviceName == "—" ? nil : whoopCollector.deviceName,
                        strapFirmware: whoopCollector.firmwareVersion,
                        openHistory: { sheet = .history(nil) },
                        pairNewStrap: { whoopCollector.pairNewStrap() },
                        checkOtherStrap: { sheet = .otherStrap }
                    )
                    if let live = log.live {
                        Button {
                            sheet = .live
                        } label: {
                            LiveEntryCard(entry: live, heartRate: log.heartRate)
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("log.live")
                    }
                    VStack(spacing: Theme.Layout.spacing) {
                        SummaryRings(selected: projection.selected)

                        LazyVGrid(
                            columns: Array(
                                repeating: GridItem(.flexible(), spacing: Theme.Layout.spacing),
                                count: typeSize.isAccessibilitySize ? 1 : 2), spacing: Theme.Layout.spacing
                        ) {
                            ForEach([
                                HealthMetric.steps, .duration, .hrv, .rhr, .sleep, .recovery, .strain, .respiratory,
                            ]) { metric in
                                Button {
                                    sheet = .forCard(metric)
                                } label: {
                                    MetricCard(metric: metric, selected: projection.selected, days: projection.days)
                                }
                                .buttonStyle(.plain)
                                .accessibilityIdentifier("card.\(metric.rawValue)")
                            }
                        }
                    }
                }
                .padding(.horizontal, Theme.Layout.screenInset)
                .padding(.top, Theme.Layout.screenTopInset)
                .padding(.bottom, 32)
            }
            .scrollIndicators(.hidden)
        }
    }

    private func syncWeb(now: Date = .now) {
        let today = DayKey(date: now, timeZone: .current).rawValue
        let projection = DashboardCardProjection(
            snapshot: history.snapshot.overlaying(provisionalDay), published: publishedDay, referenceDate: now
        ).withStrainFloor(log.strainFloor(on: today), on: today)
        func ms(_ date: Date?) -> Double? { date.map { ($0.timeIntervalSince1970 * 1000).rounded() } }
        WebSync.shared.push(
            days: projection.days,
            sleeps: webSleeps(now: now),
            status: WebSync.Status(
                heartRate: isConnected ? whoopCollector.heartRate : nil,
                heartRateAt: isConnected && whoopCollector.heartRate != nil
                    ? now.timeIntervalSince1970 * 1000 : nil,
                battery: batteryLevel, powerPackBattery: powerPackBatteryLevel,
                connected: isConnected,
                asleep: whoopCollector.sleepCheckedAt == nil ? nil : whoopCollector.isSleeping,
                asleepSince: whoopCollector.isSleeping ? ms(whoopCollector.asleepSince) : nil,
                sleepCheckedAt: ms(whoopCollector.sleepCheckedAt),
                sleepDataThrough: ms(whoopCollector.sleepDataThrough),
                alarm: whoopCollector.alarmReport),
            now: now)
    }

    /// The last week of strap-detected sleeps (one per day, corrected in place
    /// as the night is rescored) plus sleeps and naps logged by hand.
    private func webSleeps(now: Date) -> [WebSync.Sleep] {
        let weekAgo = now.addingTimeInterval(-7 * 24 * 60 * 60)
        let formatter = ISO8601DateFormatter()
        func date(_ text: String?) -> Date? {
            guard let text else { return nil }
            if let parsed = formatter.date(from: text) { return parsed }
            let fractional = ISO8601DateFormatter()
            fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            return fractional.date(from: text)
        }
        func ms(_ date: Date) -> Double { (date.timeIntervalSince1970 * 1000).rounded() }
        var byDay: [String: DailyHealthRecord] = [:]
        for record in history.snapshot.healthRecords where record.source != "whoop_account_export" {
            byDay[record.dateKey] = record
        }
        if let provisional = provisionalDay?.health { byDay[provisional.dateKey] = provisional }
        var sleeps: [WebSync.Sleep] = byDay.values.compactMap { record in
            guard let start = date(record.sleepStartAt), let end = date(record.sleepEndAt),
                end > start, end >= weekAgo
            else { return nil }
            return WebSync.Sleep(
                entryId: "whoop-sleep-\(record.dateKey)", kind: "sleep", title: "Sleep",
                start: ms(start), end: ms(end), sleepScore: record.sleepScore)
        }
        for entry in log.entries where entry.kind.isSleep && entry.imported != true {
            guard let end = entry.end, end > entry.start, end >= weekAgo else { continue }
            let nap = entry.kind == .nap
            sleeps.append(
                WebSync.Sleep(
                    entryId: entry.id.uuidString, kind: nap ? "nap" : "sleep", title: nap ? "Nap" : "Sleep",
                    start: ms(entry.start), end: ms(end), sleepScore: entry.sleepScore))
        }
        return sleeps.sorted { $0.start < $1.start }
    }

}

#Preview {
    let coordinator = WhoopReplicaCoordinator(configuration: nil, sourceURL: nil)
    RootView(
        whoopCollector: WhoopCollector(replicaScheduler: coordinator),
        powerPackMonitor: WhoopPowerPackMonitor(),
        replicaCoordinator: coordinator
    )
}
