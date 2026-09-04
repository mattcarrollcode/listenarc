from __future__ import annotations

import json
from pathlib import Path

import pytest

from admodel.v4_corpus import V4CorpusError, curated_urls, prepare


def test_curated_urls_records_duplicate_without_weighting_it_twice(tmp_path: Path) -> None:
    source = tmp_path / "videos"
    source.write_text(
        "https://www.youtube.com/watch?v=abcdefghijk\n"
        "https://www.youtube.com/watch?v=12345678901\n"
        "https://www.youtube.com/watch?v=abcdefghijk\n",
        encoding="utf-8",
    )
    ids, duplicates = curated_urls(source)
    assert ids == ["abcdefghijk", "12345678901"]
    assert duplicates == ["abcdefghijk"]


def test_prepare_writes_only_v4_train_candidates_and_empty_v4_references(tmp_path: Path) -> None:
    source = tmp_path / "videos"
    source.write_text("https://www.youtube.com/watch?v=abcdefghijk\n", encoding="utf-8")
    result = prepare(tmp_path, source)
    manifest = json.loads((tmp_path / "data/manifests/v4-candidates.json").read_text())
    assert result["uniqueVideos"] == 1
    assert manifest["videos"][0]["partition"] == "train"
    assert manifest["videos"][0]["expected_sponsorblock"] is True
    assert json.loads((tmp_path / "data/manifests/v4-empty-episodes.json").read_text()) == []


def test_curated_urls_rejects_non_watch_urls(tmp_path: Path) -> None:
    source = tmp_path / "videos"
    source.write_text("https://youtu.be/abcdefghijk\n", encoding="utf-8")
    with pytest.raises(V4CorpusError, match="invalid YouTube watch URL"):
        curated_urls(source)


def test_prepare_resolves_source_list_relative_to_project_root(tmp_path: Path) -> None:
    source = tmp_path / "data/source-lists/videos.txt"
    source.parent.mkdir(parents=True)
    source.write_text("https://www.youtube.com/watch?v=abcdefghijk\n", encoding="utf-8")
    result = prepare(tmp_path, "data/source-lists/videos.txt")
    assert result["uniqueVideos"] == 1


def test_missing_source_list_has_actionable_diagnostic(tmp_path: Path) -> None:
    with pytest.raises(V4CorpusError, match="source list is missing"):
        prepare(tmp_path, "data/source-lists/missing.txt")
