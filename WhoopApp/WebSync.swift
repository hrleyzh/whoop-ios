import Foundation
import UIKit

/// Pushes the last week of dashboard numbers, sleeps and strap status to the
/// website's Convex copy, in the foreground and on background strap syncs.
/// New day numbers or sleeps go out within a minute, alarm and asleep changes
/// right away, and everything else at most every 15 minutes. An unchanged
/// body is still sent every 15 minutes so outside alarm requests arrive.
@MainActor
final class WebSync {
    static let shared = WebSync()

    struct Status: Encodable, Equatable {
        var heartRate: Int?
        var heartRateAt: Double?
        var battery: Int?
        var powerPackBattery: Int?
        var connected: Bool
        var asleep: Bool?
        var asleepSince: Double?
        var sleepCheckedAt: Double?
        var sleepDataThrough: Double?
        var alarm: WhoopAlarmReport?
    }

    /// One sleep, sent as a website activity with kind "sleep" or "nap".
    struct Sleep: Encodable, Equatable {
        let entryId: String
        let kind: String
        let title: String
        let start: Double
        let end: Double
        let sleepScore: Double?
    }

    private struct Reply: Decodable {
        struct AlarmRequest: Decodable {
            let requestId: String
            let at: Double?
            let requestedAt: Double
        }
        let alarmRequest: AlarmRequest?
    }

    /// Receives the latest outside alarm request from each sync reply.
    var onAlarmRequest: ((WhoopOutsideAlarmRequest?) -> Void)?

    private struct Config: Decodable {
        let siteURL: URL
        let syncToken: String
    }

    private struct Day: Encodable, Equatable {
        let day: String
        let sleep, recovery, strain, steps, duration, hrv, rhr: Double?
    }

    private struct Body: Encodable, Equatable {
        let days: [Day]
        let activities: [Sleep]
        let status: Status
    }

    private static let dayChangeGap: TimeInterval = 60
    private static let statusGap: TimeInterval = 15 * 60
    private let config: Config? = Bundle.main.url(forResource: "whoop-web-config", withExtension: "json")
        .flatMap { try? Data(contentsOf: $0) }
        .flatMap { try? JSONDecoder().decode(Config.self, from: $0) }
    private var lastSentAt: Date?
    private var lastBody: Body?
    private var inFlight = false
    private var backgroundTask = UIBackgroundTaskIdentifier.invalid
    /// A push that arrived while another was uploading; sent right after it.
    private var queued: (days: [HealthDay], sleeps: [Sleep], status: Status)?

    func push(days: [HealthDay], sleeps: [Sleep] = [], status: Status, now: Date = .now) {
        guard let config else { return }
        guard !inFlight else {
            queued = (days, sleeps, status)
            return
        }
        // Skip until history has loaded; an empty snapshot would blank the site.
        guard days.dropLast().contains(where: { $0.sleep != nil || $0.strain != nil || $0.steps != nil })
        else { return }
        let body = Body(
            days: days.suffix(7).map {
                Day(
                    day: $0.day, sleep: $0.sleep, recovery: $0.recovery, strain: $0.strain,
                    steps: $0.steps, duration: $0.duration, hrv: $0.hrv, rhr: $0.rhr)
            },
            activities: sleeps, status: status)
        let urgent =
            body.status.alarm != lastBody?.status.alarm || body.status.asleep != lastBody?.status.asleep
        let gap: TimeInterval =
            urgent ? 0 : body.days != lastBody?.days || body.activities != lastBody?.activities
                ? Self.dayChangeGap : Self.statusGap
        if body == lastBody, let lastSentAt, now.timeIntervalSince(lastSentAt) < Self.statusGap { return }
        if let lastSentAt, now.timeIntervalSince(lastSentAt) < gap { return }
        guard let data = try? JSONEncoder().encode(body) else { return }
        var request = URLRequest(url: config.siteURL.appending(path: "v1/web/sync"))
        request.httpMethod = "POST"
        request.httpBody = data
        request.setValue("application/json", forHTTPHeaderField: "content-type")
        request.setValue("Bearer \(config.syncToken)", forHTTPHeaderField: "authorization")
        inFlight = true
        // Background strap wakes are short; ask iOS for time to finish the upload.
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "Website sync") { [weak self] in
            Task { @MainActor in self?.endBackgroundTask() }
        }
        Task {
            let result = try? await URLSession.shared.data(for: request)
            if let (data, response) = result, (response as? HTTPURLResponse)?.statusCode == 200 {
                lastBody = body
                lastSentAt = now
                if let reply = try? JSONDecoder().decode(Reply.self, from: data) {
                    onAlarmRequest?(
                        reply.alarmRequest.map {
                            WhoopOutsideAlarmRequest(
                                id: $0.requestId, at: $0.at.map { Date(timeIntervalSince1970: $0 / 1000) },
                                requestedAt: Date(timeIntervalSince1970: $0.requestedAt / 1000))
                        })
                }
            }
            inFlight = false
            endBackgroundTask()
            if let next = queued {
                queued = nil
                push(days: next.days, sleeps: next.sleeps, status: next.status)
            }
        }
    }

    private func endBackgroundTask() {
        guard backgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTask)
        backgroundTask = .invalid
    }
}
