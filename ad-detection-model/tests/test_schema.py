import json
from pathlib import Path

import pytest

from admodel.schema import SchemaError, read_annotation_exports, read_gold_ads, read_transcript, verify_gold_line_indices


ROOT = Path(__file__).resolve().parents[1]


@pytest.mark.corpus
def test_real_gold_transcripts_and_line_indices():
    gold = read_gold_ads(ROOT / "data/ground_truth/ads.json")
    transcripts = {
        slug: read_transcript(ROOT / "data/transcripts" / f"{slug}.segments.jsonl", slug)
        for slug in gold
    }
    verify_gold_line_indices(gold, transcripts)
    assert sum(len(value.blocks) for value in gold.values()) == 13


@pytest.mark.corpus
def test_top100_json_transcript_reader():
    path = ROOT / "data/transcripts/top100/r001-the-daily-1200361736.json"
    transcript = read_transcript(path)
    assert transcript.slug == "r001-the-daily-1200361736"
    assert len(transcript.lines) > 100
    assert transcript.lines[0].words[0].confidence is not None


def test_annotation_export_reader(tmp_path):
    path = tmp_path / "exports.jsonl"
    path.write_text(json.dumps({
        "schema": 1,
        "episode": {"show": "Show", "feedURL": "https://example.com", "guid": "g", "title": "T", "duration": 20},
        "predictions": [{"start": 1, "end": 9}],
        "annotations": [{"start": 2, "end": 8, "type": "ad", "category": "hostReadSponsor"}],
        "transcript": [{"start": 0, "end": 10, "text": "hello"}],
    }) + "\n")
    exports = read_annotation_exports(path)
    assert exports[0].episode.guid == "g"
    assert exports[0].predictions[0].start == 1
    assert exports[0].transcript[0].index == 0


@pytest.mark.corpus
def test_bad_gold_line_reference_is_loud(tmp_path):
    source = json.loads((ROOT / "data/ground_truth/ads.json").read_text())
    source["episodes"][0]["ads"][0]["startLine"] = 99999
    path = tmp_path / "bad.json"
    path.write_text(json.dumps(source))
    gold = read_gold_ads(path)
    transcript = read_transcript(ROOT / "data/transcripts/indicator.segments.jsonl")
    with pytest.raises(SchemaError):
        verify_gold_line_indices({"indicator": gold["indicator"]}, {"indicator": transcript})
