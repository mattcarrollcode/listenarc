"""Deterministic ASR-oriented training augmentations."""

from __future__ import annotations

import json
import random
import re
from pathlib import Path
from typing import Iterable, Mapping, Sequence

from .schema import AdBlock, TranscriptLine, Word

FREQUENT_WORDS = (
    "the", "and", "to", "of", "a", "in", "that", "for", "is", "on", "with", "as",
    "this", "it", "you", "we", "from", "at", "be", "or", "an", "are", "your",
)


def _case_preserving_replace(text: str, source: str, replacement: str) -> str:
    pattern = re.compile(r"(?<!\w)" + re.escape(source) + r"(?!\w)", re.IGNORECASE)
    return pattern.sub(replacement, text)


def phonetic_corrupt(name: str, rng: random.Random) -> str:
    """Generate a plausible ASR corruption without external phonetic data."""
    parts = name.split()
    if not parts:
        return name
    choice = rng.randrange(4)
    if choice == 0 and len(parts) > 1:
        parts.pop(rng.randrange(len(parts)))
    elif choice == 1:
        part = parts[rng.randrange(len(parts))]
        if len(part) > 3:
            pivot = max(1, len(part) // 2)
            parts[rng.randrange(len(parts))] = part[:pivot] + part[pivot + 1 :]
    elif choice == 2:
        part_index = rng.randrange(len(parts))
        part = parts[part_index]
        pivot = max(1, len(part) // 2)
        parts[part_index] = part[:pivot] + " " + part[pivot:]
    else:
        part_index = rng.randrange(len(parts))
        part = parts[part_index]
        if part:
            pivot = rng.randrange(len(part))
            parts[part_index] = part[:pivot] + part[pivot] + part[pivot:]
    return " ".join(parts)


def load_entity_corruptions(entity_path: str | Path, rng: random.Random) -> dict[str, tuple[str, ...]]:
    """Combine observed ASR mistakes with generated phonetic variants."""
    rows = json.loads(Path(entity_path).read_text(encoding="utf-8"))
    result: dict[str, list[str]] = {}
    for row in rows:
        entity = str(row.get("entity", "")).strip()
        if not entity:
            continue
        variants = [str(value) for value in row.get("wrongFormsSeen", []) if value]
        variants.append(phonetic_corrupt(entity, rng))
        result.setdefault(entity.casefold(), []).extend(variants)
    return {key: tuple(dict.fromkeys(values)) for key, values in result.items()}


def _replace_low_confidence(text: str, words: Sequence[Word], rng: random.Random) -> str:
    # Replacing from right to left keeps word offsets valid enough for each
    # word, while preserving punctuation around the ASR token.
    replacements: list[tuple[str, str]] = []
    for word in words:
        if word.confidence is not None and word.confidence < 0.7 and rng.random() < 0.05:
            replacement = rng.choice(FREQUENT_WORDS)
            token = word.text
            leading = re.match(r"^\W*", token).group(0)
            trailing = re.search(r"\W*$", token).group(0)
            replacements.append((token, leading + replacement + trailing))
    result = text
    for source, replacement in replacements:
        result = result.replace(source, replacement, 1)
    return result

def _drop_or_duplicate_tokens(text: str, rng: random.Random, probability: float = 0.015) -> str:
    tokens = re.findall(r"\S+", text)
    changed: list[str] = []
    for token in tokens:
        if rng.random() < probability:
            if rng.random() < 0.5:
                continue
            changed.extend([token, token])
        else:
            changed.append(token)
    return " ".join(changed)


def augment_lines(
    lines: Sequence[TranscriptLine],
    advertisers: Iterable[str],
    *,
    entity_corruptions: Mapping[str, Sequence[str]] | None = None,
    rng: random.Random | None = None,
    probability: float = 0.5,
) -> list[TranscriptLine]:
    """Apply the plan's window-level augmentation with probability 0.5."""
    rng = rng or random.Random(42)
    if rng.random() >= probability:
        return list(lines)
    corruptions = entity_corruptions or {}
    result: list[TranscriptLine] = []
    for line in lines:
        text = line.text
        for advertiser in advertisers:
            if rng.random() >= 0.3:
                continue
            variants = corruptions.get(advertiser.casefold(), ())
            replacement = rng.choice(variants) if variants else phonetic_corrupt(advertiser, rng)
            text = _case_preserving_replace(text, advertiser, replacement)
        text = _replace_low_confidence(text, line.words, rng)
        text = _drop_or_duplicate_tokens(text, rng)
        result.append(TranscriptLine(line.index, line.start, line.end, text, line.words))
    return result
