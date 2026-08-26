"""Offline contract tests for the V3 corpus boundary."""

from __future__ import annotations

import json
from pathlib import Path

import pytest

from admodel.v3_corpus import (
    ImmutableCacheError,
    ImmutableRawCache,
    ReferenceRead,
    SponsorInterval,
    SponsorReadRef,
    TimelineInterval,
    V3Error,
    VideoCandidate,
    build_episode_artifacts,
    build_reference_index,
    build_timeline,
    canonical_json_bytes,
    check_candidate_collisions,
    collision_checks,
    deduplicate_sponsor_reads,
    fetch_candidates,
    freeze_json_manifest,
    load_candidates,
    load_config,
    names_collide,
    normalize_similarity_text,
    normalize_sponsor_ranges,
    normalize_transcript_segments,
    parse_caption_timestamp,
    parse_transcript_payload,
    preflight_candidate,
    reference_test_names,
    select_english_caption_track,
    sponsor_similarity,
    validate_candidates,
    validate_dataset,
    validate_timeline,
    write_accepted_manifest,
    write_dataset_report,
    write_preflight_report,
)


ROOT = Path(__file__).resolve().parents[1]


def candidate(
    video_id: str = "abcDEF12345",
    *,
    channel: str = "Acme Channel",
    partition: str = "train",
    expected: bool = True,
    diagnosis: str = "error analysis: short programmatic spots",
) -> VideoCandidate:
    return VideoCandidate(
        youtube_id=video_id,
        channel=channel,
        partition=partition,
        expected_sponsorblock=expected,
        diagnosis=diagnosis,
    )


def transcript_payload() -> list[dict[str, object]]:
    return [
        {"start": 0.0, "duration": 5.0, "text": "ordinary content"},
        {"start": 5.0, "duration": 10.0, "text": "visit Acme for an excellent offer today"},
        {"start": 15.0, "duration": 5.0, "text": "back to the episode"},
    ]


def sponsor_payload() -> list[dict[str, object]]:
    return [{"segment": [5.0, 15.0], "category": "sponsor", "actionType": "skip", "UUID": "s1"}]


def test_config_and_seed_manifest_exclude_waveform_and_have_diagnoses():
    config = load_config(ROOT / "configs/v3-corpus.yaml")
    rows = load_candidates(ROOT / config["manifest"])
    assert rows
    assert not any("waveform" in row.channel.casefold() for row in rows)
    assert validate_candidates(rows) == []
    assert all(row.diagnosis for row in rows)


def test_canonical_hash_is_order_independent():
    assert canonical_json_bytes({"b": 2, "a": 1}) == canonical_json_bytes({"a": 1, "b": 2})


def test_raw_cache_is_immutable_and_force_appends_refresh(tmp_path):
    cache = ImmutableRawCache(tmp_path / "raw")
    first = cache.put("captions", "abcDEF12345", b"first", source="fixture", retrieved_at="t1")
    assert Path(first.path).name == "abcDEF12345.json"
    assert cache.read("captions", "abcDEF12345")[0] == b"first"
    with pytest.raises(ImmutableCacheError):
        cache.put("captions", "abcDEF12345", b"changed", source="fixture", force=False)
    refreshed = cache.put("captions", "abcDEF12345", b"changed", source="fixture", retrieved_at="t2", force=True)
    assert Path(refreshed.path).name.endswith(".json")
    assert Path(refreshed.path).name != "abcDEF12345.json"
    assert Path(first.path).read_bytes() == b"first"
    body, active = cache.read("captions", "abcDEF12345")
    assert body == b"changed"
    assert active.sha256 == refreshed.sha256
    old_body, old = cache.read("captions", "abcDEF12345", first.sha256)
    assert old_body == b"first"
    assert old.sha256 == first.sha256


def test_sponsor_normalization_filters_invalid_sorts_and_merges():
    ranges, actions = normalize_sponsor_ranges([
        {"segment": [10, 15], "category": "sponsor", "actionType": "skip", "UUID": "b"},
        {"segment": [4, 9], "category": "sponsor", "actionType": "skip", "UUID": "a"},
        {"segment": [15.5, 16], "category": "sponsor", "actionType": "skip"},
        {"segment": [30, 20], "category": "sponsor", "actionType": "skip"},
        {"segment": [40, 50], "category": "selfpromo", "actionType": "skip"},
    ])
    assert [(item.start, item.end) for item in ranges] == [(4.0, 16.0)]
    assert ranges[0].source_ids == ("a", "b")
    assert any(item["action"] == "dropped_invalid" for item in actions)
    assert any(item["action"] == "ignored_non_sponsor_skip" for item in actions)


def test_caption_timestamp_and_json3_and_vtt_parsing():
    assert parse_caption_timestamp("01:02:03.250") == pytest.approx(3723.25)
    with pytest.raises(V3Error):
        parse_caption_timestamp("00:61.000")
    json3 = {
        "events": [
            {"tStartMs": 0, "dDurationMs": 1000, "segs": [{"utf8": "hello "}, {"utf8": "world"}]},
            {"tStartMs": 1000, "dDurationMs": 1000, "segs": [{"utf8": " \\n"}]},
        ]
    }
    parsed = parse_transcript_payload(json3)
    assert parsed[0].text == "hello world"
    assert parsed[0].end == pytest.approx(1.0)
    vtt = "WEBVTT\n\n00:00:01.000 --> 00:00:02.500\nHello <b>there</b>\n"
    parsed_vtt = parse_transcript_payload(vtt)
    assert parsed_vtt[0].start == pytest.approx(1.0)
    assert parsed_vtt[0].duration == pytest.approx(1.5)


def test_caption_track_selection_is_manual_english_first():
    metadata = {
        "subtitles": {
            "fr": [{"url": "fr", "ext": "vtt"}],
            "en-US": [{"url": "auto-en-manual", "ext": "vtt"}],
            "en": [{"url": "manual-en", "ext": "json3"}],
        },
        "automatic_captions": {
            "en": [{"url": "auto-en", "ext": "json3"}],
        },
    }
    selected = select_english_caption_track(metadata)
    assert selected["url"] == "manual-en"
    assert selected["generated"] is False
    assert select_english_caption_track({"automatic_captions": {"en": [{"url": "auto", "ext": "vtt"}]}})["generated"] is True
    with pytest.raises(V3Error):
        select_english_caption_track({"subtitles": {"de": [{"url": "de"}]}})


def test_transcript_normalization_preserves_timing_and_removes_only_allowed_noise():
    values = parse_transcript_payload([{"start": 0, "duration": 1, "text": "  He\u200b said “yes”  "}])
    normalized = normalize_transcript_segments(values)
    assert normalized[0].text == 'He said "yes"'
    assert normalized[0].start == 0
    assert normalized[0].end == 1
    with pytest.raises(V3Error, match="not ordered"):
        parse_transcript_payload([
            {"start": 2, "duration": 1, "text": "a"},
            {"start": 0, "duration": 1, "text": "b"},
        ])


def test_similarity_normalization_and_short_text_exact_match():
    assert "<url>" in normalize_similarity_text("Try https://example.com now")
    assert "<num>" in normalize_similarity_text("Save 20 dollars")
    assert sponsor_similarity("Try ACME today", "Try ACME today") == 1.0
    # Exact short scripts still count as duplicates; unrelated short scripts
    # have no five-word shingles and therefore cannot match by accident.
    assert sponsor_similarity("one two", "one two") == 1.0
    assert sponsor_similarity("one two", "three four") == 0.0


def test_timeline_uses_ad_priority_over_ignore_and_covers_transcript():
    segments = normalize_transcript_segments(parse_transcript_payload(transcript_payload()))
    timeline = build_timeline(segments, [SponsorInterval(5, 15)], ignore_seconds=2)
    assert timeline == [
        TimelineInterval(0.0, 3.0, "CONTENT"),
        TimelineInterval(3.0, 5.0, "IGNORE"),
        TimelineInterval(5.0, 15.0, "AD"),
        TimelineInterval(15.0, 17.0, "IGNORE"),
        TimelineInterval(17.0, 20.0, "CONTENT"),
    ]
    validate_timeline(timeline, coverage_start=0, coverage_end=20)
    with pytest.raises(V3Error):
        validate_timeline([TimelineInterval(0, 2, "CONTENT"), TimelineInterval(1, 3, "AD")])


def test_timeline_roots_caption_coverage_at_episode_zero():
    segments = normalize_transcript_segments(parse_transcript_payload([
        {"start": 2.0, "duration": 3.0, "text": "content"},
        {"start": 5.0, "duration": 3.0, "text": "sponsor"},
    ]))
    timeline = build_timeline(segments, [SponsorInterval(5, 8)], ignore_seconds=0)
    assert timeline[0].start == 0
    assert timeline[-1].end == 8


def test_preflight_accepts_normal_and_hard_negative_and_rejects_waveform():
    normal = preflight_candidate(candidate(), transcript_payload=transcript_payload(), sponsor_payload=sponsor_payload())
    assert normal.accepted
    negative = preflight_candidate(
        candidate("abcDEF12346", channel="Coffeezilla", partition="hard_negative", expected=False),
        transcript_payload=transcript_payload(), sponsor_payload=[],
    )
    assert negative.accepted
    unexpected = preflight_candidate(
        candidate("abcDEF12347", channel="Coffeezilla", partition="hard_negative", expected=False),
        transcript_payload=transcript_payload(), sponsor_payload=sponsor_payload(),
    )
    assert not unexpected.accepted
    assert "unexpected_sponsor_segment" in unexpected.rejection_reasons
    waveform = preflight_candidate(
        candidate("abcDEF12348", channel="Waveform"), transcript_payload=transcript_payload(), sponsor_payload=sponsor_payload()
    )
    assert not waveform.accepted
    assert waveform.rejection_reason == "waveform_excluded"


def test_preflight_rejects_missing_or_outside_sources():
    missing = preflight_candidate(candidate(), transcript_payload=None, sponsor_payload=None)
    assert not missing.accepted
    assert {"transcript_unavailable", "sponsorblock_unavailable"} <= set(missing.rejection_reasons)
    outside = preflight_candidate(
        candidate(), transcript_payload=transcript_payload(), sponsor_payload=[
            {"segment": [5, 100], "category": "sponsor", "actionType": "skip"}
        ], coverage_tolerance=1,
    )
    assert "sponsor_outside_transcript_coverage" in outside.rejection_reasons
    malformed_negative = preflight_candidate(
        candidate("abcDEF12349", channel="Coffeezilla", partition="hard_negative", expected=False),
        transcript_payload=transcript_payload(),
        sponsor_payload=[{"segment": [4, 2], "category": "sponsor", "actionType": "skip"}],
    )
    assert "malformed_sponsor_segment" in malformed_negative.rejection_reasons
    unknown_language = preflight_candidate(
        candidate("abcDEF12350"), transcript_payload=transcript_payload(), sponsor_payload=sponsor_payload(), transcript_language=None
    )
    assert "transcript_language_unknown" in unknown_language.rejection_reasons


def test_collision_checks_cover_every_name_and_test_name_is_fatal():
    candidate_value = candidate(channel="The Daily")
    checks = collision_checks(
        candidate_value,
        normalize_transcript_segments(parse_transcript_payload(transcript_payload())),
        [SponsorInterval(5, 15)],
        ["The Daily", "Other Show"],
        [],
        test_reference_names=["The Daily"],
    )
    assert len(checks) == 2
    assert "test_name_collision" in check_candidate_collisions(candidate_value, checks)
    assert names_collide("The Daily Podcast", "The Daily")
    assert not names_collide("Daily News", "The Daily")


def test_collision_sponsor_similarity_is_fatal_only_for_test():
    segments = normalize_transcript_segments(parse_transcript_payload(transcript_payload()))
    refs = [
        ReferenceRead("Test Show", "test-slug", "test", 5, 15, "visit Acme for an excellent offer today"),
        ReferenceRead("Dev Show", "dev-slug", "dev", 5, 15, "visit Acme for an excellent offer today"),
    ]
    checks = collision_checks(candidate(), segments, [SponsorInterval(5, 15)], ["Test Show", "Dev Show"], refs, test_reference_names=[])
    assert any(check.reference_slug == "test-slug" and check.fatal for check in checks)
    assert any(check.reference_slug == "dev-slug" and not check.fatal for check in checks)
    result = preflight_candidate(
        candidate(), transcript_payload=transcript_payload(), sponsor_payload=sponsor_payload(),
        reference_names=["Test Show", "Dev Show"], reference_reads=refs,
    )
    assert not result.accepted
    assert "test_sponsor_near_duplicate" in result.rejection_reasons


def test_reference_index_reads_v2_dev_and_test_names(tmp_path):
    transcript = tmp_path / "episode.json"
    transcript.write_text(json.dumps({"segments": transcript_payload()}), encoding="utf-8")
    episodes = tmp_path / "episodes.json"
    episodes.write_text(json.dumps([
        {"slug": "test", "show": "Test Show", "transcript": str(transcript)},
        {"slug": "dev", "show": "Dev Show", "transcript": str(transcript)},
    ]), encoding="utf-8")
    labels = tmp_path / "labels.json"
    labels.write_text(json.dumps([
        {"slug": "test", "blocks": [{"startSec": 5, "endSec": 15}]},
        {"slug": "dev", "blocks": [{"startSec": 5, "endSec": 15}]},
    ]), encoding="utf-8")
    splits = tmp_path / "splits.json"
    splits.write_text(json.dumps({"test": ["test"], "dev": ["Dev Show"]}), encoding="utf-8")
    names, reads = build_reference_index(tmp_path, splits_path=splits, episodes_path=episodes, labels_path=labels)
    assert names == ["Dev Show", "Test Show"]
    assert {read.split for read in reads} == {"dev", "test"}
    assert reference_test_names(tmp_path, splits_path=splits, episodes_path=episodes) == ["Test Show"]


def test_dedup_keeps_three_distinct_videos_and_marks_drop():
    text = "This message is brought to you by Acme where you can save money today"
    reads = [
        SponsorReadRef(f"abcDEF1234{i}", "Acme Channel", "train", float(i), float(i + 10), text)
        for i in range(1, 5)
    ]
    result = deduplicate_sponsor_reads(reads)
    assert len(result.kept) == 3
    assert len(result.dropped) == 1
    assert result.dropped[0].youtube_id == "abcDEF12344"
    assert any(item["decision"] == "DROP_DUPLICATE" for item in result.comparisons)


def test_freeze_manifest_refuses_drift(tmp_path):
    source = tmp_path / "source.json"
    destination = tmp_path / "frozen.json"
    source.write_text(json.dumps({"rows": [{"id": index} for index in range(100)]}), encoding="utf-8")
    freeze_json_manifest(source, destination)
    first = destination.read_bytes()
    freeze_json_manifest(source, destination)
    assert destination.read_bytes() == first
    source.write_text(json.dumps({"rows": [{"id": index} for index in range(101)]}), encoding="utf-8")
    with pytest.raises(V3Error, match="changed"):
        freeze_json_manifest(source, destination)


class FakeProvider:
    def __init__(self):
        self.calls: list[tuple[str, str]] = []

    def metadata(self, youtube_id):
        self.calls.append(("metadata", youtube_id))
        return {"id": youtube_id, "subtitles": {"en": [{"url": "fixture", "ext": "json3"}]}}

    def sponsorblock(self, youtube_id):
        self.calls.append(("sponsorblock", youtube_id))
        return json.dumps(sponsor_payload()).encode()

    def captions(self, youtube_id, metadata):
        self.calls.append(("captions", youtube_id))
        return {"language_code": "en", "generated": False, "ext": "json3", "url": "fixture"}, json.dumps(transcript_payload()).encode()


def test_fetch_candidates_uses_cache_and_force_without_media(tmp_path):
    provider = FakeProvider()
    cache = ImmutableRawCache(tmp_path / "raw")
    rows = [candidate()]
    first = fetch_candidates(rows, cache=cache, provider=provider)
    assert first[0].accepted
    assert len(provider.calls) == 3
    second = fetch_candidates(rows, cache=cache, provider=provider)
    assert second[0].accepted
    assert len(provider.calls) == 3
    # A forced refresh changes raw response paths only; old bytes remain.
    third = fetch_candidates(rows, cache=cache, provider=provider, force=True)
    assert third[0].accepted
    assert len(provider.calls) == 6
    assert len(list((tmp_path / "raw" / "captions").glob("*.json"))) >= 2


def test_cached_caption_without_track_metadata_is_not_called_english(tmp_path):
    provider = FakeProvider()
    cache = ImmutableRawCache(tmp_path / "raw")
    # Simulate an incomplete hand-copied cache; language provenance is
    # required, so this must not silently become a manual English caption.
    cache.put_json("metadata", "abcDEF12345", {"id": "abcDEF12345"}, source="fixture")
    cache.put("sponsorblock", "abcDEF12345", json.dumps(sponsor_payload()).encode(), source="fixture")
    cache.put("captions", "abcDEF12345", json.dumps(transcript_payload()).encode(), source="fixture")
    result = fetch_candidates([candidate()], cache=cache, provider=provider)[0]
    assert not result.accepted
    assert "transcript_language_unknown" in result.rejection_reasons
    assert provider.calls == []


def test_fetch_candidates_runs_collision_checks_when_references_are_supplied(tmp_path):
    provider = FakeProvider()
    cache = ImmutableRawCache(tmp_path / "raw")
    refs = [ReferenceRead("Frozen Test", "frozen", "test", 5, 15, "visit Acme for an excellent offer today")]
    results = fetch_candidates(
        [candidate()],
        cache=cache,
        provider=provider,
        reference_names=["Frozen Test"],
        reference_reads=refs,
    )
    assert not results[0].accepted
    assert "test_sponsor_near_duplicate" in results[0].rejection_reasons


def test_build_artifacts_and_manifests_are_wired_from_pinned_cache(tmp_path):
    provider = FakeProvider()
    cache = ImmutableRawCache(tmp_path / "raw")
    rows = fetch_candidates([candidate()], cache=cache, provider=provider)
    config = {
        "raw_dir": "raw",
        "normalized_dir": "normalized",
        "processed_dir": "processed",
        "ignore_boundary_seconds": 2,
        "min_accepted_videos": 0,
    }
    built = build_episode_artifacts(rows, cache=cache, root=tmp_path, config=config)
    assert built[0].accepted
    assert (tmp_path / "normalized/episodes/abcDEF12345.json").exists()
    assert (tmp_path / "processed/timelines/abcDEF12345.json").exists()
    accepted_path = write_accepted_manifest(built, tmp_path / "accepted.json")
    assert json.loads(accepted_path.read_text())["rows"][0]["label_origin"] == "sponsorblock"
    summary = validate_dataset(built, root=tmp_path, config=config)
    assert summary["valid"]
    report = write_dataset_report(built, tmp_path / "report.md")
    assert "Accepted: **1**" in report.read_text()
    json_path, csv_path = write_preflight_report(built, tmp_path / "preflight")
    assert json_path.exists() and csv_path.exists()


def test_discover_cli_accepts_options_after_subcommand(tmp_path, capsys):
    manifest = tmp_path / "candidates.yaml"
    manifest.write_text(
        "videos:\n"
        "  - youtube_id: abcDEF12345\n"
        "    channel: Fixture\n"
        "    partition: train\n"
        "    diagnosis: offline fixture\n",
        encoding="utf-8",
    )
    config = tmp_path / "config.yaml"
    config.write_text(f"manifest: {manifest}\n", encoding="utf-8")
    from admodel.v3_corpus import command_main

    assert command_main(["discover", "--project-root", str(tmp_path), "--config", str(config)]) == 0
    output = Path(capsys.readouterr().out.strip())
    assert output.exists()
    assert json.loads(output.read_text())["rows"][0]["youtube_id"] == "abcDEF12345"
