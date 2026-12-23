"""Fit the offline cardiovascular curve from archived minute graphs and day labels.

Keep all inputs and output outside the repository. Graph points approximate
one minute each. Never apply this assumption to live strap observations.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import math
from datetime import date
from pathlib import Path
from typing import Any

import numpy as np
from backtest_sleep_score import load_records, local_zone, parse_instant
from phone_shipping_core import validate_strain_model
from scipy.optimize import least_squares

MINIMUM_FRACTION = 0.30
HOLDOUT = 64


def histogram(graph: dict[str, Any]) -> np.ndarray:
    # Adjacent plot segments can share an endpoint.
    minutes: dict[float, int] = {}
    for item in graph["plots"]:
        for segment in item["plot"].get("segments", []):
            for point in segment["points"]:
                info = point.get("data_scrubber_details")
                if not info or info.get("unit_display") != "bpm":
                    continue
                bpm = info["value"]
                position = float(point["position_x"])
                if not math.isfinite(position) or not 30 <= bpm <= 240:
                    continue
                if minutes.setdefault(position, round(bpm)) != round(bpm):
                    raise ValueError("Conflicting HR samples at a shared graph position")
    return np.bincount(list(minutes.values()), minlength=241)


def inputs(
    daily: Path, metrics: Path, workouts: Path
) -> tuple[list[str], np.ndarray, np.ndarray, np.ndarray]:
    labels = {}
    for row in json.loads(metrics.read_text())["daily"]:
        if row.get("officialDayStrain") is not None:
            labels[row["dateKey"]] = float(row["officialDayStrain"])
    strength = {
        parse_instant(w["start"]).astimezone(local_zone(w["timezone_offset"])).date().isoformat()
        for w in load_records(workouts)
        if any(term in w["sport_name"].lower() for term in ("weight", "strength", "powerlift"))
    }
    rows = {}
    for path in daily.glob("*-tilt-view.json"):
        key = date.fromisoformat(path.name.removesuffix("-tilt-view.json")[-10:]).isoformat()
        if key not in labels:
            continue
        graph = json.loads(path.read_text()).get("graph")
        if graph:
            counts = histogram(graph)
            if counts.any():
                if key in rows:
                    raise ValueError("Duplicate daily graph")
                rows[key] = counts
    days = sorted(rows)
    return (
        days,
        np.asarray([rows[d] for d in days]),
        np.asarray([labels[d] for d in days]),
        np.asarray([d not in strength for d in days], dtype=bool),
    )


def scores(x: np.ndarray, maximum: float, curve: dict[str, Any]) -> np.ndarray:
    floor = curve.get("minimumHeartRateFraction", 0.5)
    relative = np.clip((np.arange(241) / maximum - floor) / (1 - floor), 0, 1)
    load = x @ (relative ** curve["exponent"])
    return np.asarray(np.clip(curve["scoreScale"] * np.log1p(load / curve["loadScale"]), 0, 20.9))


def fit(x: np.ndarray, y: np.ndarray, maximum: float) -> dict[str, float]:
    def curve(p: np.ndarray) -> dict[str, float]:
        return {
            "exponent": float(p[0]),
            "loadScale": float(p[1]),
            "scoreScale": float(p[2]),
            "minimumHeartRateFraction": MINIMUM_FRACTION,
        }

    result = least_squares(
        lambda p: scores(x, maximum, curve(p)) - y,
        [2, 0.5, 4],
        bounds=([0.1, 0.000001, 2], [10, 1e9, 15]),
        loss="soft_l1",
        f_scale=0.7,
    )
    if not result.success:
        raise ValueError("Daily calibration did not converge")
    return curve(result.x)


def evaluate(
    days: list[str], x: np.ndarray, y: np.ndarray, eligible: np.ndarray, baseline: dict[str, Any]
) -> dict[str, Any]:
    maximum = float(baseline["maximumHeartRate"])
    training = eligible & (np.arange(len(days)) < len(days) - HOLDOUT)
    if training.sum() < 120 or not np.all((y >= 0) & (y <= 21)):
        raise ValueError("Insufficient history or invalid labels")
    candidate = fit(x[training], y[training], maximum)
    test = slice(-HOLDOUT, None)

    def errors(params: dict[str, Any]) -> np.ndarray:
        return np.asarray(np.abs(scores(x[test], maximum, params) - y[test]))

    new = errors(candidate)
    old = errors(baseline["calibration"])
    if (
        new.mean() > 1
        or new.mean() >= old.mean()
        or np.percentile(new, 90) > np.percentile(old, 90)
    ):
        raise ValueError("Daily calibration failed held-out error limits")
    final = fit(x[eligible], y[eligible], maximum)
    identity = json.dumps([maximum, final], sort_keys=True, allow_nan=False).encode()
    digest = hashlib.sha256(
        json.dumps([days, x.tolist(), y.tolist(), eligible.tolist()]).encode()
    ).hexdigest()
    return {
        "calibration": {
            "version": "daily_cardio_v2_" + hashlib.sha256(identity).hexdigest()[:12],
            **final,
        },
        "maximumHeartRate": maximum,
        "sourceSHA256": digest,
        "evaluation": {
            "trainCount": int(training.sum()),
            "holdoutCount": HOLDOUT,
            "holdoutStart": days[-HOLDOUT],
            "holdoutEnd": days[-1],
            "validationCalibration": candidate,
            "baselineVersion": baseline["calibration"]["version"],
            "baselineMAE": float(old.mean()),
            "holdoutMAE": float(new.mean()),
            "p90AbsoluteError": float(np.percentile(new, 90)),
            "withinOnePoint": float((new <= 1).mean()),
            "finalFitCount": int(eligible.sum()),
            "observedMinutes": int(x.sum()),
        },
        "limitations": [
            "Archived graph minutes approximate exposure, with potentially different day boundaries.",
            "Known strength dates excluded from fitting. No estimate of muscular load.",
        ],
    }


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    for arg in ("daily", "metrics", "workouts", "baseline", "output"):
        parser.add_argument(arg, type=Path)
    args = parser.parse_args()
    validate_strain_model(args.baseline)
    model = evaluate(
        *inputs(args.daily, args.metrics, args.workouts), json.loads(args.baseline.read_text())
    )
    with args.output.open("x", encoding="utf-8") as f:
        json.dump(model, f, indent=2, allow_nan=False)
    validate_strain_model(args.output)
    print(json.dumps(model["evaluation"], indent=2))


if __name__ == "__main__":
    main()
