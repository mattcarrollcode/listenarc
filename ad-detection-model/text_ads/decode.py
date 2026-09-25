"""Deterministic word-level ad decoding. Scores are logits, intervals are [start, end).

No untranscribed time is scored: every returned boundary is an observed word edge.
The same bounded recurrence can be ported directly to Swift without ML dependencies.
"""

from dataclasses import dataclass
import math


@dataclass(frozen=True)
class Word:
    id: str
    start: float
    end: float
    ad: float
    ad_start: float = 0.0
    ad_end: float = 0.0


@dataclass(frozen=True)
class Span:
    first_word_id: str
    last_word_id: str
    start: float
    end: float


@dataclass(frozen=True)
class DurationPrior:
    """Log-normal prior estimated exclusively from training ad durations."""

    log_mean: float
    log_sd: float
    count: int

    def score(self, seconds: float) -> float:
        if seconds <= 0:
            return -math.inf
        z = (math.log(seconds) - self.log_mean) / self.log_sd
        return -0.5 * z * z - math.log(seconds * self.log_sd)


@dataclass(frozen=True)
class DecodeConfig:
    threshold: float = 0.0
    temperature: float = 1.0
    boundary_weight: float = 0.25
    duration_weight: float = 0.15
    segment_penalty: float = 2.0
    min_seconds: float = 0.1
    max_seconds: float = 300.0
    max_words: int = 700
    max_gap_seconds: float = 3.0
    hysteresis_on: float = 0.65
    hysteresis_off: float = 0.35


def _validate(words, config):
    if config.temperature <= 0 or config.max_words < 1 or not 0 <= config.hysteresis_off <= config.hysteresis_on <= 1:
        raise ValueError("invalid decoder configuration")
    if config.min_seconds < 0 or config.max_seconds <= config.min_seconds or config.max_gap_seconds < 0:
        raise ValueError("invalid duration/gap limit")
    seen = set()
    previous_start = -math.inf
    for word in words:
        if not word.id or word.id in seen:
            raise ValueError("empty or duplicate word ID")
        seen.add(word.id)
        if not all(math.isfinite(v) for v in (word.start, word.end, word.ad, word.ad_start, word.ad_end)):
            raise ValueError("nonfinite evidence")
        if word.start < 0 or word.end < word.start or word.start < previous_start:
            raise ValueError("unordered word timing")
        previous_start = word.start


def _span(words, first, last):
    return Span(words[first].id, words[last].id, words[first].start, words[last].end)


def hysteresis(words, config=DecodeConfig()):
    """Auditable baseline; no interpolation across an ASR silence gap."""
    words = tuple(words)
    _validate(words, config)
    result = []
    first = None
    for i, word in enumerate(words):
        if first is not None and i and word.start - words[i - 1].end > config.max_gap_seconds:
            result.append(_span(words, first, i - 1))
            first = None
        probability = 1.0 / (1.0 + math.exp(-max(-700, min(700, word.ad / config.temperature - config.threshold))))
        if first is None and probability >= config.hysteresis_on:
            first = i
        elif first is not None and probability < config.hysteresis_off:
            result.append(_span(words, first, i - 1))
            first = None
    if first is not None:
        result.append(_span(words, first, len(words) - 1))
    return result


def semi_markov(words, prior=None, config=DecodeConfig()):
    """Best two-state path; content contributes zero, every ad interval competes.

    O(N * max_words), bounded also by seconds and observed silence. Ties prefer
    content and then the earliest interval, making identical inputs byte-stable.
    """
    words = tuple(words)
    _validate(words, config)
    n = len(words)
    prefix = [0.0]
    gap_prefix = [0]
    for i, word in enumerate(words):
        prefix.append(prefix[-1] + word.ad / config.temperature - config.threshold)
        gap_prefix.append(gap_prefix[-1] + (i > 0 and word.start - words[i - 1].end > config.max_gap_seconds))
    best = [0.0] * (n + 1)
    choice = [None] * (n + 1)
    for end in range(1, n + 1):
        best[end] = best[end - 1]
        first_min = max(0, end - config.max_words)
        for first in range(end - 1, first_min - 1, -1):
            seconds = words[end - 1].end - words[first].start
            if seconds > config.max_seconds:
                break
            if gap_prefix[end] - gap_prefix[first + 1]:
                break
            if seconds < config.min_seconds:
                continue
            duration_score = prior.score(seconds) if prior is not None else 0.0
            score = (best[first] + prefix[end] - prefix[first]
                     + config.boundary_weight * (words[first].ad_start + words[end - 1].ad_end) / config.temperature
                     + config.duration_weight * duration_score - config.segment_penalty)
            if score > best[end] + 1e-10:
                best[end], choice[end] = score, first
    result = []
    cursor = n
    while cursor:
        first = choice[cursor]
        if first is None:
            cursor -= 1
        else:
            result.append(_span(words, first, cursor - 1))
            cursor = first
    return list(reversed(result))


def fit_duration_prior(training_rows, *, benchmark_ids, allowed_ids):
    """Rows contain training transcript words and complete final annotations only."""
    if not benchmark_ids or not allowed_ids or set(benchmark_ids) & set(allowed_ids):
        raise ValueError("invalid training/benchmark membership")
    logs = []
    for row in training_rows:
        if (row.get("episode_id") in benchmark_ids or row.get("episode_id") not in allowed_ids
                or row.get("role") != "train" or row.get("benchmark") or row.get("quality_flags")):
            raise ValueError("duration priors require eligible training rows only")
        words = [w for segment in row["transcript"]["segments"] for w in segment["words"]]
        by_id = {w["id"]: i for i, w in enumerate(words)}
        if len(by_id) != len(words) or row["annotation"].get("complete") is not True:
            raise ValueError("invalid training annotation")
        for ad in row["annotation"]["ads"]:
            first, last = by_id[ad["first_word_id"]], by_id[ad["last_word_id"]]
            if first > last:
                raise ValueError("reversed ad span")
            seconds = words[last]["end"] - words[first]["start"]
            if seconds <= 0 or not math.isfinite(seconds):
                raise ValueError("invalid ad duration")
            logs.append(math.log(seconds))
    if not logs:
        raise ValueError("no eligible training ads for duration prior")
    mean = sum(logs) / len(logs)
    sd = max(0.5, math.sqrt(sum((x - mean) ** 2 for x in logs) / len(logs)))
    return DurationPrior(mean, sd, len(logs))
