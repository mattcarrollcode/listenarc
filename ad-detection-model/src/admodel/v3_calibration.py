"""Calibration of v3 line probabilities.

Calibration is intentionally a release-time operation, not part of the model
or engine.  ``fit_calibration`` accepts only the rows supplied by the caller;
``fit_from_rows`` adds the important guard that every row belongs to the
calibration partition.  The serialized mapping is compatible with the Swift
runtime's compact isotonic representation::

    {"method": "isotonic", "knots": [[0.0, 0.02], [1.0, 0.97]]}

The ECE returned by this module is the fit-partition ECE.  A final report must
compute ECE again on the untouched podcast test set; the fit value is useful
for release provenance but is not a substitute for that gate.
"""

from __future__ import annotations

import argparse
import json
import math
from dataclasses import dataclass
from pathlib import Path
from typing import Any, Iterable, Mapping, Sequence


class CalibrationError(ValueError):
    """Raised when calibration data or serialized knots are malformed."""


def _finite(value: Any, field: str) -> float:
    try:
        result = float(value)
    except (TypeError, ValueError) as exc:
        raise CalibrationError(f"{field} must be numeric") from exc
    if not math.isfinite(result):
        raise CalibrationError(f"{field} must be finite")
    return result


def _probability(value: Any, field: str) -> float:
    result = _finite(value, field)
    if not 0.0 <= result <= 1.0:
        raise CalibrationError(f"{field} must be in [0, 1]")
    return result


def _label(value: Any, field: str) -> int:
    if isinstance(value, bool):
        return int(value)
    try:
        numeric = float(value)
    except (TypeError, ValueError) as exc:
        raise CalibrationError(f"{field} must be 0 or 1") from exc
    if not math.isfinite(numeric) or numeric not in (0.0, 1.0):
        raise CalibrationError(f"{field} must be 0 or 1")
    return int(numeric)


@dataclass(frozen=True)
class CalibrationMapping:
    """A monotone mapping from raw to calibrated line probability."""

    method: str
    knots: tuple[tuple[float, float], ...]

    def __post_init__(self) -> None:
        if str(self.method).casefold() != "isotonic":
            raise CalibrationError(f"unsupported calibration method {self.method!r}")
        if not self.knots:
            raise CalibrationError("an isotonic mapping needs at least one knot")
        previous_raw: float | None = None
        previous_calibrated: float | None = None
        for index, pair in enumerate(self.knots):
            if len(pair) != 2:
                raise CalibrationError(f"knot {index} must contain two values")
            raw = _probability(pair[0], f"knots[{index}][0]")
            calibrated = _probability(pair[1], f"knots[{index}][1]")
            if previous_raw is not None and raw <= previous_raw:
                raise CalibrationError("isotonic raw knot values must be strictly increasing")
            if previous_calibrated is not None and calibrated < previous_calibrated:
                raise CalibrationError("isotonic calibrated values must be non-decreasing")
            previous_raw, previous_calibrated = raw, calibrated

    @classmethod
    def from_dict(cls, value: Mapping[str, Any]) -> "CalibrationMapping":
        if str(value.get("method", "")).casefold() != "isotonic":
            raise CalibrationError("calibration mapping must use method isotonic")
        raw_knots = value.get("knots", [])
        if not isinstance(raw_knots, Sequence) or isinstance(raw_knots, (str, bytes)):
            raise CalibrationError("calibration knots must be a sequence")
        knots: list[tuple[float, float]] = []
        for index, pair in enumerate(raw_knots):
            if not isinstance(pair, Sequence) or isinstance(pair, (str, bytes)) or len(pair) != 2:
                raise CalibrationError(f"knots[{index}] must contain two values")
            knots.append((_probability(pair[0], f"knots[{index}][0]"), _probability(pair[1], f"knots[{index}][1]")))
        return cls(method="isotonic", knots=tuple(knots))

    def as_dict(self) -> dict[str, Any]:
        return {
            "method": "isotonic",
            "knots": [[float(raw), float(calibrated)] for raw, calibrated in self.knots],
        }

    def apply(self, value: float) -> float:
        """Apply endpoint-clamped, linearly interpolated isotonic knots."""

        raw = _probability(value, "raw_probability")
        if raw <= self.knots[0][0]:
            return self.knots[0][1]
        if raw >= self.knots[-1][0]:
            return self.knots[-1][1]
        for lower, upper in zip(self.knots, self.knots[1:]):
            if raw > upper[0]:
                continue
            width = upper[0] - lower[0]
            fraction = (raw - lower[0]) / width
            return lower[1] + fraction * (upper[1] - lower[1])
        return self.knots[-1][1]

    def transform(self, values: Iterable[float]) -> list[float]:
        return [self.apply(value) for value in values]


@dataclass(frozen=True)
class CalibrationResult:
    mapping: CalibrationMapping
    ece: float
    sample_count: int
    positive_rate: float
    bins: tuple[dict[str, float | int], ...]

    @property
    def calibration(self) -> dict[str, Any]:
        return self.mapping.as_dict()

    def as_dict(self) -> dict[str, Any]:
        return {
            "calibration": self.mapping.as_dict(),
            "method": self.mapping.method,
            "ece": self.ece,
            "sampleCount": self.sample_count,
            "positiveRate": self.positive_rate,
            "reliability": [dict(item) for item in self.bins],
        }


def _validate_samples(
    raw_probabilities: Sequence[Any],
    labels: Sequence[Any],
    sample_weights: Sequence[Any] | None,
) -> tuple[list[float], list[int], list[float]]:
    if len(raw_probabilities) != len(labels):
        raise CalibrationError("probabilities and labels must have equal lengths")
    if not raw_probabilities:
        raise CalibrationError("calibration requires at least one sample")
    if sample_weights is not None and len(sample_weights) != len(raw_probabilities):
        raise CalibrationError("sample_weights and probabilities must have equal lengths")
    probabilities = [_probability(value, f"probabilities[{index}]") for index, value in enumerate(raw_probabilities)]
    targets = [_label(value, f"labels[{index}]") for index, value in enumerate(labels)]
    if sample_weights is None:
        weights = [1.0 for _ in probabilities]
    else:
        weights = [
            _finite(value, f"sample_weights[{index}]")
            for index, value in enumerate(sample_weights)
        ]
    if any(value <= 0 for value in weights):
        raise CalibrationError("sample weights must be positive")
    return probabilities, targets, weights


def _pava(probabilities: Sequence[float], labels: Sequence[int], weights: Sequence[float]) -> list[tuple[float, float]]:
    """Fit a weighted pool-adjacent-violators isotonic mapping."""

    samples = sorted(zip(probabilities, labels, weights), key=lambda value: value[0])
    # First combine duplicate x values.  This guarantees strictly increasing
    # knot x values after PAVA and makes the output stable across Python/sklearn
    # versions.
    grouped: list[list[float]] = []  # [x, weight, weighted-positive]
    for probability, label, weight in samples:
        if grouped and probability == grouped[-1][0]:
            grouped[-1][1] += weight
            grouped[-1][2] += weight * label
        else:
            grouped.append([probability, weight, weight * label])
    blocks: list[dict[str, Any]] = [
        {"x": [row[0]], "weight": row[1], "positive": row[2]}
        for row in grouped
    ]
    index = 0
    while index < len(blocks) - 1:
        left, right = blocks[index], blocks[index + 1]
        left_mean = left["positive"] / left["weight"]
        right_mean = right["positive"] / right["weight"]
        if left_mean <= right_mean + 1e-15:
            index += 1
            continue
        merged = {
            "x": left["x"] + right["x"],
            "weight": left["weight"] + right["weight"],
            "positive": left["positive"] + right["positive"],
        }
        blocks[index:index + 2] = [merged]
        if index:
            index -= 1
    knots: list[tuple[float, float]] = []
    for block in blocks:
        mean = min(1.0, max(0.0, block["positive"] / block["weight"]))
        knots.extend((float(x), mean) for x in block["x"])
    # Endpoint knots make extrapolation explicit and are also convenient for
    # the Swift release validator.  Dedupe if the observed range already
    # reaches an endpoint.
    if knots[0][0] > 0.0:
        knots.insert(0, (0.0, knots[0][1]))
    if knots[-1][0] < 1.0:
        knots.append((1.0, knots[-1][1]))
    return knots


def reliability_bins(
    probabilities: Sequence[Any],
    labels: Sequence[Any],
    *,
    n_bins: int = 10,
    sample_weights: Sequence[Any] | None = None,
) -> list[dict[str, float | int]]:
    """Return equal-width reliability-bin statistics."""

    if n_bins < 1:
        raise CalibrationError("n_bins must be positive")
    values, targets, weights = _validate_samples(probabilities, labels, sample_weights)
    bins: list[dict[str, float | int]] = []
    for bin_index in range(n_bins):
        lower = bin_index / n_bins
        upper = (bin_index + 1) / n_bins
        selected = [
            index for index, probability in enumerate(values)
            if lower <= probability < upper
            or (bin_index == n_bins - 1 and lower <= probability <= upper)
        ]
        total_weight = sum(weights[index] for index in selected)
        count = len(selected)
        mean_probability = (
            sum(values[index] * weights[index] for index in selected) / total_weight
            if total_weight else 0.0
        )
        accuracy = (
            sum(targets[index] * weights[index] for index in selected) / total_weight
            if total_weight else 0.0
        )
        bins.append({
            "bin": bin_index,
            "lower": lower,
            "upper": upper,
            "count": count,
            "weight": total_weight,
            "confidence": mean_probability,
            "accuracy": accuracy,
        })
    return bins


def expected_calibration_error(
    probabilities: Sequence[Any],
    labels: Sequence[Any],
    *,
    n_bins: int = 10,
    sample_weights: Sequence[Any] | None = None,
) -> float:
    bins = reliability_bins(
        probabilities, labels, n_bins=n_bins, sample_weights=sample_weights
    )
    total = sum(float(item["weight"]) for item in bins)
    if total <= 0:
        return 0.0
    return sum(
        float(item["weight"]) / total
        * abs(float(item["accuracy"]) - float(item["confidence"]))
        for item in bins
    )


# Short, familiar alias used by report code.
ece = expected_calibration_error


def fit_isotonic(
    raw_probabilities: Sequence[Any],
    labels: Sequence[Any],
    *,
    sample_weights: Sequence[Any] | None = None,
) -> CalibrationMapping:
    probabilities, targets, weights = _validate_samples(raw_probabilities, labels, sample_weights)
    return CalibrationMapping(method="isotonic", knots=tuple(_pava(probabilities, targets, weights)))


def fit_calibration(
    raw_probabilities: Sequence[Any],
    labels: Sequence[Any],
    *,
    method: str = "isotonic",
    sample_weights: Sequence[Any] | None = None,
    n_bins: int = 10,
) -> CalibrationResult:
    """Fit a mapping and report its (fit-partition) ECE."""

    if method.casefold() != "isotonic":
        raise CalibrationError("v3 currently supports only method isotonic")
    probabilities, targets, weights = _validate_samples(raw_probabilities, labels, sample_weights)
    mapping = fit_isotonic(probabilities, targets, sample_weights=weights)
    calibrated = mapping.transform(probabilities)
    bins = reliability_bins(calibrated, targets, n_bins=n_bins, sample_weights=weights)
    return CalibrationResult(
        mapping=mapping,
        ece=expected_calibration_error(calibrated, targets, n_bins=n_bins, sample_weights=weights),
        sample_count=len(targets),
        positive_rate=sum(targets) / len(targets),
        bins=tuple(bins),
    )


def fit_from_rows(
    rows: Iterable[Mapping[str, Any]],
    *,
    probability_key: str = "rawProbability",
    label_key: str = "label",
    weight_key: str | None = None,
    partition_key: str = "partition",
    calibration_partition: str = "calibration",
    method: str = "isotonic",
    n_bins: int = 10,
) -> CalibrationResult:
    """Fit only when every supplied row is from the calibration partition."""

    values = [dict(row) for row in rows]
    if not values:
        raise CalibrationError("calibration rows are empty")
    bad = [
        index for index, row in enumerate(values)
        if str(row.get(partition_key, "")) != calibration_partition
    ]
    if bad:
        raise CalibrationError(
            f"calibration fit received non-calibration rows at indices {bad[:5]}"
        )
    probabilities = [row.get(probability_key) for row in values]
    labels = [row.get(label_key) for row in values]
    weights = [row.get(weight_key) for row in values] if weight_key else None
    return fit_calibration(
        probabilities, labels, method=method, sample_weights=weights, n_bins=n_bins
    )


def apply_calibration(mapping: CalibrationMapping | Mapping[str, Any], values: Iterable[Any]) -> list[float]:
    selected = mapping if isinstance(mapping, CalibrationMapping) else CalibrationMapping.from_dict(mapping)
    return selected.transform([_probability(value, "raw_probability") for value in values])


def write_calibration(path: str | Path, result: CalibrationResult) -> Path:
    destination = Path(path)
    destination.parent.mkdir(parents=True, exist_ok=True)
    destination.write_text(json.dumps(result.as_dict(), indent=2, sort_keys=True) + "\n", encoding="utf-8")
    return destination


def read_calibration(path: str | Path) -> CalibrationMapping:
    payload = json.loads(Path(path).read_text(encoding="utf-8"))
    if not isinstance(payload, Mapping):
        raise CalibrationError("calibration JSON must be an object")
    mapping = payload.get("calibration", payload)
    if not isinstance(mapping, Mapping):
        raise CalibrationError("calibration field must be an object")
    return CalibrationMapping.from_dict(mapping)


# Keep the public names unsurprising for callers that use "fit calibrator"
# terminology.  The result-returning function remains the canonical API
# because the release needs both the mapping and the fit-partition ECE.
fit_calibrator = fit_calibration
fit_mapping = fit_isotonic
calibrate = apply_calibration


def main(argv: Sequence[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--rows", required=True, help="JSON array or JSONL calibration rows")
    parser.add_argument("--output", required=True)
    parser.add_argument("--probability-key", default="rawProbability")
    parser.add_argument("--label-key", default="label")
    parser.add_argument("--partition-key", default="partition")
    parser.add_argument("--partition", default="calibration")
    args = parser.parse_args(argv)
    path = Path(args.rows)
    text = path.read_text(encoding="utf-8")
    try:
        payload = json.loads(text)
        rows = payload if isinstance(payload, list) else [payload]
    except json.JSONDecodeError:
        rows = [json.loads(line) for line in text.splitlines() if line.strip()]
    result = fit_from_rows(
        rows,
        probability_key=args.probability_key,
        label_key=args.label_key,
        partition_key=args.partition_key,
        calibration_partition=args.partition,
    )
    write_calibration(args.output, result)
    print(json.dumps(result.as_dict(), indent=2, sort_keys=True))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
