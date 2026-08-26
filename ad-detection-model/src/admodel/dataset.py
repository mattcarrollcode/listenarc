"""Windowed token-classification datasets and line-to-token projection."""

from __future__ import annotations

import argparse
import json
import random
from dataclasses import dataclass
from pathlib import Path
from typing import Any, Iterable, Mapping, Sequence

from .augment import augment_lines, load_entity_corruptions
from .schema import AdBlock, SchemaError, Transcript, TranscriptLine, read_transcript
from .windowing import TokenWindow, build_windows


@dataclass
class TokenExample:
    input_ids: list[int]
    attention_mask: list[int]
    labels: list[int]
    line_indices: list[int]
    window_index: int
    slug: str
    teacher_logits: list[list[float]] | None = None

    def as_dict(self) -> dict[str, Any]:
        result = {
            "input_ids": self.input_ids,
            "attention_mask": self.attention_mask,
            "labels": self.labels,
        }
        if self.teacher_logits is not None:
            result["teacher_logits"] = self.teacher_logits
        return result


def _label_line(line: TranscriptLine, blocks: Iterable[AdBlock]) -> int:
    midpoint = line.midpoint
    return int(any(block.start <= midpoint <= block.end for block in blocks))


def project_labels(
    lines: Sequence[TranscriptLine],
    windows: Sequence[TokenWindow],
    blocks: Iterable[AdBlock],
) -> list[list[int]]:
    labels_by_line = {line.index: _label_line(line, blocks) for line in lines}
    return [
        [labels_by_line.get(line_index, -100) if line_index >= 0 else -100 for line_index in window.token_line_indices]
        for window in windows
    ]


def class_weights(examples: Iterable[TokenExample], cap: float = 5.0) -> list[float]:
    counts = [0, 0]
    for example in examples:
        for label, mask in zip(example.labels, example.attention_mask):
            if mask and label in (0, 1):
                counts[label] += 1
    total = sum(counts)
    if not total:
        return [1.0, 1.0]
    return [min(cap, total / (2.0 * max(1, count))) for count in counts]


def token_label_stats(examples: Iterable[TokenExample]) -> dict[str, Any]:
    """Count projected labels while excluding specials/padding (``-100``)."""
    counts = [0, 0]
    windows = 0
    for example in examples:
        windows += 1
        for label, mask in zip(example.labels, example.attention_mask):
            if mask and label in (0, 1):
                counts[label] += 1
    total = sum(counts)
    return {
        "windows": windows,
        "negativeTokens": counts[0],
        "positiveTokens": counts[1],
        "tokens": total,
        "positiveTokenRate": counts[1] / total if total else 0.0,
    }


def validate_block_line_ranges(
    episodes: Sequence[Mapping[str, Any]],
    labels: Mapping[str, Iterable[AdBlock]],
) -> None:
    """Fail loudly if a v2 block points outside the transcript it labels."""
    for episode in episodes:
        slug = str(episode["slug"])
        transcript = read_transcript(episode["transcript"], slug)
        for number, block in enumerate(labels.get(slug, ())):
            if block.start_line is None or block.end_line is None:
                raise SchemaError(f"{slug} block {number}: v2 training requires line indices")
            if not (0 <= block.start_line <= block.end_line < len(transcript.lines)):
                raise SchemaError(
                    f"{slug} block {number}: line range [{block.start_line}, {block.end_line}] "
                    f"is outside {len(transcript.lines)} transcript lines"
                )


def novelty_flags(path: str | Path) -> dict[tuple[str, int], bool]:
    """Read the tool-produced per-block novelty flags."""
    payload = json.loads(Path(path).read_text(encoding="utf-8"))
    if not isinstance(payload, Mapping):
        raise SchemaError(f"{path}: novelty-v2 must be an object")
    result: dict[tuple[str, int], bool] = {}
    episodes = payload.get("episodes", [])
    if not isinstance(episodes, list):
        raise SchemaError(f"{path}: novelty-v2 episodes must be a list")
    for episode in episodes:
        if not isinstance(episode, Mapping):
            raise SchemaError(f"{path}: novelty-v2 episode must be an object")
        slug = str(episode.get("slug", ""))
        for block in episode.get("blocks", []):
            if not isinstance(block, Mapping):
                raise SchemaError(f"{path}:{slug}: novelty block must be an object")
            index = int(block["blockIndex"])
            result[(slug, index)] = bool(block.get("novel"))
    if not result:
        raise SchemaError(f"{path}: novelty-v2 contains no block flags")
    return result


def novel_positive_block_stats(
    labels: Mapping[str, Iterable[AdBlock]],
    train_slugs: Iterable[str],
    novelty_path: str | Path,
) -> dict[str, Any]:
    flags = novelty_flags(novelty_path)
    selected = set(str(slug) for slug in train_slugs)
    total = novel = 0
    missing: list[str] = []
    for slug in sorted(selected):
        for index, _block in enumerate(labels.get(slug, ())):
            total += 1
            key = (slug, index)
            if key not in flags:
                missing.append(f"{slug}#{index}")
            elif flags[key]:
                novel += 1
    if missing:
        raise SchemaError(
            f"novelty-v2 is missing {len(missing)} training block flags; first: {missing[0]}"
        )
    return {
        "trainingPositiveBlocks": total,
        "trainingNovelBlocks": novel,
        "novelBlockShare": novel / total if total else 0.0,
    }


def assert_v2_training_invariants(
    episodes: Sequence[Mapping[str, Any]],
    labels: Mapping[str, Iterable[AdBlock]],
    examples: Sequence[TokenExample],
    *,
    novelty_path: str | Path,
    min_positive_rate: float = 0.03,
    max_positive_rate: float = 0.30,
    min_novel_block_share: float = 0.25,
) -> dict[str, Any]:
    """Apply W5's three build-stopping data assertions."""
    validate_block_line_ranges(episodes, labels)
    token_stats = token_label_stats(examples)
    rate = float(token_stats["positiveTokenRate"])
    if not min_positive_rate <= rate <= max_positive_rate:
        raise AssertionError(
            f"W5 positive-token rate {rate:.4%} is outside "
            f"[{min_positive_rate:.0%}, {max_positive_rate:.0%}]; stop and fix projection"
        )
    block_stats = novel_positive_block_stats(
        labels,
        (str(episode["slug"]) for episode in episodes),
        novelty_path,
    )
    if block_stats["trainingPositiveBlocks"] == 0:
        raise AssertionError("W5 training set has no positive blocks")
    if block_stats["novelBlockShare"] < min_novel_block_share:
        raise AssertionError(
            f"W5 novel training-block share {block_stats['novelBlockShare']:.2%} is below "
            f"{min_novel_block_share:.0%}"
        )
    return {**token_stats, **block_stats}


def _block_map(raw_labels: Mapping[str, Any]) -> dict[str, tuple[AdBlock, ...]]:
    result: dict[str, tuple[AdBlock, ...]] = {}
    for slug, value in raw_labels.items():
        blocks = value.get("blocks", value.get("ads", [])) if isinstance(value, Mapping) else value
        result[str(slug)] = tuple(
            block if isinstance(block, AdBlock) else AdBlock(
                start=float(block.get("startSec", block.get("start", 0))),
                end=float(block.get("endSec", block.get("end", 0))),
                start_line=block.get("startLine"),
                end_line=block.get("endLine"),
                category=str(block.get("category", "")),
                advertisers=tuple(block.get("advertisers", [])),
            )
            for block in blocks
        )
    return result


def build_examples(
    episodes: Sequence[Mapping[str, Any]],
    labels: Mapping[str, Iterable[AdBlock]],
    tokenizer: Any,
    *,
    max_tokens: int,
    stride: int,
    augment: bool = False,
    entity_path: str | Path | None = None,
    teacher_line_logits: Mapping[str, Mapping[int, Sequence[float]]] | None = None,
    seed: int = 42,
) -> list[TokenExample]:
    rng = random.Random(seed)
    corruptions = load_entity_corruptions(entity_path, rng) if entity_path and Path(entity_path).exists() else {}
    examples: list[TokenExample] = []
    for episode in episodes:
        slug = str(episode["slug"])
        transcript = read_transcript(episode["transcript"], slug)
        lines = list(transcript.lines)
        blocks = tuple(labels.get(slug, ()))
        if augment:
            advertisers = [advertiser for block in blocks for advertiser in block.advertisers]
            lines = augment_lines(lines, advertisers, entity_corruptions=corruptions, rng=rng)
        windows = build_windows(lines, tokenizer, max_tokens=max_tokens, stride=stride)
        labels_by_window = project_labels(lines, windows, blocks)
        for window, projected in zip(windows, labels_by_window):
            projected_teacher = None
            if teacher_line_logits is not None:
                episode_teacher = teacher_line_logits.get(slug, {})
                projected_teacher = [
                    list(episode_teacher.get(line_index, (0.0, 0.0))) if line_index >= 0 else [0.0, 0.0]
                    for line_index in window.token_line_indices
                ]
            examples.append(
                TokenExample(
                    input_ids=list(window.input_ids),
                    attention_mask=list(window.attention_mask),
                    labels=projected,
                    line_indices=list(window.token_line_indices),
                    window_index=window.index,
                    slug=slug,
                    teacher_logits=projected_teacher,
                )
            )
    return examples


def load_labels(path: str | Path) -> dict[str, tuple[AdBlock, ...]]:
    payload = json.loads(Path(path).read_text(encoding="utf-8"))
    return _block_map({str(value.get("slug", key)): value for key, value in enumerate(payload)} if isinstance(payload, list) else payload)


def load_manifest_episodes(
    project_root: str | Path,
    split: str,
    *,
    split_manifest: str | Path | None = None,
) -> list[dict[str, Any]]:
    root = Path(project_root).resolve()
    episodes = json.loads((root / "data/manifests/episodes.json").read_text(encoding="utf-8"))
    v2_splits = None
    if split_manifest is not None:
        split_path = Path(split_manifest)
        if not split_path.is_absolute():
            split_path = root / split_path
        v2_splits = json.loads(split_path.read_text(encoding="utf-8"))
    def row_split(episode: Mapping[str, Any]) -> bool:
        if v2_splits is None:
            return episode.get("split") == split
        if episode.get("tier") != "silver":
            return False
        show = str(episode.get("show", ""))
        return show in set(v2_splits.get(split, []))
    return [
        {**episode, "transcript": str((root / episode["transcript"]).resolve())}
        for episode in episodes
        if row_split(episode)
    ]


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--project-root", default=".")
    parser.add_argument("--labels", required=True)
    parser.add_argument("--tokenizer", required=True)
    parser.add_argument("--split", default="train")
    parser.add_argument("--window-tokens", type=int, required=True)
    parser.add_argument("--stride", type=int, required=True)
    parser.add_argument("--output", required=True)
    parser.add_argument("--augment", action="store_true")
    args = parser.parse_args()
    from transformers import AutoTokenizer

    tokenizer = AutoTokenizer.from_pretrained(args.tokenizer)
    episodes = load_manifest_episodes(args.project_root, args.split)
    labels = load_labels(args.labels)
    examples = build_examples(
        episodes, labels, tokenizer, max_tokens=args.window_tokens, stride=args.stride,
        augment=args.augment, entity_path=Path(args.project_root) / "data/ground_truth/entity_accuracy.json",
    )
    output = Path(args.output)
    output.parent.mkdir(parents=True, exist_ok=True)
    output.write_text(json.dumps([example.as_dict() for example in examples], indent=2) + "\n", encoding="utf-8")
    from .provenance import write_sidecar

    write_sidecar(output, args.project_root, {"split": args.split, "tokenizer": args.tokenizer, "windowTokens": args.window_tokens, "stride": args.stride, "augment": args.augment})
    print(f"wrote {args.output}: {len(examples)} windows; weights={class_weights(examples)}")
