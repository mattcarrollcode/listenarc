from dataclasses import dataclass

import pytest

from admodel.schema import TranscriptLine
from admodel.v3_dataset import (
    AD,
    CONTENT,
    IGNORE,
    TimelineInterval,
    V3DatasetError,
    V3Window,
    build_timeline,
    build_v3_examples,
    deterministic_row_id,
    deterministic_source_balance,
    duration_weight,
    interpolate_token_times,
    label_span,
    normalize_sponsor_ranges,
    tokenize_transcript_segments,
    validate_partition_integrity,
)


@dataclass
class DummyTokenizer:
    pad_token_id: int = 0
    all_special_ids: tuple[int, ...] = (101, 102, 0)

    def encode(self, text, add_special_tokens=False, truncation=False):
        return [len(token) + 1 for token in text.split()]

    def build_inputs_with_special_tokens(self, ids):
        return [101, *ids, 102]

    def get_special_tokens_mask(self, ids, already_has_special_tokens=False):
        return [1, *([0] * len(ids)), 1]

    def convert_ids_to_tokens(self, ids):
        return [str(value) for value in ids]


def _window(row_id, source, label, partition="train"):
    return V3Window(
        id=row_id,
        slug=row_id.split(":")[0],
        source=source,
        partition=partition,
        input_ids=[101, 10, 102, 0],
        attention_mask=[1, 1, 1, 0],
        labels=[-100, label, -100, -100],
        loss_weights=[0.0, 1.0, 0.0, 0.0],
        token_line_indices=[-1, 0, -1, -1],
        line_indices=[0],
        window_index=0,
        target_start_sec=0.0,
        target_end_sec=1.0,
    )


def test_sponsor_ranges_are_sorted_merged_and_strict():
    assert normalize_sponsor_ranges(
        [{"start": 5, "end": 9}, {"start": 8.5, "end": 12}, [12.5, 13]]
    ) == [{"start": 5.0, "end": 13.0}]
    with pytest.raises(V3DatasetError):
        normalize_sponsor_ranges([{"start": 5, "end": 20}], duration=10)


def test_timeline_preserves_ads_at_ignore_boundaries():
    timeline = build_timeline(60, [{"start": 20, "end": 30}], boundary_ignore_seconds=10)
    assert [(row.start, row.end, row.label) for row in timeline] == [
        (0.0, 10.0, CONTENT),
        (10.0, 20.0, IGNORE),
        (20.0, 30.0, AD),
        (30.0, 40.0, IGNORE),
        (40.0, 60.0, CONTENT),
    ]
    assert label_span(20, 30, timeline) == 1
    assert label_span(10, 20, timeline) == -100
    assert label_span(0, 10, timeline) == 0


def test_overlap_threshold_and_interpolation():
    timeline = [
        TimelineInterval(0, 8, AD),
        TimelineInterval(8, 10, CONTENT),
    ]
    assert label_span(0, 10, timeline, ad_overlap_threshold=0.8) == 1
    assert label_span(0, 10, timeline, ad_overlap_threshold=0.81) == -100
    assert interpolate_token_times(4, 8, 2) == [(4.0, 6.0), (6.0, 8.0)]


def test_segment_token_times_are_deterministic():
    rows = tokenize_transcript_segments(
        [{"index": 7, "start": 2, "end": 6, "text": "one two"}],
        DummyTokenizer(),
    )
    assert [row["line_index"] for row in rows] == [7, 7]
    assert [(row["start"], row["end"]) for row in rows] == [(2.0, 4.0), (4.0, 6.0)]


def test_examples_have_fixed_shape_boundary_mask_and_short_weight():
    tokenizer = DummyTokenizer()
    lines = [
        TranscriptLine(0, 0, 10, "intro"),
        TranscriptLine(1, 10, 20, "sponsor read"),
        TranscriptLine(2, 20, 30, "more sponsor"),
        TranscriptLine(3, 30, 40, "outro"),
    ]
    rows = build_v3_examples(
        [{
            "slug": "podcast-1",
            "source": "podcast",
            "partition": "train",
            "duration": 40,
            "transcript": lines,
            "blocks": [{"start": 10, "end": 30}],
        }],
        tokenizer,
        max_tokens=8,
        stride=4,
        boundary_ignore_seconds=2,
    )
    assert rows
    assert all(len(row.input_ids) == 8 for row in rows)
    assert all(len(row.labels) == 8 for row in rows)
    assert any(row.positive_tokens for row in rows)
    assert all(weight == 0.0 for row in rows for label, weight in zip(row.labels, row.loss_weights) if label == -100)
    # The 20-second block receives the sub-60 emphasis.
    assert any(weight == 2.0 for row in rows for label, weight in zip(row.labels, row.loss_weights) if label == 1)


def test_source_balancing_is_seeded_and_independent_of_input_order():
    rows = [
        _window(f"p-{index}", "podcast", 1 if index < 2 else 0)
        for index in range(4)
    ] + [
        _window(f"y-{index}", "youtube", 0) for index in range(4)
    ]
    first = deterministic_source_balance(rows, target_positive_fraction=0.5, seed=99)
    second = deterministic_source_balance(list(reversed(rows)), target_positive_fraction=0.5, seed=99)
    assert [row.id for row in first] == [row.id for row in second]
    assert sum(row.positive_tokens > 0 for row in first) == 2
    assert all(row.source in {"podcast", "youtube"} for row in first)


def test_partition_integrity_rejects_leakage_and_special_channels():
    row = _window("same:0:a", "podcast", 0, partition="train")
    dev = _window("same:1:b", "podcast", 0, partition="dev")
    dev.slug = row.slug
    with pytest.raises(V3DatasetError, match="multiple partitions"):
        validate_partition_integrity([row, dev])
    coffee = _window("coffee:0:c", "youtube", 0, partition="train")
    coffee.metadata["channel"] = "Coffeezilla"
    with pytest.raises(V3DatasetError, match="Coffeezilla"):
        validate_partition_integrity([coffee])


def test_weight_and_id_contracts():
    assert duration_weight(59.99) == 2.0
    assert duration_weight(60.0) == 1.0
    assert deterministic_row_id("x", 0, [1]) == deterministic_row_id("x", 0, [1])
