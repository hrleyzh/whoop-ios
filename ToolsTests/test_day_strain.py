import json
from pathlib import Path
from typing import Any

import backtest_day_strain as strain
import numpy as np
import pytest
from phone_shipping_core import ShippingError, validate_strain_model


def curve() -> dict[str, Any]:
    return {"version": "synthetic", "exponent": 2.0, "loadScale": 1.0, "scoreScale": 4.0}


def test_shared_endpoints_gaps_and_units() -> None:
    def point(x: float, value: int, unit: str = "bpm") -> dict[str, Any]:
        return {"position_x": x, "data_scrubber_details": {"value": value, "unit_display": unit}}

    segments = [
        {"points": [point(0, 60), point(0.1, 130)]},
        {"points": [point(0.1, 130), point(0.9, 0), point(0.95, 99, "percent"), point(1, 210)]},
    ]
    graph = {"plots": [{"plot": {"segments": segments}}]}
    x = strain.histogram(graph)
    assert x.sum() == 3
    daily = {**curve(), "minimumHeartRateFraction": 0.3}
    assert strain.scores(x, 200, daily) == pytest.approx(4 * np.log1p(1.25))
    assert strain.scores(x, 200, curve()) == pytest.approx(4 * np.log1p(1.09))
    segments[1]["points"].append(point(0.1, 170))
    with pytest.raises(ValueError, match="Conflicting"):
        strain.histogram(graph)


def test_chronological_holdout_and_strength_exclusion() -> None:
    rng = np.random.default_rng(7)
    x = rng.integers(0, 10, size=(240, 241))
    x[:, :40] = 0
    x[:, 140:] = 0
    y = strain.scores(x, 200, {**curve(), "minimumHeartRateFraction": 0.3})
    eligible = np.ones(len(y), dtype=bool)
    eligible[0] = False
    y[0] = 20
    baseline = {"calibration": curve(), "maximumHeartRate": 200}
    days = [str(i) for i in range(len(y))]
    result = strain.evaluate(days, x, y, eligible, baseline)
    report = result["evaluation"]
    assert report["trainCount"] == len(y) - strain.HOLDOUT - 1
    assert report["finalFitCount"] == len(y) - 1
    assert report["holdoutMAE"] < 1e-4
    y[-1] += 1
    rerun = strain.evaluate(days, x, y, eligible, baseline)
    assert rerun["evaluation"]["validationCalibration"] == report["validationCalibration"]
    assert rerun["evaluation"]["holdoutMAE"] > report["holdoutMAE"]
    y[-strain.HOLDOUT :] = 0
    with pytest.raises(ValueError, match="held-out"):
        strain.evaluate(days, x, y, eligible, baseline)


def test_shipping_validates_both_calibration_formats(tmp_path: Path) -> None:
    path = tmp_path / "curve.json"
    model = {"calibration": curve(), "maximumHeartRate": 200}
    path.write_text(json.dumps(model))
    validate_strain_model(path)
    for invalid in [-1, 1, True, None]:
        path.write_text(
            json.dumps({**model, "calibration": {**curve(), "minimumHeartRateFraction": invalid}})
        )
        with pytest.raises(ShippingError, match="minimumHeartRateFraction"):
            validate_strain_model(path)
