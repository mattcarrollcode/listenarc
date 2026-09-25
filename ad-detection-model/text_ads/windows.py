"""Tokenizer-aligned word supervision in overlapping ModernBERT windows."""

from bisect import bisect_right
from dataclasses import dataclass

import numpy as np

from .data import Episode


IGNORE = -100


@dataclass(frozen=True)
class Window:
    episode_id: str
    index: int
    token_start: int
    token_end: int
    input_ids: tuple[int, ...]
    attention_mask: tuple[int, ...]
    global_word_ids: tuple[str | None, ...]
    first_subword: tuple[bool, ...]
    supervised_center: tuple[bool, ...]
    ad_labels: tuple[int, ...]
    ad_start_labels: tuple[int, ...]
    ad_end_labels: tuple[int, ...]
    word_indices: tuple[int, ...] = ()

    def model_inputs(self) -> dict[str, list[int]]:
        return {"input_ids": list(self.input_ids), "attention_mask": list(self.attention_mask),
                "ad_labels": list(self.ad_labels),
                "ad_start_labels": list(self.ad_start_labels),
                "ad_end_labels": list(self.ad_end_labels)}


def _token_word_index(episode: Episode, offsets: list[tuple[int, int]]) -> list[int | None]:
    starts = [word.char_start for word in episode.words]
    mapping = []
    for left, right in offsets:
        if not 0 <= left <= right <= len(episode.text):
            raise ValueError("invalid tokenizer character offset")
        if left == right:
            mapping.append(None)
            continue
        # Whitespace may be included in a token offset. Assign by character
        # overlap with the actual raw word rather than by offset start.
        candidate = bisect_right(starts, left) - 1
        best, best_overlap = None, 0
        for i in (candidate, candidate + 1):
            if 0 <= i < len(episode.words):
                word = episode.words[i]
                overlap = max(0, min(right, word.char_end) - max(left, word.char_start))
                if overlap > best_overlap:
                    best, best_overlap = i, overlap
        mapping.append(best)
    return mapping


def _starts(total: int, capacity: int, overlap: int) -> list[int]:
    if total <= capacity:
        return [0]
    step = capacity - overlap
    starts = list(range(0, total - capacity + 1, step))
    tail = total - capacity
    if starts[-1] != tail:
        starts.append(tail)
    return starts


def make_windows(episode: Episode, tokenizer, *, max_length: int = 2048,
                 overlap: int = 512, pad: bool = True) -> list[Window]:
    """Return static-shape windows and first-subword labels for one episode.

    Requires a fast tokenizer with character offsets. Unicode offsets are
    Python code-point indices (Swift Unicode scalar indices); neither UTF-8
    bytes nor UTF-16 code units are used. ``episode.text`` already contains
    one inserted separator between each raw ASR word string.
    """
    if not getattr(tokenizer, "is_fast", False):
        raise ValueError("a fast tokenizer with character offsets is required")
    special_count = tokenizer.num_special_tokens_to_add(pair=False)
    capacity = max_length - special_count
    if capacity < 1 or overlap < 0 or overlap >= capacity:
        raise ValueError("invalid length/overlap")
    encoded = tokenizer(episode.text, add_special_tokens=False, return_offsets_mapping=True,
                        truncation=False, verbose=False)
    ids = list(encoded["input_ids"])
    offsets = list(encoded["offset_mapping"])
    if not ids or len(ids) != len(offsets):
        raise ValueError("empty or malformed tokenizer output")
    indices = _token_word_index(episode, offsets)
    first_token = {}
    for position, index in enumerate(indices):
        if index is not None and index not in first_token:
            first_token[index] = position
    if set(first_token) != set(range(len(episode.words))):
        missing = sorted(set(range(len(episode.words))) - set(first_token))
        raise ValueError(f"tokenizer did not cover all words: {missing[:5]}")
    spans = [(start, min(start + capacity, len(ids))) for start in _starts(len(ids), capacity, overlap)]
    owner = {}
    for index, position in first_token.items():
        candidates = [(min(position - start, end - 1 - position), -window_index, window_index)
                      for window_index, (start, end) in enumerate(spans) if start <= position < end]
        if not candidates:
            raise ValueError("window coverage gap")
        owner[index] = max(candidates)[2]
    output = []
    sentinel = -999999999
    probe = tokenizer.build_inputs_with_special_tokens([sentinel])
    if probe.count(sentinel) != 1:
        raise ValueError("tokenizer special-token layout is not single-sequence")
    prefix = probe.index(sentinel)
    suffix = len(probe) - prefix - 1
    if prefix + suffix == special_count:
        prefix_ids = probe[:prefix]
        suffix_ids = probe[-suffix:] if suffix else []
    else:
        # Some PreTrainedTokenizerFast instances implement special insertion
        # only in their Rust postprocessor, while build_inputs_with_special_tokens
        # returns its input unchanged. Discover the exact one-sequence template.
        sample = "tokenizer probe"
        plain = tokenizer(sample, add_special_tokens=False)["input_ids"]
        decorated = tokenizer(sample, add_special_tokens=True)["input_ids"]
        matches = [i for i in range(len(decorated) - len(plain) + 1)
                   if decorated[i:i + len(plain)] == plain]
        if len(matches) != 1 or len(decorated) - len(plain) != special_count:
            raise ValueError("cannot establish tokenizer special-token template")
        prefix_ids = decorated[:matches[0]]
        suffix_ids = decorated[matches[0] + len(plain):]
        prefix, suffix = len(prefix_ids), len(suffix_ids)
    for window_index, (start, end) in enumerate(spans):
        body = ids[start:end]
        input_ids = prefix_ids + body + suffix_ids
        if input_ids[prefix:prefix + len(body)] != body:
            raise ValueError("special token builder changed source-token order")
        special_mask = [1] * prefix + [0] * len(body) + [1] * suffix
        word_ids = []
        word_indices = []
        first = []
        center = []
        ad_labels, starts, ends = [], [], []
        cursor = start
        for is_special in special_mask:
            if is_special:
                word_ids.append(None)
                word_indices.append(-1)
                first.append(False)
                center.append(False)
                ad_labels.append(IGNORE)
                starts.append(IGNORE)
                ends.append(IGNORE)
                continue
            index = indices[cursor]
            word = episode.words[index] if index is not None else None
            is_first = index is not None and cursor == first_token[index]
            supervised = is_first and owner[index] == window_index
            word_ids.append(word.id if word else None)
            word_indices.append(index if index is not None else -1)
            first.append(is_first)
            center.append(supervised)
            ad_labels.append(word.ad if supervised else IGNORE)
            starts.append(word.ad_start if supervised else IGNORE)
            ends.append(word.ad_end if supervised else IGNORE)
            cursor += 1
        mask = [1] * len(input_ids)
        if pad:
            if tokenizer.pad_token_id is None:
                raise ValueError("tokenizer has no pad token")
            amount = max_length - len(input_ids)
            if amount < 0:
                raise ValueError("window exceeds max_length")
            input_ids += [tokenizer.pad_token_id] * amount
            mask += [0] * amount
            word_ids += [None] * amount
            word_indices += [-1] * amount
            first += [False] * amount
            center += [False] * amount
            ad_labels += [IGNORE] * amount
            starts += [IGNORE] * amount
            ends += [IGNORE] * amount
        output.append(Window(episode.episode_id, window_index, start, end,
                             tuple(input_ids), tuple(mask), tuple(word_ids), tuple(first),
                             tuple(center), tuple(ad_labels), tuple(starts), tuple(ends),
                             tuple(word_indices)))
    supervised_ids = [word_id for window in output for word_id, supervised in
                      zip(window.global_word_ids, window.supervised_center) if supervised]
    if len(supervised_ids) != len(episode.words) or set(supervised_ids) != {w.id for w in episode.words}:
        raise ValueError("word loss coverage is not exactly once")
    return output


def overlap_weights(windows: list[Window]) -> dict[str, list[tuple[int, int, float]]]:
    """Inference map: every visible first subword, weighted by context depth."""
    by_word = {}
    for window in windows:
        active = sum(window.attention_mask)
        positions = [i for i, first in enumerate(window.first_subword) if first]
        for index in positions:
            word_id = window.global_word_ids[index]
            depth = max(1, min(index + 1, active - index))
            by_word.setdefault(word_id, []).append((window.index, index, float(depth)))
    for word_id, choices in by_word.items():
        total = sum(weight for _, _, weight in choices)
        by_word[word_id] = [(window, token, weight / total) for window, token, weight in choices]
    return by_word


@dataclass(frozen=True)
class PackedWindows:
    """Array form of one episode's padded windows, for batching and caching."""

    episode_id: str
    input_ids: np.ndarray      # [W, T] int32
    attention_mask: np.ndarray  # [W, T] int8
    word_index: np.ndarray     # [W, T] int32, -1 for special/pad/unaligned tokens
    first_subword: np.ndarray  # [W, T] bool
    supervised: np.ndarray     # [W, T] bool, first-subword owner (loss mask)
    labels: np.ndarray         # [W, T, 3] int8 ad/start/end, IGNORE elsewhere

    def __len__(self) -> int:
        return int(self.input_ids.shape[0])

    def arrays(self) -> dict[str, np.ndarray]:
        return {"input_ids": self.input_ids, "attention_mask": self.attention_mask,
                "word_index": self.word_index, "first_subword": self.first_subword,
                "supervised": self.supervised, "labels": self.labels}


def pack_windows(episode_id: str, windows: list[Window]) -> PackedWindows:
    """Stack make_windows output (padded, index order) into arrays."""
    if not windows or any(len(w.input_ids) != len(windows[0].input_ids) for w in windows):
        raise ValueError("packing requires padded windows of equal length")
    if [w.index for w in windows] != list(range(len(windows))):
        raise ValueError("windows must be packed in index order")
    return PackedWindows(
        episode_id,
        np.asarray([w.input_ids for w in windows], dtype=np.int32),
        np.asarray([w.attention_mask for w in windows], dtype=np.int8),
        np.asarray([w.word_indices for w in windows], dtype=np.int32),
        np.asarray([w.first_subword for w in windows], dtype=bool),
        np.asarray([w.supervised_center for w in windows], dtype=bool),
        np.asarray([list(zip(w.ad_labels, w.ad_start_labels, w.ad_end_labels))
                    for w in windows], dtype=np.int8))


def fuse_word_logits(packed: PackedWindows, logits: np.ndarray, word_count: int) -> np.ndarray:
    """``[W, T, 3]`` window logits -> ``[N, 3]`` word logits.

    Same rule as ``overlap_weights``: each word's FIRST subword in every window,
    weighted by its distance from that window's active edges.
    """
    sums = np.zeros((word_count, 3), dtype=np.float64)
    weights = np.zeros(word_count, dtype=np.float64)
    for window in range(len(packed)):
        active = int(packed.attention_mask[window].sum())
        positions = np.flatnonzero(packed.first_subword[window])
        words = packed.word_index[window, positions]
        depth = np.maximum(1, np.minimum(positions + 1, active - positions)).astype(np.float64)
        np.add.at(weights, words, depth)
        np.add.at(sums, words, logits[window, positions].astype(np.float64) * depth[:, None])
    if (weights <= 0).any():
        raise ValueError("word without a first-subword prediction")
    return sums / weights[:, None]
