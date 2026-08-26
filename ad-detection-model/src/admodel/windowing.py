"""Line-preserving token windows shared by training, inference, and export."""

from __future__ import annotations

from dataclasses import dataclass
from typing import Any, Iterable, Sequence

from .schema import TranscriptLine


@dataclass(frozen=True)
class TokenWindow:
    index: int
    line_indices: tuple[int, ...]
    input_ids: tuple[int, ...]
    attention_mask: tuple[int, ...]
    token_line_indices: tuple[int, ...]
    raw_token_count: int
    truncated_lines: tuple[int, ...] = ()

    def line_token_positions(self, line_index: int) -> tuple[int, ...]:
        return tuple(i for i, value in enumerate(self.token_line_indices) if value == line_index)


def _encode_line(tokenizer: Any, text: str, limit: int) -> list[int]:
    encoded = tokenizer.encode("\n" + text, add_special_tokens=False, truncation=False)
    values = [int(value) for value in encoded]
    return values[:limit]


def _specialized_input(tokenizer: Any, token_ids: list[int]) -> tuple[list[int], list[int]]:
    """Add model specials and return (ids, special-mask), tokenizer-agnostic."""
    # Transformers <=4 exposed ``build_inputs_with_special_tokens`` on the
    # Python tokenizer classes.  Transformers 5's TokenizersBackend keeps the
    # post-processor in the Rust tokenizer and removes that method.  The
    # prescribed BERT-family checkpoints use the same single-sequence layout
    # in both APIs, so retain the old path and provide the equivalent fallback.
    build_specials = getattr(tokenizer, "build_inputs_with_special_tokens", None)
    if callable(build_specials):
        ids = list(build_specials(token_ids))
    else:
        cls_id = getattr(tokenizer, "cls_token_id", None)
        sep_id = getattr(tokenizer, "sep_token_id", None)
        bos_id = getattr(tokenizer, "bos_token_id", None)
        eos_id = getattr(tokenizer, "eos_token_id", None)
        if cls_id is not None and sep_id is not None:
            prefix, suffix = [int(cls_id)], [int(sep_id)]
        elif bos_id is not None and eos_id is not None:
            prefix, suffix = [int(bos_id)], [int(eos_id)]
        elif bos_id is not None:
            prefix, suffix = [int(bos_id)], []
        elif eos_id is not None:
            prefix, suffix = [], [int(eos_id)]
        else:
            prefix, suffix = [], []
        ids = prefix + list(token_ids) + suffix
        try:
            expected = int(tokenizer.num_special_tokens_to_add(pair=False))
        except (AttributeError, TypeError, ValueError):
            expected = len(prefix) + len(suffix)
        actual = len(prefix) + len(suffix)
        if actual != expected:
            raise ValueError(
                "Tokenizer uses an unsupported special-token layout: "
                f"expected {expected} added tokens but could infer {actual}"
            )
    try:
        special = list(tokenizer.get_special_tokens_mask(token_ids, already_has_special_tokens=False))
    except (AssertionError, AttributeError, NotImplementedError, TypeError):
        special_ids = set(getattr(tokenizer, "all_special_ids", []))
        special = [1 if value in special_ids else 0 for value in ids]
    if len(special) != len(ids):
        special = [0] * len(ids)
        raw_cursor = 0
        raw_set = set(token_ids)
        for position, value in enumerate(ids):
            if raw_cursor < len(token_ids) and value == token_ids[raw_cursor]:
                raw_cursor += 1
            else:
                special[position] = 1
    return ids, special


def build_windows(
    lines: Sequence[TranscriptLine],
    tokenizer: Any,
    max_tokens: int,
    stride: int | None = None,
) -> list[TokenWindow]:
    """Greedily pack whole lines, snapping 50% overlap to line boundaries.

    Every line is encoded independently with a leading newline. This means the
    mapping remains valid even when a tokenizer does not expose offset mapping.
    A line longer than ``max_tokens - 2`` is truncated and recorded.
    """
    if max_tokens < 3:
        raise ValueError("max_tokens must leave room for specials")
    stride = stride if stride is not None else max_tokens // 2
    if not 0 < stride < max_tokens:
        raise ValueError("stride must be positive and less than max_tokens")

    try:
        special_count = int(tokenizer.num_special_tokens_to_add(pair=False))
    except (AttributeError, TypeError, ValueError):
        # The historical project contract reserves [CLS]/[SEP].
        special_count = 2
    limit = max_tokens - special_count
    if limit < 1:
        raise ValueError("max_tokens must leave room for at least one raw token and specials")
    encoded: list[list[int]] = []
    truncated: list[int] = []
    for line in lines:
        raw = tokenizer.encode("\n" + line.text, add_special_tokens=False, truncation=False)
        if len(raw) > limit:
            truncated.append(line.index)
        encoded.append([int(value) for value in raw[:limit]])

    windows: list[TokenWindow] = []
    start_line = 0
    while start_line < len(lines):
        # Empty token lines are retained in the line range but cannot receive a
        # token probability. They still anchor the temporal span.
        end_line = start_line
        token_count = 0
        while end_line < len(lines):
            line_count = len(encoded[end_line])
            if end_line > start_line and token_count + line_count > limit:
                break
            if end_line == start_line and line_count > limit:
                line_count = limit
            token_count += line_count
            end_line += 1
            if token_count >= limit:
                break

        if end_line == start_line:
            end_line = start_line + 1
        selected = list(range(start_line, end_line))
        raw_ids: list[int] = []
        raw_lines: list[int] = []
        for line_index in selected:
            raw_ids.extend(encoded[line_index])
            raw_lines.extend([lines[line_index].index] * len(encoded[line_index]))
        input_ids, special_mask = _specialized_input(tokenizer, raw_ids)
        if len(input_ids) > max_tokens:
            input_ids = input_ids[:max_tokens]
            special_mask = special_mask[:max_tokens]
        token_line_indices: list[int] = []
        raw_cursor = 0
        for is_special in special_mask:
            if is_special or raw_cursor >= len(raw_lines):
                token_line_indices.append(-1)
            else:
                token_line_indices.append(raw_lines[raw_cursor])
                raw_cursor += 1
        attention = [1] * len(input_ids)
        pad_id = getattr(tokenizer, "pad_token_id", None)
        if pad_id is None:
            pad_id = getattr(tokenizer, "eos_token_id", 0) or 0
        input_ids.extend([int(pad_id)] * (max_tokens - len(input_ids)))
        attention.extend([0] * (max_tokens - len(attention)))
        token_line_indices.extend([-1] * (max_tokens - len(token_line_indices)))
        windows.append(
            TokenWindow(
                index=len(windows),
                line_indices=tuple(lines[line_index].index for line_index in selected),
                input_ids=tuple(input_ids),
                attention_mask=tuple(attention),
                token_line_indices=tuple(token_line_indices),
                raw_token_count=len(raw_ids),
                truncated_lines=tuple(
                    line.index for line in lines[start_line:end_line] if line.index in truncated
                ),
            )
        )
        if end_line >= len(lines):
            break

        # Find the earliest line whose first token is at or beyond the stride
        # from this window's first raw token. Empty lines are skipped unless
        # they are the only way to make forward progress.
        offset = 0
        next_start = end_line - 1
        for candidate in selected:
            if offset >= stride and len(encoded[candidate]) > 0:
                next_start = candidate
                break
            offset += len(encoded[candidate])
        if next_start <= start_line:
            next_start = start_line + 1
        start_line = min(next_start, len(lines) - 1)
    return windows


def lines_from_any(lines: Iterable[TranscriptLine | dict[str, Any]]) -> list[TranscriptLine]:
    result = []
    for position, value in enumerate(lines):
        if isinstance(value, TranscriptLine):
            result.append(value)
        else:
            result.append(
                TranscriptLine(
                    index=int(value.get("index", position)),
                    start=float(value["start"]),
                    end=float(value["end"]),
                    text=str(value.get("text", "")),
                )
            )
    return result
