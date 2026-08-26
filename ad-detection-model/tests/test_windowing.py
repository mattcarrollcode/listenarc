from dataclasses import dataclass

from admodel.infer import decode_line_probabilities, line_probabilities_from_windows
from admodel.schema import TranscriptLine
from admodel.windowing import build_windows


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


@dataclass
class Transformers5Tokenizer:
    """Minimal current-Transformers tokenizer surface."""

    pad_token_id: int = 0
    cls_token_id: int = 101
    sep_token_id: int = 102
    all_special_ids: tuple[int, ...] = (101, 102, 0)

    def encode(self, text, add_special_tokens=False, truncation=False):
        return [len(token) + 1 for token in text.split()]

    def num_special_tokens_to_add(self, pair=False):
        return 2

    def get_special_tokens_mask(self, ids, already_has_special_tokens=False):
        raise NotImplementedError


def lines(count=8):
    return [TranscriptLine(i, i * 2, (i + 1) * 2, f"line {i}") for i in range(count)]


def test_windows_are_fixed_shape_and_line_mapped():
    windows = build_windows(lines(), DummyTokenizer(), max_tokens=8, stride=4)
    assert windows
    assert all(len(window.input_ids) == 8 for window in windows)
    assert all(len(window.input_ids) == len(window.token_line_indices) for window in windows)
    assert all(-1 <= value < len(lines()) for window in windows for value in window.token_line_indices)
    assert windows[0].line_indices[0] == 0
    assert windows[-1].line_indices[-1] == len(lines()) - 1


def test_windows_support_transformers_five_tokenizer_surface():
    windows = build_windows(lines(3), Transformers5Tokenizer(), max_tokens=8, stride=4)
    assert windows
    assert windows[0].input_ids[0] == 101
    assert windows[0].input_ids[windows[0].raw_token_count + 1] == 102
    assert 101 not in windows[0].token_line_indices
    assert 102 not in windows[0].token_line_indices


def test_line_probabilities_average_window_occurrences():
    windows = build_windows(lines(3), DummyTokenizer(), max_tokens=12, stride=6)
    values = line_probabilities_from_windows(windows, [[0.2] * 12 for _ in windows])
    assert values[0] == 0.2


def test_windows_preserve_explicit_transcript_line_indices():
    transcript = [
        TranscriptLine(10, 0, 2, "first"),
        TranscriptLine(20, 2, 4, "second"),
        TranscriptLine(30, 4, 6, "third"),
    ]
    windows = build_windows(transcript, DummyTokenizer(), max_tokens=12, stride=6)
    assert windows[0].line_indices == (10, 20, 30)
    assert 10 in windows[0].token_line_indices
    values = line_probabilities_from_windows(windows, [[0.7] * 12 for _ in windows])
    assert set(values) == {10, 20, 30}


def test_decode_merges_three_non_ad_lines_and_drops_short():
    transcript = [TranscriptLine(i, i * 3, (i + 1) * 3, str(i)) for i in range(8)]
    blocks = decode_line_probabilities(transcript, {0: 0.9, 1: 0.9, 5: 0.9}, threshold=0.5, merge_gap=3, min_sec=8)
    assert [(block.start_line, block.end_line) for block in blocks] == [(0, 5)]
