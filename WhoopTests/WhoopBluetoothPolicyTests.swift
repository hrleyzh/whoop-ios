import Foundation
import XCTest

@testable import Whoop

final class WhoopBluetoothPolicyTests: XCTestCase {
    func testLegacyCollectorPreferencesPreserveTrustAcrossRename() throws {
        let suite = "WhoopBluetoothPolicyTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let identifier = UUID().uuidString
        let date = Date(timeIntervalSince1970: 1234)
        let values: [String: Any] = [
            "knownPeripheralIdentifier": identifier, "confirmedEncryptedBond": true,
            "cachedHeartRateBPM": 70, "cachedHeartRateDate": date,
            "cachedBatteryLevel": 42, "cachedBatteryLevelDate": date,
        ]
        for (key, value) in values { defaults.set(value, forKey: "WhoopHandshakeProbe." + key) }
        WhoopCollectorPreferences.migrateLegacyKeys(in: defaults)
        WhoopCollectorPreferences.migrateLegacyKeys(in: defaults)
        for key in values.keys {
            XCTAssertEqual(
                defaults.object(forKey: "WhoopCollector." + key) as? NSObject,
                defaults.object(forKey: "WhoopHandshakeProbe." + key) as? NSObject)
        }
    }

    func testLegacyMigrationPreservesNewValuesAndExplicitTrustRejection() throws {
        let suite = "WhoopBluetoothPolicyTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let identifier = UUID().uuidString
        defaults.set(identifier, forKey: "WhoopHandshakeProbe.knownPeripheralIdentifier")
        defaults.set(identifier, forKey: "WhoopCollector.knownPeripheralIdentifier")
        defaults.set(true, forKey: "WhoopHandshakeProbe.confirmedEncryptedBond")
        defaults.set(false, forKey: "WhoopCollector.confirmedEncryptedBond")
        defaults.set(80, forKey: "WhoopHandshakeProbe.cachedBatteryLevel")
        defaults.set(20, forKey: "WhoopCollector.cachedBatteryLevel")
        WhoopCollectorPreferences.migrateLegacyKeys(in: defaults)
        XCTAssertFalse(defaults.bool(forKey: "WhoopCollector.confirmedEncryptedBond"))
        XCTAssertEqual(defaults.integer(forKey: "WhoopCollector.cachedBatteryLevel"), 20)
    }

    func testLegacyMigrationNeverTransfersTrustToAnotherOrUnknownPeripheral() throws {
        let suite = "WhoopBluetoothPolicyTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: "WhoopHandshakeProbe.confirmedEncryptedBond")
        WhoopCollectorPreferences.migrateLegacyKeys(in: defaults)
        XCTAssertNil(defaults.object(forKey: "WhoopCollector.confirmedEncryptedBond"))
        defaults.set("invalid", forKey: "WhoopHandshakeProbe.knownPeripheralIdentifier")
        WhoopCollectorPreferences.migrateLegacyKeys(in: defaults)
        XCTAssertNil(defaults.object(forKey: "WhoopCollector.confirmedEncryptedBond"))
        defaults.set(UUID().uuidString, forKey: "WhoopHandshakeProbe.knownPeripheralIdentifier")
        defaults.set(UUID().uuidString, forKey: "WhoopCollector.knownPeripheralIdentifier")
        WhoopCollectorPreferences.migrateLegacyKeys(in: defaults)
        XCTAssertNil(defaults.object(forKey: "WhoopCollector.confirmedEncryptedBond"))
    }

    func testHandshakeBehaviorNeverDependsOnDisplayCopy() {
        XCTAssertTrue(HandshakePhase.acknowledged.isAcknowledged)
        XCTAssertFalse(HandshakePhase.ready.isAcknowledged)
        XCTAssertTrue(HandshakePhase.ready.canAutomaticallyAttempt)
        XCTAssertEqual(
            HandshakePhase.refused(reason: "future reason").displayText,
            "Refused: future reason"
        )
    }

    func testUnknownWireValuesRoundTripWithoutAcquiringKnownBehavior() {
        let frame = FrameType(rawValue: 0xFE)
        XCTAssertEqual(frame, .unknown(0xFE))
        XCTAssertEqual(frame.rawValue, 0xFE)
        XCTAssertFalse(frame.isReplayProne)

        let metadata = MetadataType(rawValue: 0xFD)
        XCTAssertEqual(metadata, .unknown(0xFD))
        XCTAssertEqual(metadata.rawValue, 0xFD)
        XCTAssertFalse(
            WhoopBluetoothPolicy.shouldAnalyzeHistoryCompletion(
                metadataType: metadata,
                historicalSyncActive: true
            )
        )
    }

    func testCommandFrameMatchesKnownClientHelloAndHasValidIntegrity() {
        let frame = WhoopCommand.clientHello.frame(sequence: 0x01)

        XCTAssertEqual(
            frame,
            [
                0xAA, 0x01, 0x08, 0x00, 0x00, 0x01, 0xE6, 0x71,
                0x23, 0x01, 0x91, 0x01, 0x36, 0x3E, 0x5C, 0x8D,
            ]
        )
        XCTAssertTrue(WhoopFrameIntegrity.isValid(Data(frame)))
    }

    func testTypedCommandsOwnTheirWirePayloads() {
        XCTAssertEqual(WhoopCommand.requestHistory.opcode, 22)
        XCTAssertEqual(WhoopCommand.requestHistory.payload, [0x00])
        XCTAssertEqual(
            WhoopCommand.acknowledgeHistoryChunk([1, 2, 3, 4, 5, 6, 7, 8]).payload,
            [0x01, 1, 2, 3, 4, 5, 6, 7, 8]
        )
        XCTAssertEqual(WhoopCommand.realtimeSensors(enabled: false).payload, [0x00])
        XCTAssertEqual(WhoopCommand.realtimeHeartRate(enabled: true).payload, [0x01])
    }

    func testAlarmCommandsMatchStrapProtocol() {
        XCTAssertEqual(WhoopCommand.setAlarm(unix: 0x6720_1A2B).opcode, 66)
        XCTAssertEqual(
            WhoopCommand.setAlarm(unix: 0x6720_1A2B).payload,
            [0x04, 0x01, 0x2B, 0x1A, 0x20, 0x67, 0, 0, 47, 152, 0, 0, 0, 0, 0, 0, 0, 0, 7, 30]
        )
        XCTAssertEqual(WhoopCommand.disableAlarm.opcode, 69)
        XCTAssertEqual(WhoopCommand.disableAlarm.payload, [0x02, 0xFF])
    }

    func testAlarmArmsNextOccurrenceAndStaysSilentWhileOff() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "America/Toronto"))
        let now = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 10, day: 13, hour: 8)))
        let alarm = WhoopAlarm(isEnabled: true, hour: 7, minute: 30)
        let tomorrow = try XCTUnwrap(
            calendar.date(from: DateComponents(year: 2026, month: 10, day: 14, hour: 7, minute: 30)))

        XCTAssertEqual(alarm.nextFire(after: now, calendar: calendar), tomorrow)
        XCTAssertEqual(
            alarm.command(after: now, calendar: calendar),
            .setAlarm(unix: UInt32(tomorrow.timeIntervalSince1970))
        )
        XCTAssertFalse(WhoopAlarm.default.isEnabled)
        XCTAssertNil(WhoopAlarm.default.command(after: now, calendar: calendar))
    }

    func testStrapAlarmLaunchArgument() {
        XCTAssertEqual(
            WhoopAlarm.fromLaunchArguments(["Whoop", "--strap-alarm", "06:45"]),
            WhoopAlarm(isEnabled: true, hour: 6, minute: 45))
        XCTAssertEqual(WhoopAlarm.fromLaunchArguments(["Whoop", "--strap-alarm", "off"]), .default)
        XCTAssertNil(WhoopAlarm.fromLaunchArguments(["Whoop", "--strap-alarm", "25:00"]))
        XCTAssertNil(WhoopAlarm.fromLaunchArguments(["Whoop", "--strap-alarm"]))
        XCTAssertNil(WhoopAlarm.fromLaunchArguments(["Whoop"]))
    }

    @MainActor
    func testFirmwareRevisionIsTrimmedAndEmptyIsIgnored() {
        XCTAssertEqual(WhoopDeviceInfo.firmwareVersion(from: Data("41.17.2.0\0\n".utf8)), "41.17.2.0")
        XCTAssertNil(WhoopDeviceInfo.firmwareVersion(from: Data(" \0".utf8)))
    }

    func testTelemetryCacheRestoresOnlyAValidHeartRate() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "telemetry-cache-\(UUID().uuidString)"))
        XCTAssertNil(WhoopTelemetryCache.heartRateDate(defaults))
        let date = Date(timeIntervalSince1970: 1_000)
        WhoopTelemetryCache.storeHeartRate(62, at: date, defaults: defaults)
        XCTAssertEqual(WhoopTelemetryCache.heartRateDate(defaults), date)
        WhoopTelemetryCache.storeHeartRate(0, at: date, defaults: defaults)
        XCTAssertNil(WhoopTelemetryCache.heartRateDate(defaults))
        WhoopTelemetryCache.storeBatteryLevel(71, defaults: defaults)
        XCTAssertEqual(WhoopTelemetryCache.batteryLevel(defaults), 71)
    }

    func testCommandFramePadsPayloadAndPreservesSequenceAndCommand() {
        let frame = WhoopBluetoothPolicy.commandFrame(
            command: 0x17,
            sequence: 0xFE,
            payload: [0x01, 0x02]
        )

        XCTAssertEqual(frame[8..<16], [0x23, 0xFE, 0x17, 0x01, 0x02, 0x00, 0x00, 0x00])
        XCTAssertTrue(WhoopFrameIntegrity.isValid(Data(frame)))
    }

    func testAdvertisementMatchingAcceptsServiceOrWhoopNamesOnly() {
        let service = "FD4B0001-CCE1-4033-93CE-002D5875F58A"

        XCTAssertTrue(
            WhoopBluetoothPolicy.matchesAdvertisement(
                serviceUUIDs: [service],
                advertisedName: nil,
                peripheralName: nil,
                whoopServiceUUID: service
            )
        )
        XCTAssertTrue(
            WhoopBluetoothPolicy.matchesAdvertisement(
                serviceUUIDs: [],
                advertisedName: "WHOOP 5.0",
                peripheralName: nil,
                whoopServiceUUID: service
            )
        )
        XCTAssertTrue(
            WhoopBluetoothPolicy.matchesAdvertisement(
                serviceUUIDs: [],
                advertisedName: nil,
                peripheralName: "Puffin",
                whoopServiceUUID: service
            )
        )
        XCTAssertFalse(
            WhoopBluetoothPolicy.matchesAdvertisement(
                serviceUUIDs: ["180D"],
                advertisedName: "Heart Rate Monitor",
                peripheralName: nil,
                whoopServiceUUID: service
            )
        )
    }

    func testPowerPackAdvertisementMatchingUsesItsServiceOrSerialName() {
        XCTAssertTrue(
            WhoopPowerPackPolicy.matchesAdvertisement(
                serviceUUIDs: [WhoopPowerPackPolicy.serviceUUID.lowercased()],
                advertisedName: nil,
                peripheralName: nil
            )
        )
        XCTAssertTrue(
            WhoopPowerPackPolicy.matchesAdvertisement(
                serviceUUIDs: [],
                advertisedName: "WBB5BP0229191",
                peripheralName: nil
            )
        )
        XCTAssertFalse(
            WhoopPowerPackPolicy.matchesAdvertisement(
                serviceUUIDs: ["180F"],
                advertisedName: "Battery",
                peripheralName: nil
            )
        )
    }

    func testPowerPackSwitchesAwayFromAConnectionThatNeverCompleted() {
        let stale = UUID()
        let renamed = UUID()
        XCTAssertTrue(
            WhoopPowerPackPolicy.shouldConnect(
                candidate: renamed, current: nil, currentIsConnected: false))
        XCTAssertTrue(
            WhoopPowerPackPolicy.shouldConnect(
                candidate: renamed, current: stale, currentIsConnected: false))
        XCTAssertTrue(
            WhoopPowerPackPolicy.shouldConnect(
                candidate: stale, current: stale, currentIsConnected: true))
        XCTAssertFalse(
            WhoopPowerPackPolicy.shouldConnect(
                candidate: renamed, current: stale, currentIsConnected: true))
    }

    func testPowerPackBatteryLevelUsesStandardGattPercentage() {
        XCTAssertEqual(WhoopPowerPackPolicy.batteryLevel(Data([0])), 0)
        XCTAssertEqual(WhoopPowerPackPolicy.batteryLevel(Data([97])), 97)
        XCTAssertEqual(WhoopPowerPackPolicy.batteryLevel(Data([100])), 100)
        XCTAssertNil(WhoopPowerPackPolicy.batteryLevel(Data()))
        XCTAssertNil(WhoopPowerPackPolicy.batteryLevel(Data([101])))
    }

    func testCachedBatteryLevelKeepsValidPercentagesIncludingZero() {
        XCTAssertEqual(WhoopBluetoothPolicy.cachedBatteryLevel(0), 0)
        XCTAssertEqual(WhoopBluetoothPolicy.cachedBatteryLevel(73), 73)
        XCTAssertEqual(WhoopBluetoothPolicy.cachedBatteryLevel(100), 100)
        XCTAssertEqual(WhoopBluetoothPolicy.cachedBatteryLevel(NSNumber(value: 58)), 58)
    }

    func testCachedBatteryLevelRejectsMissingAndInvalidValues() {
        XCTAssertNil(WhoopBluetoothPolicy.cachedBatteryLevel(nil))
        XCTAssertNil(WhoopBluetoothPolicy.cachedBatteryLevel(-1))
        XCTAssertNil(WhoopBluetoothPolicy.cachedBatteryLevel(101))
        XCTAssertNil(WhoopBluetoothPolicy.cachedBatteryLevel("unknown"))
    }

    func testBatteryTrendReversesAfterDischargeAndChargeWithoutLatching() {
        var state = WhoopBatteryState()
        let levels = [50, 49, 49, 50, 50, 51, 50, 50]
        let statuses: [BatteryStatus] = [
            .unavailable, .notCharging, .notCharging, .charging,
            .charging, .charging, .notCharging, .notCharging,
        ]
        for (level, status) in zip(levels, statuses) {
            state.observe(BatteryObservation(level: level, status: .unavailable))
            XCTAssertEqual(state.level, level)
            XCTAssertEqual(state.status, status, "After level \(level)")
        }
    }

    func testBatteryHardwareStatusTakesPrecedenceOverTrends() {
        var state = WhoopBatteryState()
        state.observe(BatteryObservation(level: 50, status: .unavailable))
        state.observe(BatteryObservation(level: 49, status: .charging))
        XCTAssertEqual(state.status, .charging)
        state.observe(BatteryObservation(level: 48, status: .unavailable))
        XCTAssertEqual(state.status, .charging)
        state.observe(BatteryObservation(level: 49, status: .notCharging))
        XCTAssertEqual(state.status, .notCharging)
        state.observe(BatteryObservation(level: 50, status: .unavailable))
        XCTAssertEqual(state.status, .notCharging)
        state.observe(BatteryObservation(level: 51, status: .unknown(rawValue: 42)))
        XCTAssertEqual(state.status, .unknown(rawValue: 42))
    }

    func testBatteryStatusBeforeLevelAndMissingObservationsRemainCoherent() {
        var state = WhoopBatteryState()
        state.observe(BatteryObservation(level: nil, status: .charging))
        XCTAssertNil(state.level)
        XCTAssertEqual(state.status, .charging)
        state.observe(BatteryObservation(level: 35, status: .unavailable))
        state.observe(BatteryObservation(level: nil, status: .unavailable))
        XCTAssertEqual(state.level, 35)
        XCTAssertEqual(state.status, .charging)
    }

    func testBatteryTrendsStartWithLiveEvidenceAfterLaunchAndReconnect() {
        var state = WhoopBatteryState(cachedLevel: 80)
        XCTAssertEqual(state.level, 80)
        state.observe(BatteryObservation(level: 35, status: .unavailable))
        XCTAssertEqual(state.status, .unavailable)
        state.observe(BatteryObservation(level: 35, status: .unavailable))
        XCTAssertEqual(state.status, .unavailable)
        state.observe(BatteryObservation(level: 36, status: .unavailable))
        XCTAssertEqual(state.status, .charging)
        state.observe(BatteryObservation(level: nil, status: .notCharging))
        state.resetConnection()
        XCTAssertEqual(state.level, 36)
        XCTAssertEqual(state.status, .unavailable)
        state.observe(BatteryObservation(level: 40, status: .unavailable))
        XCTAssertEqual(state.status, .unavailable)
        state.observe(BatteryObservation(level: 41, status: .unavailable))
        XCTAssertEqual(state.status, .charging)
    }

    func testChargingEstimateExpiresWhilePercentageStaysFlat() {
        var state = WhoopBatteryState()
        let start = Date(timeIntervalSince1970: 1_000)
        state.observe(BatteryObservation(level: 40, status: .unavailable), at: start)
        state.observe(BatteryObservation(level: 41, status: .unavailable), at: start.addingTimeInterval(30))
        for seconds in [60.0, 90.0, 120.0] {
            state.observe(BatteryObservation(level: 41, status: .unavailable), at: start.addingTimeInterval(seconds))
            XCTAssertTrue(state.status.isCharging)
        }
        state.expireInference(at: start.addingTimeInterval(150))
        XCTAssertEqual(state.level, 41)
        XCTAssertEqual(state.status, .unavailable)
        state.observe(BatteryObservation(level: 42, status: .unavailable), at: start.addingTimeInterval(160))
        XCTAssertTrue(state.status.isCharging)
    }

    func testChargingExpiryDoesNotDependOnNewBatteryNotifications() {
        var state = WhoopBatteryState(cachedLevel: 90)
        let start = Date(timeIntervalSince1970: 1_000)
        state.observe(BatteryObservation(level: 98, status: .unavailable), at: start)
        state.observe(BatteryObservation(level: 99, status: .unavailable), at: start)
        state.expireInference(at: start.addingTimeInterval(120))
        XCTAssertEqual(state.status, .unavailable)
        XCTAssertEqual(state.level, 99)
        state.observe(BatteryObservation(level: 99, status: .unavailable), at: start.addingTimeInterval(121))
        XCTAssertEqual(state.status, .unavailable)
    }

    func testStrapAndPowerPackChargeIndependentlyAndResetWithoutLosingLevels() {
        var strap = WhoopBatteryState()
        var pack = WhoopBatteryState()
        let start = Date(timeIntervalSince1970: 1_000)
        strap.observe(BatteryObservation(level: 50, status: .unavailable), at: start)
        pack.observe(BatteryObservation(level: 50, status: .unavailable), at: start)
        strap.observe(BatteryObservation(level: 51, status: .unavailable), at: start)
        pack.observe(BatteryObservation(level: 49, status: .unavailable), at: start)
        XCTAssertTrue(strap.status.isCharging)
        XCTAssertFalse(pack.status.isCharging)
        pack.observe(BatteryObservation(level: 50, status: .unavailable), at: start.addingTimeInterval(30))
        strap.expireInference(at: start.addingTimeInterval(120))
        XCTAssertFalse(strap.status.isCharging)
        XCTAssertTrue(pack.status.isCharging)
        pack.resetConnection()
        XCTAssertEqual(pack.level, 50)
        XCTAssertEqual(pack.status, .unavailable)
    }

    func testHardwareChargeStateOverridesPowerPresenceAndTrendExpiry() {
        XCTAssertEqual(WhoopBluetoothPolicy.batteryLevelStatus(Data([0, 0x43, 0])), .notCharging)
        XCTAssertEqual(WhoopBluetoothPolicy.batteryLevelStatus(Data([0, 0x69, 0])), .notCharging)
        XCTAssertEqual(WhoopBluetoothPolicy.batteryLevelStatus(Data([0, 0x03, 0])), .unknown(rawValue: 3))
        var state = WhoopBatteryState()
        let start = Date(timeIntervalSince1970: 1_000)
        state.observe(BatteryObservation(level: 50, status: .charging), at: start)
        state.expireInference(at: start.addingTimeInterval(300))
        XCTAssertTrue(state.status.isCharging)
        state.observe(BatteryObservation(level: nil, status: .notCharging), at: start.addingTimeInterval(301))
        XCTAssertFalse(state.status.isCharging)
    }

    func testHistoricalChunkAcknowledgementSuppressesBurstButAllowsRetry() {
        let endData: [UInt8] = [0, 1, 2, 3, 4, 5, 6, 7]
        let acknowledgedAt = Date(timeIntervalSince1970: 100)

        XCTAssertTrue(
            WhoopBluetoothPolicy.shouldAcknowledgeChunk(
                endData: endData,
                previousEndData: nil,
                previousAcknowledgedAt: nil,
                now: acknowledgedAt
            )
        )
        XCTAssertFalse(
            WhoopBluetoothPolicy.shouldAcknowledgeChunk(
                endData: endData,
                previousEndData: endData,
                previousAcknowledgedAt: acknowledgedAt,
                now: acknowledgedAt.addingTimeInterval(1.99)
            )
        )
        XCTAssertTrue(
            WhoopBluetoothPolicy.shouldAcknowledgeChunk(
                endData: endData,
                previousEndData: endData,
                previousAcknowledgedAt: acknowledgedAt,
                now: acknowledgedAt.addingTimeInterval(2)
            )
        )
        XCTAssertFalse(
            WhoopBluetoothPolicy.shouldAcknowledgeChunk(
                endData: [0, 1],
                previousEndData: nil,
                previousAcknowledgedAt: nil,
                now: acknowledgedAt
            )
        )
    }

    func testHistoricalMetadataValidatesIntegrityAndExtractsChunkEnd() throws {
        let chunkEnd: [UInt8] = [8, 7, 6, 5, 4, 3, 2, 1]
        let frame = WhoopTestFrameFactory.historicalMetadata(type: 2, chunkEnd: chunkEnd)

        let metadata = try XCTUnwrap(
            WhoopHistoricalMetadata(data: frame, frameType: .historicalMetadata)
        )
        XCTAssertEqual(metadata.type, .chunkEnd)
        XCTAssertEqual(metadata.chunkEndData, chunkEnd)
        XCTAssertFalse(metadata.shouldForcePresentation(historicalSyncActive: true))

        var corrupted = frame
        corrupted[12] ^= 0xFF
        XCTAssertNil(WhoopHistoricalMetadata(data: corrupted, frameType: .historicalMetadata))
        XCTAssertNil(WhoopHistoricalMetadata(data: frame, frameType: .realtimeHeartRate))
        XCTAssertNil(
            WhoopHistoricalMetadata(
                data: Data(repeating: 0, count: 12), frameType: .historicalMetadata
            )
        )
        XCTAssertNil(
            WhoopHistoricalMetadata(
                data: WhoopTestFrameFactory.historicalMetadata(
                    type: 2,
                    chunkEnd: chunkEnd,
                    length: 32
                ),
                frameType: .historicalMetadata
            ))
    }

    func testHistoricalMetadataPresentationAndCompletionPolicies() throws {
        let start = try XCTUnwrap(
            WhoopHistoricalMetadata(
                data: WhoopTestFrameFactory.historicalMetadata(type: 1),
                frameType: .historicalMetadata
            ))
        let complete = try XCTUnwrap(
            WhoopHistoricalMetadata(
                data: WhoopTestFrameFactory.historicalMetadata(type: 3, frameType: 56),
                frameType: .historicalMetadataAlternate
            ))

        XCTAssertTrue(start.shouldForcePresentation(historicalSyncActive: false))
        XCTAssertFalse(complete.shouldForcePresentation(historicalSyncActive: false))
        XCTAssertTrue(complete.shouldForcePresentation(historicalSyncActive: true))

        XCTAssertFalse(
            WhoopBluetoothPolicy.shouldAnalyzeHistoryCompletion(
                metadataType: .chunkEnd,
                historicalSyncActive: true
            )
        )
        XCTAssertTrue(
            WhoopBluetoothPolicy.shouldAnalyzeHistoryCompletion(
                metadataType: .historyComplete,
                historicalSyncActive: true
            )
        )
        XCTAssertFalse(
            WhoopBluetoothPolicy.shouldAnalyzeHistoryCompletion(
                metadataType: .historyComplete,
                historicalSyncActive: false
            )
        )
    }

}
