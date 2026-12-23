from __future__ import annotations

import json
from datetime import date, timedelta
from pathlib import Path
from typing import Any

import backtest_recovery_score as recovery
import backtest_sleep_score as sleep
import numpy as np
from generated_model_features import RECOVERY_FEATURE_NAMES, SLEEP_FEATURE_NAMES


def night(day: date, target: float = 80) -> dict[str, Any]:
    return {
        "date": day,
        "duration": 480.0,
        "efficiency": 95.0,
        "start_minute": 1_410.0,
        "end_minute": 450.0,
        "need": 500.0,
        "sufficiency": 96.0,
        "consistency": 85.0,
        "target": target,
    }


def test_time_helpers_cover_midnight_and_offsets() -> None:
    instant = sleep.parse_instant("2026-09-11T03:30:00Z")

    assert sleep.minute_of_day(instant.astimezone(sleep.local_zone("-04:00"))) == 23 * 60 + 30
    assert sleep.circular_distance(10, 1_430) == 20
    assert sleep.circular_distance(100, 140) == 40


def test_sleep_features_are_fixed_width_and_ignore_future_rows() -> None:
    start = date(2026, 1, 1)
    nights = [night(start + timedelta(days=index), 70 + index) for index in range(10)]

    baseline = sleep.local_features(nights[:9], 8)
    with_future = sleep.local_features(nights, 8)

    assert len(baseline) == 50
    assert baseline == with_future
    assert all(np.isfinite(value) for value in baseline)


def test_recovery_features_are_fixed_width_and_past_only() -> None:
    start = date(2026, 1, 1)
    nights = [night(start + timedelta(days=index), 70 + index) for index in range(12)]
    hrv = {item["date"]: 60.0 + index for index, item in enumerate(nights)}
    rhr = {item["date"]: 55.0 - index / 10 for index, item in enumerate(nights)}
    steps = {item["date"]: 8_000.0 + index * 100 for index, item in enumerate(nights)}

    baseline = recovery.recovery_features(nights[:10], 9, hrv, rhr, steps)
    hrv[nights[10]["date"]] = 999
    rhr[nights[10]["date"]] = 999
    steps[nights[10]["date"]] = 999_999
    with_future = recovery.recovery_features(nights, 9, hrv, rhr, steps)

    assert len(baseline) == recovery.FEATURE_COUNT
    assert np.allclose(baseline, with_future, equal_nan=True)


def test_metrics_report_exact_predictions() -> None:
    observed = np.asarray([10.0, 20.0, 30.0])
    measured = sleep.metrics(observed, observed.copy())

    assert measured["mae"] == 0
    assert measured["rmse"] == 0
    assert measured["r2"] == 1
    assert measured["withinTwoPoints"] == 1


def test_python_features_match_shared_golden_vectors() -> None:
    fixture_path = (
        Path(__file__).resolve().parents[1] / "WhoopPrivateTests/Fixtures/model-feature-golden.json"
    )
    fixture = json.loads(fixture_path.read_text(encoding="utf-8"))
    sleep_fixture = fixture["sleep"]
    sleep_input = sleep_fixture["input"]
    current = night(date.fromisoformat(sleep_input["dateKey"]), target=85)

    sleep_features = sleep.local_features([current], 0)
    assert sleep_fixture["featureNames"] == SLEEP_FEATURE_NAMES
    assert np.allclose(sleep_features, sleep_fixture["features"], atol=1e-12)

    recovery_fixture = fixture["recovery"]
    recovery_input = recovery_fixture["input"]
    current_day = current["date"]
    recovery_features = recovery.recovery_features(
        [current],
        0,
        {current_day: recovery_input["hrv"]},
        {current_day: recovery_input["rhr"]},
        {current_day: recovery_input["steps"]},
    )
    assert recovery_fixture["featureNames"] == RECOVERY_FEATURE_NAMES
    assert np.allclose(recovery_features, recovery_fixture["features"], atol=1e-12)


def test_short_sleep_is_bounded_and_history_independent() -> None:
    x = np.zeros((5, recovery.FEATURE_COUNT))
    x[:, 0] = [60, 180, 240, 360, 480]
    assert recovery.short_sleep(x).tolist() == [9, 9, 4, 0, 0]
    x[:, 1:] = 999
    assert recovery.short_sleep(x).tolist() == [9, 9, 4, 0, 0]


def test_export_uses_only_morning_inputs(tmp_path: Path) -> None:
    rng = np.random.default_rng(42)
    x = rng.uniform(0.5, 1.5, size=(60, recovery.FEATURE_COUNT))
    x[:, 0] *= 360
    y = 60 + 10 * x[:, 50] - 2 * recovery.short_sleep(x)
    output = tmp_path / "recovery.json"
    recovery.export_model(output, x, y, date(2025, 1, 1), {})
    model = json.loads(output.read_text())
    excluded = [
        i
        for i, name in enumerate(RECOVERY_FEATURE_NAMES)
        if "steps" in name or "sleepScore" in name
    ]
    assert all(model["ridgeModel"]["coefficients"][i] == 0 for i in excluded)
    assert all(
        set(tree["features"]).isdisjoint(excluded) for tree in model["boostedModel"]["trees"]
    )
    altered = x.copy()
    altered[:, excluded] = 999
    recovery.export_model(output, altered, y, date(2025, 1, 1), {})
    changed = json.loads(output.read_text())
    for key in ("shortSleepCoefficient", "boostedModel"):
        assert changed[key] == model[key]
    assert changed["ridgeModel"]["coefficients"] == model["ridgeModel"]["coefficients"]


def test_duration_model_export_preserves_feature_indices() -> None:
    rng = np.random.default_rng(19)
    x = rng.normal(size=(48, len(SLEEP_FEATURE_NAMES)))
    cols = sleep.NEED_COLUMNS
    assert [SLEEP_FEATURE_NAMES[i] for i in cols] == [
        f"lag{i}.durationMinutes" for i in range(1, 8)
    ] + ["summary.durationMean4", "summary.durationStandardDeviation4"]
    trained = sleep.need_model().fit(x[:, cols], 500 + 30 * x[:, cols[0]])
    exported = sleep.serialize_boosted(trained, cols)
    for row in x:
        value = exported["initialPrediction"]
        for tree in exported["trees"]:
            node = 0
            while tree["childrenLeft"][node] >= 0:
                i = tree["features"][node]
                assert i in cols
                branch = "childrenLeft" if row[i] <= tree["thresholds"][node] else "childrenRight"
                node = tree[branch][node]
            value += exported["learningRate"] * tree["values"][node]
        assert np.isclose(value, trained.predict(row[None, cols])[0], atol=1e-9, rtol=0)
