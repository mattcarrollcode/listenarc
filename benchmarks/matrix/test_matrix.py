from __future__ import annotations

import hashlib
import json
from pathlib import Path

import pytest

HERE = Path(__file__).resolve().parent
REPO = HERE.parents[1]
FITTED = ("indicator", "everyday-things", "p1-matt-tommy", "waveform")


def load(path: Path):
    return json.loads(path.read_text(encoding="utf-8"))


@pytest.mark.parametrize("version,expected_hash", [
    ("v1", "3ed8b0f4d112ee36e5713bf53b9f26d917104eda3c26725f6fb165579a94d9c0"),
    ("v2", "20fe626654fb9cb40b7a2aa6a2baaa0fb98c41db2a2d1c10ad73f8c6b080f824"),
])
def test_vendored_parser_is_verbatim(version, expected_hash):
    path = HERE / f"parsers/lexical_{version}.py"
    assert hashlib.sha256(path.read_bytes()).hexdigest() == expected_hash


@pytest.mark.parametrize("version,counts", [
    ("v1", {"indicator": 2, "everyday-things": 2, "p1-matt-tommy": 2, "waveform": 3}),
    ("v2", {"indicator": 2, "everyday-things": 3, "p1-matt-tommy": 4, "waveform": 4}),
])
def test_historical_parser_reproduces_fixture(version, counts):
    module = __import__(f"parsers.lexical_{version}", fromlist=["detect"])
    expected = load(HERE / f"fixtures/lexical_{version}_baseline.json")
    actual = {}
    for slug in FITTED:
        transcript = load(REPO / f"benchmarks/data/transcripts/{slug}.json")
        ads = module.detect(transcript["segments"])
        actual[slug] = {"slug": slug, "audioDurationSec": transcript["audioDurationSec"], "ads": ads}
        assert len(ads) == counts[slug]
    assert actual == expected


def test_generated_parser_inputs_are_complete():
    directory = HERE / "generated/inputs/parsers"
    if not directory.exists():
        pytest.skip("matrix inputs have not been generated")
    for parser in ("none", "v1", "v2", "v3"):
        payload = load(directory / f"{parser}.json")
        assert len(payload) == 57
        assert all("ads" in value for value in payload.values())
    assert all(not value["ads"] for value in load(directory / "none.json").values())


def test_matrix_controls_and_receipts():
    result = HERE / "results/matrix.json"
    if not result.exists():
        pytest.skip("matrix has not been scored")
    engine_paths = [HERE / f"generated/{policy}/none-none/engine.json" for policy in ("passthrough", "semicrf")]
    if not all(path.exists() for path in engine_paths):
        pytest.skip("matrix engine outputs have not been generated")
    payload = load(result)
    assert len(payload["cells"]) == 40
    for policy, engine_path in zip(("passthrough", "semicrf"), engine_paths, strict=True):
        engine = load(engine_path)
        assert all(not episode["blocks"] for episode in engine["episodes"])
        for parser in ("none", "v1", "v2", "v3"):
            for model in ("none", "v1", "v2", "v3", "v4"):
                receipt = load(HERE / f"generated/{policy}/{parser}-{model}/cell.json")
                output = HERE / f"generated/{policy}/{parser}-{model}/engine.json"
                assert hashlib.sha256(output.read_bytes()).hexdigest() == receipt["outputSha256"]
                if model == "none":
                    assert payload["cells"][f"{policy}/{parser}-{model}"]["variants"]["toggle-on"]["headline"]["ece"] is None


def test_scored_slices_model_provenance_and_curves():
    result = HERE / "results/matrix.json"
    if not result.exists():
        pytest.skip("matrix has not been scored")
    payload = load(result)
    assert {name: row["episodes"] for name, row in payload["slices"].items()} == {
        "headline": 41,
        "fitted": 4,
        "hardNegative": 12,
    }
    for model in ("v1", "v2", "v3", "v4"):
        provenance = payload["modelProvenance"]["models"][model]
        assert provenance["status"] == "measured"
        assert provenance["episodes"] == 57
        assert provenance["lines"] == 137_997
    for cell in payload["cells"].values():
        assert set(cell["variants"]) == {"toggle-on", "toggle-off"}
        for variant in cell["variants"].values():
            assert set(variant) == {"headline", "fitted", "hardNegative", "attribution"}
    assert len(payload["curves"]) == 8
    for curve_id, curve in payload["curves"].items():
        assert curve["status"] == "measured"
        assert curve["distinctBlockOutputs"] > 1
        assert len(curve["points"]) == 9
        assert len({row["blockSignature"] for row in curve["points"]}) > 1
        expected_knob = "decode.enterThreshold" if curve_id.startswith("passthrough/") else "acceptLogOdds"
        assert {row["knob"] for row in curve["points"]} == {expected_knob}


def test_w0_non_reproduction_is_explicit():
    receipt = HERE / "results/w0-parity.json"
    if not receipt.exists():
        pytest.skip("W0 has not been run")
    payload = load(receipt)
    assert payload["status"] in {"exact", "discrepant", "not-reproduced"}
    if payload["status"] != "exact":
        assert payload.get("cause")
