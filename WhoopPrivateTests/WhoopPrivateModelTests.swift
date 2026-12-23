import XCTest

@testable import Whoop

final class WhoopPrivateModelTests: XCTestCase {
    func testPrivateCardiovascularCurveDecodes() throws {
        let model = try XCTUnwrap(WhoopStrainModel.load())
        let maximum = model.maximumHeartRate
        XCTAssertEqual(
            model.calibration.loadPerMinute(heartRate: maximum, maximumHeartRate: maximum), 1, accuracy: 1e-12)
        XCTAssertEqual(model.calibration.loadPerMinute(heartRate: 0, maximumHeartRate: maximum), 0)
    }

    func testPrivateRecoveryModelMatchesPythonExporter() throws {
        let model = try XCTUnwrap(
            RecoveryScoreModelBundle.load(),
            "The private Recovery model was not embedded in the test host."
        )
        var features = model.imputerMedians
        features[GeneratedModelFeatures.Recovery.currentHRVIndex] += 10
        features[GeneratedModelFeatures.Recovery.currentRHRIndex] -= 2
        features[GeneratedModelFeatures.Recovery.currentStepsIndex] = .nan
        features[GeneratedModelFeatures.Recovery.currentSleepScoreIndex] += 3

        let prediction = try XCTUnwrap(model.prediction(features))

        XCTAssertEqual(model.version, "whoop5_local_recovery_v2_morning")
        XCTAssertTrue(prediction.score.isFinite)
        XCTAssertTrue((0...99).contains(prediction.score))
        XCTAssertEqual(prediction.confidence, 0.90)
        XCTAssertNotNil(model.shortSleepCoefficient)
        features[GeneratedModelFeatures.Recovery.currentStepsIndex] = 25_000
        features[GeneratedModelFeatures.Recovery.currentSleepScoreIndex] = 1
        let changed = try XCTUnwrap(model.prediction(features))
        XCTAssertEqual(prediction.score, changed.score)
        XCTAssertEqual(prediction.confidence, changed.confidence)
        XCTAssertEqual(changed.stepsComponent, 0)
    }

    func testPrivateSleepScoreModelDecodesAndPredicts() throws {
        let path = try XCTUnwrap(
            Bundle.main.url(forResource: "whoop-score-model", withExtension: "json"),
            "The private Sleep model was not embedded in the test host."
        )
        let model = try JSONDecoder().decode(
            SleepScoreModelBundle.self,
            from: Data(contentsOf: path)
        )
        let current = SleepScoreNight(
            dateKey: "2026-09-07",
            durationMinutes: 480,
            efficiencyPercentage: 95,
            startMinute: 1_410,
            endMinute: 420
        )
        let prediction = model.predict(
            SleepScoreFeatureBuilder.features(current: current, history: [])
        )

        XCTAssertEqual(model.version, "whoop5_local_v6_duration_history")
        XCTAssertNotNil(prediction)
        XCTAssertTrue((0...99).contains(prediction ?? -1))
    }
}
