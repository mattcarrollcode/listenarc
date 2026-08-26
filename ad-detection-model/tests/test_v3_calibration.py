import json

import pytest

from admodel.v3_calibration import (
    CalibrationError,
    CalibrationMapping,
    apply_calibration,
    expected_calibration_error,
    fit_calibration,
    fit_from_rows,
    read_calibration,
    write_calibration,
)


def test_weighted_isotonic_mapping_is_monotone_and_has_endpoints():
    result = fit_calibration(
        [0.1, 0.2, 0.3, 0.8, 0.9],
        [0, 0, 1, 1, 1],
    )
    assert isinstance(result.mapping, CalibrationMapping)
    assert result.mapping.knots[0][0] == 0.0
    assert result.mapping.knots[-1][0] == 1.0
    values = result.mapping.transform([0.0, 0.1, 0.25, 0.9, 1.0])
    assert values == sorted(values)
    assert 0.0 <= result.ece <= 1.0


def test_ece_uses_probability_and_observed_frequency():
    assert expected_calibration_error([0.1, 0.9], [0, 1], n_bins=2) == pytest.approx(0.1)


def test_fit_from_rows_rejects_non_calibration_partition():
    rows = [
        {"partition": "calibration", "rawProbability": 0.2, "label": 0},
        {"partition": "test", "rawProbability": 0.8, "label": 1},
    ]
    with pytest.raises(CalibrationError, match="non-calibration"):
        fit_from_rows(rows)


def test_weighted_fit_and_serialization_round_trip(tmp_path):
    result = fit_from_rows(
        [
            {"partition": "calibration", "rawProbability": 0.1, "label": 0, "weight": 3},
            {"partition": "calibration", "rawProbability": 0.9, "label": 1, "weight": 1},
        ],
        weight_key="weight",
    )
    path = write_calibration(tmp_path / "calibration.json", result)
    loaded = read_calibration(path)
    assert loaded.as_dict() == result.mapping.as_dict()
    assert apply_calibration(loaded, [0.1, 0.9]) == pytest.approx(
        result.mapping.transform([0.1, 0.9])
    )
    payload = json.loads(path.read_text())
    assert payload["method"] == "isotonic"
    assert payload["sampleCount"] == 2


def test_mapping_rejects_non_monotone_knots():
    with pytest.raises(CalibrationError):
        CalibrationMapping.from_dict({
            "method": "isotonic",
            "knots": [[0.0, 0.8], [0.5, 0.2], [1.0, 1.0]],
        })
