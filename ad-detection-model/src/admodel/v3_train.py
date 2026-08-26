"""Train and run the v3 MiniLM line-probability tagger.

V3 keeps the proven ``microsoft/MiniLM-L12-H384-uncased`` token-classification
shape used by the v2 Core ML artifact: fixed ``[1, 512]`` integer inputs and
two logits per token.  The decoder is deliberately absent here.  The only
runtime-facing helper, :func:`predict_line_probabilities`, pools token
probabilities back to exactly one value per transcript line; the engine owns
all thresholding and segment decisions.

Training examples are produced by :mod:`admodel.v3_dataset`.  Boundary-masked
tokens have label ``-100`` and zero loss weight.  Positive tokens carry a
larger weight when their source block is shorter than 60 seconds, addressing
v2's measured short-block miss rate without deleting long host reads.
"""

from __future__ import annotations

import argparse
import json
import math
import random
from dataclasses import dataclass
from pathlib import Path
from typing import Any, Iterable, Mapping, Sequence

import numpy as np

from .v3_dataset import (
    V3Window,
    build_v3_examples,
    dataset_stats,
    deterministic_source_balance,
    validate_partition_integrity,
)
from .v3_calibration import CalibrationMapping, apply_calibration
from .provenance import write_sidecar
from .schema import TranscriptLine
from .windowing import TokenWindow, build_windows


DEFAULT_BASE = "microsoft/MiniLM-L12-H384-uncased"
DEFAULT_WINDOW_TOKENS = 512
DEFAULT_STRIDE_TOKENS = 256


class V3TrainingError(RuntimeError):
    """Raised when the training data or device cannot satisfy v3's contract."""


@dataclass(frozen=True)
class V3TrainingConfig:
    name: str = "minilm-v3"
    base: str = DEFAULT_BASE
    window_tokens: int = DEFAULT_WINDOW_TOKENS
    stride_tokens: int = DEFAULT_STRIDE_TOKENS
    learning_rate: float = 3.0e-5
    epochs: int = 3
    per_device_batch: int = 16
    gradient_accumulation: int = 2
    warmup_ratio: float = 0.06
    weight_decay: float = 0.01
    class_weight_cap: float = 3.0
    seed: int = 42
    boundary_ignore_seconds: float = 10.0
    ad_overlap_threshold: float = 0.80
    short_block_max_seconds: float = 60.0
    short_block_weight: float = 2.0
    long_block_weight: float = 1.0
    target_positive_fraction: float = 0.50
    max_train_examples: int | None = None

    @classmethod
    def from_mapping(cls, value: Mapping[str, Any]) -> "V3TrainingConfig":
        def get(name: str, default: Any) -> Any:
            # Accept both the repository's camelCase config convention and the
            # snake_case names used by Python callers.
            camel = name[0].lower() + "".join(part.title() for part in name.split("_"))[1:]
            return value.get(name, value.get(camel, default))

        return cls(
            name=str(get("name", cls.name)),
            base=str(get("base", cls.base)),
            window_tokens=int(get("window_tokens", cls.window_tokens)),
            stride_tokens=int(get("stride_tokens", cls.stride_tokens)),
            learning_rate=float(get("learning_rate", cls.learning_rate)),
            epochs=int(get("epochs", cls.epochs)),
            per_device_batch=int(get("per_device_batch", cls.per_device_batch)),
            gradient_accumulation=int(get("gradient_accumulation", cls.gradient_accumulation)),
            warmup_ratio=float(get("warmup_ratio", cls.warmup_ratio)),
            weight_decay=float(get("weight_decay", cls.weight_decay)),
            class_weight_cap=float(get("class_weight_cap", cls.class_weight_cap)),
            seed=int(get("seed", cls.seed)),
            boundary_ignore_seconds=float(get("boundary_ignore_seconds", cls.boundary_ignore_seconds)),
            ad_overlap_threshold=float(get("ad_overlap_threshold", cls.ad_overlap_threshold)),
            short_block_max_seconds=float(get("short_block_max_seconds", cls.short_block_max_seconds)),
            short_block_weight=float(get("short_block_weight", cls.short_block_weight)),
            long_block_weight=float(get("long_block_weight", cls.long_block_weight)),
            target_positive_fraction=float(get("target_positive_fraction", cls.target_positive_fraction)),
            max_train_examples=(
                int(get("max_train_examples", 0)) or None
                if get("max_train_examples", None) is not None else None
            ),
        )

    def as_dict(self) -> dict[str, Any]:
        return {
            "name": self.name,
            "base": self.base,
            "windowTokens": self.window_tokens,
            "strideTokens": self.stride_tokens,
            "learningRate": self.learning_rate,
            "epochs": self.epochs,
            "perDeviceBatch": self.per_device_batch,
            "gradientAccumulation": self.gradient_accumulation,
            "warmupRatio": self.warmup_ratio,
            "weightDecay": self.weight_decay,
            "classWeightCap": self.class_weight_cap,
            "seed": self.seed,
            "boundaryIgnoreSeconds": self.boundary_ignore_seconds,
            "adOverlapThreshold": self.ad_overlap_threshold,
            "shortBlockMaxSeconds": self.short_block_max_seconds,
            "shortBlockWeight": self.short_block_weight,
            "longBlockWeight": self.long_block_weight,
            "targetPositiveFraction": self.target_positive_fraction,
            "maxTrainExamples": self.max_train_examples,
        }


def load_config(path: str | Path) -> dict[str, Any]:
    import yaml

    payload = yaml.safe_load(Path(path).read_text(encoding="utf-8"))
    if not isinstance(payload, Mapping):
        raise V3TrainingError(f"training config {path} must be an object")
    return dict(payload)


def seed_everything(seed: int = 42) -> None:
    random.seed(seed)
    np.random.seed(seed)
    import torch

    torch.manual_seed(seed)
    if torch.cuda.is_available():
        torch.cuda.manual_seed_all(seed)
    # Deterministic algorithms are valuable for CPU/CUDA rebuilds. MPS has a
    # few operations that do not advertise deterministic kernels, so only
    # request this strict mode where it is supported by the backend.
    try:
        torch.use_deterministic_algorithms(True, warn_only=True)
    except (AttributeError, RuntimeError):
        pass


def _torch_device(device: str):
    import torch

    if device == "mps" and not torch.backends.mps.is_available():
        raise V3TrainingError("MPS requested but torch.backends.mps.is_available() is false")
    if device == "cuda" and not torch.cuda.is_available():
        raise V3TrainingError("CUDA requested but torch.cuda.is_available() is false")
    if device not in {"cpu", "mps", "cuda"}:
        raise V3TrainingError(f"unsupported device {device!r}")
    return torch.device(device)


def weighted_cross_entropy(
    logits: Any,
    labels: Any,
    loss_weights: Any | None = None,
    *,
    class_weights: Any | None = None,
    ignore_index: int = -100,
) -> Any:
    """Compute a finite per-token-weighted two-class cross entropy."""

    import torch
    import torch.nn.functional as F

    if logits.shape[:-1] != labels.shape:
        raise V3TrainingError(
            f"logits shape {tuple(logits.shape)} does not align with labels {tuple(labels.shape)}"
        )
    if logits.shape[-1] != 2:
        raise V3TrainingError("v3 token tagger must have exactly two output classes")
    safe_labels = labels.clone().long()
    valid = safe_labels.ne(ignore_index) & safe_labels.ge(0) & safe_labels.lt(2)
    safe_labels = torch.where(valid, safe_labels, torch.full_like(safe_labels, ignore_index))
    kwargs: dict[str, Any] = {"ignore_index": ignore_index, "reduction": "none"}
    if class_weights is not None:
        kwargs["weight"] = torch.as_tensor(
            class_weights, device=logits.device, dtype=logits.dtype
        )
    values = F.cross_entropy(logits.reshape(-1, 2), safe_labels.reshape(-1), **kwargs).reshape(labels.shape)
    if loss_weights is None:
        weights = valid.to(dtype=logits.dtype)
    else:
        loss_weights = torch.as_tensor(loss_weights, device=logits.device)
        if loss_weights.shape != labels.shape:
            raise V3TrainingError("loss_weights shape must match labels")
        weights = loss_weights.to(device=logits.device, dtype=logits.dtype) * valid
    denominator = weights.sum()
    if float(denominator.detach().cpu().item()) <= 0.0:
        return logits.sum() * 0.0
    return (values * weights).sum() / denominator


def class_weights(examples: Iterable[V3Window], cap: float = 3.0) -> list[float]:
    counts = [0.0, 0.0]
    for example in examples:
        for label, weight in zip(example.labels, example.loss_weights):
            if label in (0, 1) and weight > 0:
                counts[label] += float(weight)
    if not all(counts):
        return [1.0, 1.0]
    total = sum(counts)
    return [min(float(cap), total / (2.0 * count)) for count in counts]


def token_f1(predicted: Sequence[int], labels: Sequence[int]) -> float:
    from sklearn.metrics import f1_score

    truth: list[int] = []
    values: list[int] = []
    for prediction, label in zip(predicted, labels):
        if int(label) in (0, 1):
            values.append(int(prediction))
            truth.append(int(label))
    if not truth:
        return 0.0
    return float(f1_score(truth, values, pos_label=1, zero_division=0))


def _collate(examples: Sequence[V3Window]) -> dict[str, Any]:
    import torch

    return {
        "input_ids": torch.tensor([example.input_ids for example in examples], dtype=torch.long),
        "attention_mask": torch.tensor([example.attention_mask for example in examples], dtype=torch.long),
        "labels": torch.tensor([example.labels for example in examples], dtype=torch.long),
        "loss_weights": torch.tensor([example.loss_weights for example in examples], dtype=torch.float32),
    }


def _load_model(base: str, *, checkpoint: str | Path | None = None, device: str = "cpu"):
    import torch
    from transformers import AutoModelForTokenClassification, AutoTokenizer

    source = str(checkpoint or base)
    tokenizer = AutoTokenizer.from_pretrained(source)
    kwargs: dict[str, Any] = {"num_labels": 2}
    if device == "mps":
        kwargs["attn_implementation"] = "sdpa"
    model = AutoModelForTokenClassification.from_pretrained(source, **kwargs)
    model.to(_torch_device(device))
    model.eval()
    return tokenizer, model


def _line_probability_pool(
    windows: Sequence[TokenWindow],
    window_probabilities: Sequence[Sequence[float]],
    line_count: int,
    line_ids: Sequence[int] | None = None,
) -> list[float]:
    if line_count < 0:
        raise V3TrainingError("line_count must be non-negative")
    if line_ids is None:
        # TokenWindow stores the transcript's explicit line index, which is
        # not required to be 0..N-1.  Derive an order from the windows for
        # callers using this private helper directly; predict_line_probabilities
        # supplies the authoritative input order below.
        discovered: list[int] = []
        for window in windows:
            for value in window.line_indices:
                if value not in discovered:
                    discovered.append(value)
        line_ids = discovered[:line_count]
    if len(line_ids) != line_count or len(set(line_ids)) != len(line_ids):
        raise V3TrainingError("line_ids must contain one unique id per input line")
    positions = {int(line_id): index for index, line_id in enumerate(line_ids)}
    values: list[list[float]] = [[] for _ in range(line_count)]
    for window, probabilities in zip(windows, window_probabilities):
        if len(probabilities) < len(window.token_line_indices):
            raise V3TrainingError(
                f"window {window.index}: probability vector is shorter than token mapping"
            )
        for token_index, line_index in enumerate(window.token_line_indices):
            if line_index < 0 or line_index not in positions or not window.attention_mask[token_index]:
                continue
            value = float(probabilities[token_index])
            if not math.isfinite(value):
                raise V3TrainingError(f"window {window.index}: model returned non-finite probability")
            values[positions[line_index]].append(min(1.0, max(0.0, value)))
    # A line with no token (or only a malformed/truncated mapping) is still a
    # line in the contract. Zero is the conservative fallback and, crucially,
    # keeps all later line indices aligned.
    return [sum(items) / len(items) if items else 0.0 for items in values]


def predict_line_probabilities(
    lines: Sequence[TranscriptLine],
    tokenizer: Any,
    model: Any,
    *,
    max_tokens: int = DEFAULT_WINDOW_TOKENS,
    stride: int = DEFAULT_STRIDE_TOKENS,
    device: str = "cpu",
) -> list[float]:
    """Return exactly one raw ad probability per input line."""

    import torch

    torch_device = _torch_device(device)
    windows = build_windows(lines, tokenizer, max_tokens=max_tokens, stride=stride)
    model.eval()
    rows: list[list[float]] = []
    with torch.no_grad():
        for window in windows:
            input_ids = torch.tensor([window.input_ids], dtype=torch.long, device=torch_device)
            attention = torch.tensor([window.attention_mask], dtype=torch.long, device=torch_device)
            output = model(input_ids=input_ids, attention_mask=attention)
            logits = output.logits[0].float()
            if logits.ndim != 2 or logits.shape[-1] != 2:
                raise V3TrainingError(
                    f"model output must be [tokens,2], got {tuple(logits.shape)}"
                )
            rows.append(torch.softmax(logits, dim=-1)[:, 1].detach().cpu().tolist())
    probabilities = _line_probability_pool(
        windows, rows, len(lines), line_ids=[line.index for line in lines]
    )
    if len(probabilities) != len(lines):
        raise V3TrainingError(
            f"line probability contract violated: {len(probabilities)} != {len(lines)}"
        )
    return probabilities


def predict_calibrated_line_probabilities(
    lines: Sequence[TranscriptLine],
    tokenizer: Any,
    model: Any,
    calibration: CalibrationMapping | Mapping[str, Any],
    *,
    max_tokens: int = DEFAULT_WINDOW_TOKENS,
    stride: int = DEFAULT_STRIDE_TOKENS,
    device: str = "cpu",
) -> list[float]:
    """Run the tagger and apply the release mapping in line order."""

    raw = predict_line_probabilities(
        lines, tokenizer, model, max_tokens=max_tokens, stride=stride, device=device
    )
    return apply_calibration(calibration, raw)


def _read_json_rows(path: Path) -> list[dict[str, Any]]:
    text = path.read_text(encoding="utf-8")
    try:
        payload = json.loads(text)
    except json.JSONDecodeError:
        payload = [json.loads(line) for line in text.splitlines() if line.strip()]
    if isinstance(payload, Mapping):
        payload = payload.get("episodes", payload.get("rows", []))
    if not isinstance(payload, list) or not all(isinstance(row, Mapping) for row in payload):
        raise V3TrainingError(f"{path}: expected an array of objects")
    return [dict(row) for row in payload]


def load_v3_episodes(
    project_root: str | Path,
    manifest: str | Path,
    split: str,
) -> list[dict[str, Any]]:
    """Read either a v3 episode list or the split/episode manifest pair."""

    root = Path(project_root).resolve()
    path = Path(manifest)
    if not path.is_absolute():
        path = root / path
    payload = json.loads(path.read_text(encoding="utf-8"))

    def enrich(rows: Sequence[Mapping[str, Any]]) -> list[dict[str, Any]]:
        enriched: list[dict[str, Any]] = []
        for row in rows:
            selected = dict(row)
            video_id = str(selected.get("youtube_id", selected.get("slug", "")))
            normalized = root / "data" / "normalized" / "v3" / "episodes" / f"{video_id}.json"
            if normalized.exists():
                try:
                    extra = json.loads(normalized.read_text(encoding="utf-8"))
                except json.JSONDecodeError as exc:
                    raise V3TrainingError(f"{normalized}: invalid normalized episode JSON") from exc
                if isinstance(extra, Mapping):
                    merged = dict(extra)
                    merged.update(selected)
                    for key in ("transcript", "sponsor_ranges", "blocks", "duration_seconds"):
                        if key not in selected and key in extra:
                            merged[key] = extra[key]
                    selected = merged
            for key in ("transcript", "transcriptPath", "timeline", "timelinePath"):
                value = selected.get(key)
                if isinstance(value, str) and not Path(value).is_absolute():
                    selected[key] = str((path.parent / value).resolve())
            enriched.append(selected)
        return enriched

    if isinstance(payload, list):
        rows = [dict(row) for row in payload]
        return enrich(
            row for row in rows
            if str(row.get("partition", row.get("split", "train"))) == split
        )
    if not isinstance(payload, Mapping):
        raise V3TrainingError(f"{path}: v3 manifest must be an object or array")
    if isinstance(payload.get("episodes"), list) or isinstance(payload.get("rows"), list):
        rows = [dict(row) for row in payload.get("episodes", payload.get("rows", []))]
        return enrich(
            row for row in rows
            if str(row.get("partition", row.get("split", "train"))) == split
        )
    # A split map can point at a separate episodes manifest.  This shape is
    # useful for keeping the frozen split hash small and auditable.
    episodes_path_value = payload.get("episodesManifest")
    if episodes_path_value is None:
        raise V3TrainingError(f"{path}: no episodes or episodesManifest field")
    episodes_path = Path(str(episodes_path_value))
    if not episodes_path.is_absolute():
        episodes_path = path.parent / episodes_path
    rows = _read_json_rows(episodes_path)
    members = {str(value) for value in payload.get(split, [])}
    rows = [
        row for row in rows
        if str(row.get("slug", row.get("youtube_id", ""))) in members
        or str(row.get("partition", row.get("split", ""))) == split
    ]
    # Accepted YouTube manifests intentionally contain provenance and IDs,
    # while the normalized episode files contain the actual transcript and
    # sponsor ranges.  Join them when the conventional corpus layout exists.
    return enrich(rows)


def _load_labels(path: Path) -> dict[str, list[dict[str, Any]]]:
    payload = json.loads(path.read_text(encoding="utf-8"))
    rows = payload.get("episodes", payload) if isinstance(payload, Mapping) else payload
    if not isinstance(rows, list):
        raise V3TrainingError(f"{path}: labels must be an array or episodes object")
    result: dict[str, list[dict[str, Any]]] = {}
    for row in rows:
        if not isinstance(row, Mapping):
            continue
        slug = str(row.get("slug", row.get("youtube_id", "")))
        blocks = row.get("blocks", row.get("ads", row.get("sponsor_ranges", [])))
        if slug:
            result[slug] = [dict(block) for block in blocks or [] if isinstance(block, Mapping)]
    return result


def _attach_labels(root: Path, episodes: list[dict[str, Any]], config: Mapping[str, Any]) -> list[dict[str, Any]]:
    labels_value = config.get("labelsManifest") or config.get("labels_manifest")
    if not labels_value:
        return episodes
    labels_path = Path(str(labels_value))
    if not labels_path.is_absolute():
        labels_path = root / labels_path
    labels = _load_labels(labels_path)
    result = []
    for episode in episodes:
        row = dict(episode)
        slug = str(row.get("slug", row.get("youtube_id", "")))
        if not row.get("blocks") and not row.get("ads") and not row.get("sponsor_ranges"):
            row["blocks"] = labels.get(slug, [])
        result.append(row)
    return result


def _evaluate_batches(
    model: Any,
    examples: Sequence[V3Window],
    class_weight_values: Sequence[float],
    *,
    device: Any,
    batch_size: int,
) -> tuple[float, float]:
    import torch
    from torch.utils.data import DataLoader

    if not examples:
        return 0.0, 0.0
    model.eval()
    prediction_tensors: list[Any] = []
    label_tensors: list[Any] = []
    loss_tensors: list[Any] = []
    class_weight_tensor = torch.tensor(class_weight_values, dtype=torch.float32, device=device)
    loader = DataLoader(
        list(examples), batch_size=batch_size, shuffle=False,
        collate_fn=_collate, pin_memory=False,
    )
    with torch.no_grad():
        for raw in loader:
            batch = {key: value.to(device) for key, value in raw.items()}
            output = model(
                input_ids=batch["input_ids"], attention_mask=batch["attention_mask"]
            )
            loss = weighted_cross_entropy(
                output.logits, batch["labels"], batch["loss_weights"],
                class_weights=class_weight_tensor,
            )
            loss_tensors.append(loss.detach())
            prediction_tensors.append(output.logits.argmax(dim=-1).detach().reshape(-1))
            label_tensors.append(batch["labels"].detach().reshape(-1))
    # One device synchronization per evaluation pass instead of three per
    # batch.  This does not alter model execution or metric inputs.
    losses = torch.stack(loss_tensors).float().cpu().tolist()
    predictions = torch.cat(prediction_tensors).cpu().tolist()
    labels = torch.cat(label_tensors).cpu().tolist()
    return float(sum(losses) / len(losses)), token_f1(predictions, labels)


def _train_loop(
    model: Any,
    train_examples: Sequence[V3Window],
    dev_examples: Sequence[V3Window],
    config: V3TrainingConfig,
    *,
    device: str,
) -> dict[str, Any]:
    import torch
    from torch.utils.data import DataLoader

    torch_device = _torch_device(device)
    if config.per_device_batch < 1 or config.gradient_accumulation < 1 or config.epochs < 1:
        raise V3TrainingError("batch, accumulation, and epochs must be positive")
    class_weight_values = class_weights(train_examples, cap=config.class_weight_cap)
    class_weight_tensor = torch.tensor(class_weight_values, dtype=torch.float32, device=torch_device)
    optimizer = torch.optim.AdamW(
        model.parameters(), lr=config.learning_rate, weight_decay=config.weight_decay
    )
    loader_steps = max(1, math.ceil(len(train_examples) / config.per_device_batch))
    updates_per_epoch = max(1, math.ceil(loader_steps / config.gradient_accumulation))
    total_updates = updates_per_epoch * config.epochs
    warmup_steps = int(round(total_updates * config.warmup_ratio))

    def learning_rate_scale(step: int) -> float:
        if warmup_steps and step < warmup_steps:
            return float(step + 1) / float(warmup_steps)
        denominator = max(1, total_updates - warmup_steps)
        return max(0.0, float(total_updates - step) / denominator)

    scheduler = torch.optim.lr_scheduler.LambdaLR(optimizer, learning_rate_scale)
    best_f1 = -1.0
    best_loss = float("inf")
    best_epoch = 0
    best_state: dict[str, Any] | None = None
    train_losses: list[float] = []
    for epoch in range(config.epochs):
        generator = torch.Generator().manual_seed(config.seed + epoch)
        loader = DataLoader(
            list(train_examples), batch_size=config.per_device_batch, shuffle=True,
            generator=generator, collate_fn=_collate, pin_memory=False,
        )
        model.train()
        optimizer.zero_grad(set_to_none=True)
        running_loss = torch.zeros((), dtype=torch.float32, device=torch_device)
        batch_count = 0
        for batch_index, raw in enumerate(loader):
            batch = {key: value.to(torch_device) for key, value in raw.items()}
            output = model(
                input_ids=batch["input_ids"], attention_mask=batch["attention_mask"]
            )
            loss = weighted_cross_entropy(
                output.logits, batch["labels"], batch["loss_weights"],
                class_weights=class_weight_tensor,
            )
            (loss / config.gradient_accumulation).backward()
            running_loss = running_loss + loss.detach().float()
            batch_count += 1
            update = (
                (batch_index + 1) % config.gradient_accumulation == 0
                or (batch_index + 1) == loader_steps
            )
            if update:
                optimizer.step()
                scheduler.step()
                optimizer.zero_grad(set_to_none=True)
            if (batch_index + 1) % 100 == 0 or (batch_index + 1) == loader_steps:
                print(
                    f"v3 epoch {epoch + 1}/{config.epochs}: "
                    f"batch {batch_index + 1}/{loader_steps}",
                    flush=True,
                )
        # A single sync here is sufficient for the report-only scalar.
        train_loss = float(running_loss.cpu().item()) / max(1, batch_count)
        dev_loss, dev_f1 = _evaluate_batches(
            model, dev_examples, class_weight_values,
            device=torch_device, batch_size=config.per_device_batch,
        )
        train_losses.append(train_loss)
        if dev_f1 > best_f1:
            best_f1 = dev_f1
            best_loss = dev_loss
            best_epoch = epoch
            best_state = {
                key: value.detach().cpu().clone() for key, value in model.state_dict().items()
            }
        print(
            f"v3 epoch {epoch + 1}/{config.epochs}: train_loss={train_loss:.4f} "
            f"dev_loss={dev_loss:.4f} dev_token_f1_ad={dev_f1:.4f}", flush=True
        )
        if device == "mps" and torch.backends.mps.is_available():
            torch.mps.empty_cache()
    if best_state is not None:
        model.load_state_dict(best_state)
    return {
        "eval_loss": best_loss,
        "eval_token_f1_ad": best_f1,
        "best_epoch": float(best_epoch),
        "train_loss": train_losses[-1] if train_losses else 0.0,
        "global_steps": float(total_updates),
        "classWeights": class_weight_values,
        "optimizer": "adamw_torch",
    }


def train_v3(
    config_path: str | Path,
    project_root: str | Path = ".",
    *,
    device: str = "cpu",
    output_dir: str | Path | None = None,
    train_episodes: Sequence[Mapping[str, Any]] | None = None,
    dev_episodes: Sequence[Mapping[str, Any]] | None = None,
) -> dict[str, Any]:
    """Train v3 and save a reproducible HF checkpoint plus metadata."""

    root = Path(project_root).resolve()
    raw_config = load_config(config_path)
    config = V3TrainingConfig.from_mapping(raw_config)
    splits_value = raw_config.get("splitsManifest")
    if not splits_value:
        raise V3TrainingError("v3 training requires a frozen splitsManifest")
    from .v3_evaluate import load_frozen_manifest

    frozen = load_frozen_manifest(root / str(splits_value))
    if not frozen.rows("calibration") or not frozen.rows("test"):
        raise V3TrainingError("frozen V3 manifest must contain calibration and test partitions")
    if bool(raw_config.get("requireB0BeforeTraining", True)):
        b0_value = raw_config.get("b0Report")
        if not b0_value:
            raise V3TrainingError("B0 must be configured before V3 training")
        b0_path = root / str(b0_value)
        try:
            b0 = json.loads(b0_path.read_text(encoding="utf-8"))
        except (OSError, json.JSONDecodeError) as exc:
            raise V3TrainingError("B0 must be measured before V3 training") from exc
        if (
            not isinstance(b0, Mapping)
            or b0.get("status") != "measured"
            or str((b0.get("inputs") or {}).get("manifestSha256", "")).casefold()
            != frozen.content_sha256
            or str((b0.get("inputs") or {}).get("modelVersion", "")).casefold() not in {"v2", "adclassifier-v2"}
        ):
            raise V3TrainingError("B0 report is not a measured V2 baseline for the frozen split")
    seed_everything(config.seed)
    if config.window_tokens != DEFAULT_WINDOW_TOKENS or config.stride_tokens != DEFAULT_STRIDE_TOKENS:
        # Other fixed shapes are possible in principle, but the release/export
        # contract for this implementation is the proven 512/256 geometry.
        raise V3TrainingError("v3 release training currently requires windowTokens=512 and strideTokens=256")
    from transformers import AutoTokenizer, AutoModelForTokenClassification

    tokenizer = AutoTokenizer.from_pretrained(config.base)
    if train_episodes is None:
        manifest = raw_config.get("episodesManifest", raw_config.get("splitsManifest"))
        if not manifest:
            raise V3TrainingError("config must provide episodesManifest or splitsManifest")
        train_episodes = load_v3_episodes(root, str(manifest), "train")
        train_episodes = list(train_episodes) + load_v3_episodes(root, str(manifest), "hard_negative")
    if dev_episodes is None:
        manifest = raw_config.get("episodesManifest", raw_config.get("splitsManifest"))
        if not manifest:
            raise V3TrainingError("config must provide episodesManifest or splitsManifest")
        dev_episodes = load_v3_episodes(root, str(manifest), "dev")
    train_rows = _attach_labels(root, [dict(row) for row in train_episodes], raw_config)
    dev_rows = _attach_labels(root, [dict(row) for row in dev_episodes], raw_config)
    held_out = set(frozen.slugs("test")) | set(frozen.slugs("calibration"))
    used = {
        str(row.get("slug", row.get("youtube_id", "")))
        for row in list(train_rows) + list(dev_rows)
    }
    overlap = sorted(held_out & used)
    if overlap:
        raise V3TrainingError(f"held-out episodes entered train/dev: {overlap[:3]}")
    for row in train_rows:
        if str(row.get("partition", "train")) not in {"train", "hard_negative"}:
            raise V3TrainingError("train rows must be train or hard_negative")
    for row in dev_rows:
        if str(row.get("partition", "dev")) != "dev":
            raise V3TrainingError("dev rows must remain in dev")
    validate_partition_integrity(
        [
            {
                "id": f"{row.get('slug', row.get('youtube_id', ''))}:{partition}",
                "slug": row.get("slug", row.get("youtube_id", "")),
                "youtube_id": row.get("youtube_id", row.get("slug", "")),
                "channel": row.get("channel", row.get("show", "")),
                "partition": row.get("partition", partition),
                "source": row.get("source", row.get("transcript_source", "podcast")),
                "labels": [0],
            }
            for partition, rows in (("train", train_rows), ("dev", dev_rows))
            for row in rows
        ]
    )
    train_examples = build_v3_examples(
        train_rows, tokenizer,
        max_tokens=config.window_tokens, stride=config.stride_tokens,
        boundary_ignore_seconds=config.boundary_ignore_seconds,
        ad_overlap_threshold=config.ad_overlap_threshold,
        source_weights=raw_config.get("sourceWeights"),
        short_block_max_seconds=config.short_block_max_seconds,
        short_block_weight=config.short_block_weight,
        long_block_weight=config.long_block_weight,
    )
    train_examples = deterministic_source_balance(
        train_examples,
        target_positive_fraction=config.target_positive_fraction,
        source_mix=raw_config.get("sourceMix"),
        seed=config.seed,
        max_examples=config.max_train_examples,
    )
    dev_examples = build_v3_examples(
        dev_rows, tokenizer,
        max_tokens=config.window_tokens, stride=config.stride_tokens,
        boundary_ignore_seconds=config.boundary_ignore_seconds,
        ad_overlap_threshold=config.ad_overlap_threshold,
        source_weights=raw_config.get("sourceWeights"),
        short_block_max_seconds=config.short_block_max_seconds,
        short_block_weight=config.short_block_weight,
        long_block_weight=config.long_block_weight,
    )
    if not train_examples or not dev_examples:
        raise V3TrainingError("v3 training and dev sets must both contain windows")
    print(
        f"v3 dataset: train_windows={len(train_examples)} dev_windows={len(dev_examples)}",
        flush=True,
    )
    kwargs: dict[str, Any] = {"num_labels": 2}
    if device == "mps":
        kwargs["attn_implementation"] = "sdpa"
    model = AutoModelForTokenClassification.from_pretrained(config.base, **kwargs)
    model.to(_torch_device(device))
    metrics = _train_loop(model, train_examples, dev_examples, config, device=device)
    destination = Path(output_dir) if output_dir is not None else root / "models" / config.name
    if not destination.is_absolute():
        destination = root / destination
    destination.mkdir(parents=True, exist_ok=True)
    model.save_pretrained(destination)
    tokenizer.save_pretrained(destination)
    payload = {
        "schemaVersion": 3,
        "modelVersion": "v3",
        "config": {**raw_config, **config.as_dict()},
        "trainWindows": len(train_examples),
        "devWindows": len(dev_examples),
        "trainStats": dataset_stats(train_examples),
        "devStats": dataset_stats(dev_examples),
        "metrics": metrics,
        "lineProbabilityContract": "one calibrated probability per transcript line; decoder external",
        "frozenManifestSha256": frozen.content_sha256,
        "b0Report": str(root / str(raw_config.get("b0Report", ""))),
    }
    metadata_path = destination / "training.json"
    metadata_path.write_text(json.dumps(payload, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    write_sidecar(metadata_path, root, raw_config, {"stage": "v3 training"})
    return payload


# Conventional alias for callers mirroring admodel.train.train.
train = train_v3


def main(argv: Sequence[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--project-root", default=".")
    parser.add_argument("--config", required=True)
    parser.add_argument("--device", choices=("cpu", "mps", "cuda"), default="cpu")
    parser.add_argument("--output")
    args = parser.parse_args(argv)
    result = train_v3(
        args.config, args.project_root, device=args.device, output_dir=args.output
    )
    print(json.dumps(result, indent=2, sort_keys=True))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
