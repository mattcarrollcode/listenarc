"""Train V4 exclusively on the manually curated YouTube/SponsorBlock corpus.

The provenance checks in this module are intentionally stricter than a normal
training entry point: all unique curated video IDs must be present, every row
must be in the train partition, and initialization must be the stock public
MiniLM checkpoint. V1--V3 examples and learned checkpoints are rejected.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import math
import re
from pathlib import Path
from typing import Any, Mapping, Sequence

from .provenance import file_sha256, write_sidecar
from .v3_dataset import V3Window, build_v3_examples, dataset_stats
from .v3_train import (
    DEFAULT_BASE,
    DEFAULT_STRIDE_TOKENS,
    DEFAULT_WINDOW_TOKENS,
    V3TrainingConfig,
    V3TrainingError,
    _collate,
    _evaluate_batches,
    _torch_device,
    class_weights,
    load_config,
    seed_everything,
    weighted_cross_entropy,
)


class V4TrainingError(V3TrainingError):
    """Raised when clean-room V4 training invariants are not satisfied."""


_YOUTUBE_ID = re.compile(r"(?:youtube\.com/watch\?v=|youtu\.be/)([A-Za-z0-9_-]{11})")


def curated_ids(path: Path) -> list[str]:
    try:
        contents = path.read_text(encoding="utf-8")
    except OSError as exc:
        raise V4TrainingError(
            f"curated V4 source list is missing or unreadable at {path}: {exc}"
        ) from exc
    values = _YOUTUBE_ID.findall(contents)
    if not values:
        raise V4TrainingError(f"no YouTube video IDs found in {path}")
    return list(dict.fromkeys(values))


def _json_object(path: Path) -> dict[str, Any]:
    try:
        payload = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as exc:
        raise V4TrainingError(f"could not read {path}: {exc}") from exc
    if not isinstance(payload, Mapping):
        raise V4TrainingError(f"{path} must contain a JSON object")
    return dict(payload)


def verify_clean_room(root: Path, raw_config: Mapping[str, Any]) -> dict[str, Any]:
    """Validate the immutable inputs and return their authoritative metadata."""

    if str(raw_config.get("base")) != DEFAULT_BASE:
        raise V4TrainingError(f"V4 must initialize from stock {DEFAULT_BASE}")
    local_base = Path(str(raw_config.get("localBaseSnapshot", "")))
    if not local_base.is_dir() or "models--microsoft--MiniLM-L12-H384-uncased" not in str(local_base):
        raise V4TrainingError("localBaseSnapshot must be a cached stock Microsoft MiniLM snapshot")
    if any(part.casefold().startswith("minilm-v") for part in local_base.parts):
        raise V4TrainingError("V4 may not initialize from a previously trained ad checkpoint")

    split_path = root / str(raw_config.get("splitsManifest", ""))
    episode_path = root / str(raw_config.get("episodesManifest", ""))
    source_path = (root / str(raw_config.get("sourceList", ""))).resolve()
    split = _json_object(split_path)
    episodes = _json_object(episode_path)
    if split.get("schemaVersion") != 4 or split.get("status") != "training-only":
        raise V4TrainingError("V4 split manifest must be schema 4 and training-only")
    if any(split.get(name) for name in ("dev", "calibration", "test")):
        raise V4TrainingError("V4 may not reserve or import non-training partitions")
    train = split.get("train")
    rows = episodes.get("rows")
    if not isinstance(train, list) or not isinstance(rows, list):
        raise V4TrainingError("V4 manifests must contain train and rows arrays")
    expected = curated_ids(source_path)
    train_ids = [str(row.get("slug", "")) for row in train if isinstance(row, Mapping)]
    episode_ids = [str(row.get("slug", "")) for row in rows if isinstance(row, Mapping)]
    if len(train_ids) != len(set(train_ids)) or len(episode_ids) != len(set(episode_ids)):
        raise V4TrainingError("V4 manifests contain duplicate videos")
    if set(train_ids) != set(expected) or set(episode_ids) != set(expected):
        raise V4TrainingError("V4 manifests do not exactly match every unique curated video")
    for row in rows:
        if not isinstance(row, Mapping):
            raise V4TrainingError("V4 episode row must be an object")
        if str(row.get("partition")) != "train" or str(row.get("source")) != "youtube":
            raise V4TrainingError("V4 accepts only YouTube rows in the train partition")
        if str(row.get("label_source", row.get("label_origin", ""))) != "sponsorblock":
            raise V4TrainingError("V4 accepts only SponsorBlock labels")
    if str(episodes.get("corpusSha256")) != str(split.get("corpusSha256")):
        raise V4TrainingError("V4 episode and split corpus hashes disagree")
    if file_sha256(source_path) != str(split.get("sourceListSha256")):
        raise V4TrainingError("curated source list changed after the V4 corpus was frozen")
    return {
        "splitPath": split_path,
        "episodePath": episode_path,
        "sourcePath": source_path,
        "split": split,
        "episodeManifest": episodes,
        "videoIds": expected,
        "localBase": local_base,
    }


def load_training_episodes(root: Path, clean: Mapping[str, Any]) -> list[dict[str, Any]]:
    manifest = clean["episodeManifest"]
    result: list[dict[str, Any]] = []
    for entry in manifest["rows"]:
        row = dict(entry)
        episode_file = root / str(row.get("episodePath", ""))
        normalized = _json_object(episode_file)
        normalized.update(row)
        normalized["partition"] = "train"
        normalized["source"] = "youtube"
        result.append(normalized)
    return result


def _train_all(
    model: Any,
    examples: Sequence[V3Window],
    config: V3TrainingConfig,
    *,
    device: str,
) -> dict[str, Any]:
    import torch
    from torch.utils.data import DataLoader

    torch_device = _torch_device(device)
    weight_values = class_weights(examples, cap=config.class_weight_cap)
    weight_tensor = torch.tensor(weight_values, dtype=torch.float32, device=torch_device)
    optimizer = torch.optim.AdamW(model.parameters(), lr=config.learning_rate, weight_decay=config.weight_decay)
    batches = math.ceil(len(examples) / config.per_device_batch)
    updates_per_epoch = math.ceil(batches / config.gradient_accumulation)
    total_updates = updates_per_epoch * config.epochs
    warmup = round(total_updates * config.warmup_ratio)

    def scale(step: int) -> float:
        if warmup and step < warmup:
            return (step + 1) / warmup
        return max(0.0, (total_updates - step) / max(1, total_updates - warmup))

    scheduler = torch.optim.lr_scheduler.LambdaLR(optimizer, scale)
    history: list[dict[str, Any]] = []
    for epoch in range(config.epochs):
        generator = torch.Generator().manual_seed(config.seed + epoch)
        loader = DataLoader(
            list(examples), batch_size=config.per_device_batch, shuffle=True,
            generator=generator, collate_fn=_collate, pin_memory=False,
        )
        model.train()
        optimizer.zero_grad(set_to_none=True)
        running = torch.zeros((), dtype=torch.float32, device=torch_device)
        for batch_index, raw in enumerate(loader):
            batch = {key: value.to(torch_device) for key, value in raw.items()}
            output = model(input_ids=batch["input_ids"], attention_mask=batch["attention_mask"])
            loss = weighted_cross_entropy(
                output.logits, batch["labels"], batch["loss_weights"], class_weights=weight_tensor,
            )
            (loss / config.gradient_accumulation).backward()
            running += loss.detach().float()
            if (batch_index + 1) % config.gradient_accumulation == 0 or batch_index + 1 == batches:
                optimizer.step()
                scheduler.step()
                optimizer.zero_grad(set_to_none=True)
            if (batch_index + 1) % 100 == 0 or batch_index + 1 == batches:
                print(f"v4 epoch {epoch + 1}/{config.epochs}: batch {batch_index + 1}/{batches}", flush=True)
        observed_loss = float(running.cpu().item()) / batches
        train_eval_loss, train_f1 = _evaluate_batches(
            model, examples, weight_values, device=torch_device, batch_size=config.per_device_batch,
        )
        record = {
            "epoch": epoch + 1,
            "optimizationLoss": observed_loss,
            "trainingEvalLoss": train_eval_loss,
            "trainingTokenF1Ad": train_f1,
        }
        history.append(record)
        print(
            f"v4 epoch {epoch + 1}/{config.epochs}: optimization_loss={observed_loss:.4f} "
            f"training_eval_loss={train_eval_loss:.4f} training_token_f1_ad={train_f1:.4f}",
            flush=True,
        )
        if device == "mps" and torch.backends.mps.is_available():
            torch.mps.empty_cache()
    return {
        "epochs": history,
        "globalSteps": total_updates,
        "classWeights": weight_values,
        "optimizer": "adamw_torch",
        "qualityEvaluationAvailable": False,
        "metricScope": "training-only; not a held-out quality estimate",
    }


def train_v4(
    config_path: str | Path,
    project_root: str | Path = ".",
    *,
    device: str = "cpu",
    output_dir: str | Path | None = None,
) -> dict[str, Any]:
    root = Path(project_root).resolve()
    raw_config = load_config(config_path)
    config = V3TrainingConfig.from_mapping(raw_config)
    clean = verify_clean_room(root, raw_config)
    if config.window_tokens != DEFAULT_WINDOW_TOKENS or config.stride_tokens != DEFAULT_STRIDE_TOKENS:
        raise V4TrainingError("V4 Core ML geometry must remain 512/256")
    seed_everything(config.seed)
    from transformers import AutoModelForTokenClassification, AutoTokenizer

    base = str(clean["localBase"])
    tokenizer = AutoTokenizer.from_pretrained(base, local_files_only=True)
    episodes = load_training_episodes(root, clean)
    examples = build_v3_examples(
        episodes, tokenizer,
        max_tokens=config.window_tokens,
        stride=config.stride_tokens,
        boundary_ignore_seconds=config.boundary_ignore_seconds,
        ad_overlap_threshold=config.ad_overlap_threshold,
        source_weights=raw_config.get("sourceWeights"),
        short_block_max_seconds=config.short_block_max_seconds,
        short_block_weight=config.short_block_weight,
        long_block_weight=config.long_block_weight,
    )
    contributing = {row.slug for row in examples}
    if contributing != set(clean["videoIds"]):
        raise V4TrainingError("not every curated video produced training windows")
    if not examples or not any(1 in row.labels for row in examples):
        raise V4TrainingError("V4 training examples contain no positive sponsor tokens")
    print(f"v4 dataset: videos={len(contributing)} windows={len(examples)} (all retained)", flush=True)
    kwargs: dict[str, Any] = {"num_labels": 2, "local_files_only": True}
    if device == "mps":
        kwargs["attn_implementation"] = "sdpa"
    model = AutoModelForTokenClassification.from_pretrained(base, **kwargs)
    model.to(_torch_device(device))
    metrics = _train_all(model, examples, config, device=device)

    destination = Path(output_dir) if output_dir else root / "models" / config.name
    if not destination.is_absolute():
        destination = root / destination
    destination.mkdir(parents=True, exist_ok=True)
    model.save_pretrained(destination)
    tokenizer.save_pretrained(destination)
    split = clean["split"]
    payload = {
        "schemaVersion": 4,
        "modelVersion": "v4",
        "baseInitialization": "stock-public-minilm",
        "baseModel": DEFAULT_BASE,
        "previousCorpusRowsUsed": 0,
        "curatedVideosUsed": len(contributing),
        "allConstructedWindowsRetained": True,
        "trainWindows": len(examples),
        "trainStats": dataset_stats(examples),
        "metrics": metrics,
        "qualityEvaluationAvailable": False,
        "qualityEvaluationReason": split["qualityEvaluationReason"],
        "corpusSha256": split["corpusSha256"],
        "sourceListSha256": split["sourceListSha256"],
        "config": {**raw_config, **config.as_dict()},
        "lineProbabilityContract": "one probability per transcript line; decoder external",
    }
    metadata_path = destination / "training.json"
    metadata_path.write_text(json.dumps(payload, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    write_sidecar(metadata_path, root, raw_config, {"stage": "v4 clean-room training"})
    return payload


train = train_v4


def main(argv: Sequence[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--project-root", default=".")
    parser.add_argument("--config", required=True)
    parser.add_argument("--device", choices=("cpu", "mps", "cuda"), default="cpu")
    parser.add_argument("--output")
    args = parser.parse_args(argv)
    result = train_v4(args.config, args.project_root, device=args.device, output_dir=args.output)
    print(json.dumps(result, indent=2, sort_keys=True))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
