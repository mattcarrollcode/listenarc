"""HF Trainer implementation for the two prescribed encoder runs."""

from __future__ import annotations

import argparse
import inspect
import json
import math
import random
from pathlib import Path
from typing import Any, Mapping

import numpy as np

from .dataset import (
    TokenExample,
    assert_v2_training_invariants,
    build_examples,
    class_weights,
    load_labels,
    load_manifest_episodes,
)
from .provenance import write_sidecar
from .schema import read_transcript


BASE_CONFIGS = {
    "minilm": {
        "base": "microsoft/MiniLM-L12-H384-uncased", "windowTokens": 512, "strideTokens": 256,
        "learningRate": 3e-5, "perDeviceBatch": 16, "gradientAccumulation": 2,
        "epochs": 3, "warmupRatio": 0.06, "weightDecay": 0.01,
    },
    "modernbert": {
        "base": "answerdotai/ModernBERT-base", "windowTokens": 1024, "strideTokens": 512,
        "learningRate": 5e-5, "perDeviceBatch": 8, "gradientAccumulation": 4,
        "epochs": 3, "warmupRatio": 0.06, "weightDecay": 0.01,
    },
    "modernbert-aug": {
        "base": "answerdotai/ModernBERT-base", "windowTokens": 1024, "strideTokens": 512,
        "learningRate": 5e-5, "perDeviceBatch": 8, "gradientAccumulation": 4,
        "epochs": 3, "warmupRatio": 0.06, "weightDecay": 0.01, "augment": True,
    },
}


def seed_everything(seed: int = 42) -> None:
    random.seed(seed)
    np.random.seed(seed)
    import torch

    torch.manual_seed(seed)
    if torch.cuda.is_available():
        torch.cuda.manual_seed_all(seed)


class WindowDataset:
    def __init__(self, examples: list[TokenExample]):
        self.examples = examples

    def __len__(self) -> int:
        return len(self.examples)

    def __getitem__(self, index: int) -> dict[str, Any]:
        return self.examples[index].as_dict()


def token_f1_metric(eval_prediction: Any) -> dict[str, float]:
    from sklearn.metrics import f1_score

    logits, labels = eval_prediction
    predictions = np.asarray(logits).argmax(axis=-1)
    labels = np.asarray(labels)
    mask = labels != -100
    if not mask.any():
        return {"token_f1_ad": 0.0}
    return {"token_f1_ad": float(f1_score(labels[mask], predictions[mask], pos_label=1, zero_division=0))}


def _load_config(path: str | Path) -> dict[str, Any]:
    import yaml

    payload = yaml.safe_load(Path(path).read_text(encoding="utf-8"))
    if not isinstance(payload, Mapping):
        raise ValueError(f"training config {path} must be a mapping")
    config = dict(payload)
    config.setdefault("seed", 42)
    return config


def build_weighted_trainer(
    model: Any,
    train_dataset: WindowDataset,
    eval_dataset: WindowDataset,
    weights: list[float],
    config: Mapping[str, Any],
    output_dir: str | Path,
    *,
    device: str = "mps",
    distill: bool = False,
):
    import torch
    from transformers import Trainer, TrainingArguments

    class WeightedTrainer(Trainer):
        # Trainer 5 computes the gradient norm twice per optimizer update.
        # That reduction can hang on MPS for this model even though forward,
        # backward, and AdamW are healthy.  Gradient clipping is not part of
        # the prescribed recipe, so leave it disabled and avoid the reduction.
        def _clip_grad_norm(self, model):
            return None

        def _get_grad_norm(self, model, grad_norm=None):
            return grad_norm

        def compute_loss(self, model, inputs, return_outputs=False, num_items_in_batch=None):
            labels = inputs.pop("labels")
            teacher_logits = inputs.pop("teacher_logits", None)
            outputs = model(**inputs)
            class_weights = torch.tensor(weights, dtype=outputs.logits.dtype, device=outputs.logits.device)
            if distill and teacher_logits is not None:
                from .distill import blended_token_loss

                loss = blended_token_loss(
                    outputs.logits,
                    teacher_logits.to(device=outputs.logits.device, dtype=outputs.logits.dtype),
                    labels,
                    class_weights,
                    temperature=float(config.get("distillTemperature", 2.0)),
                    alpha=float(config.get("distillAlpha", 0.5)),
                )
            else:
                loss = torch.nn.functional.cross_entropy(
                    outputs.logits.view(-1, 2), labels.view(-1),
                    weight=class_weights,
                    ignore_index=-100,
                )
            return (loss, outputs) if return_outputs else loss

    arguments = {
        "output_dir": str(output_dir),
        "learning_rate": float(config["learningRate"]),
        "per_device_train_batch_size": int(config["perDeviceBatch"]),
        "per_device_eval_batch_size": int(config.get("evalBatch", config["perDeviceBatch"])),
        "gradient_accumulation_steps": int(config["gradientAccumulation"]),
        "num_train_epochs": float(config["epochs"]),
        "weight_decay": float(config["weightDecay"]),
        "max_grad_norm": 0.0,
        # Transformers 5 defaults to fused AdamW, which falls back very
        # slowly on Apple's MPS backend.  Standard AdamW preserves the
        # configured optimization semantics and is portable across CPU/MPS.
        "optim": "adamw_torch",
        "save_strategy": "epoch",
        "logging_strategy": "epoch",
        # The per-step scalar isnan/isinf synchronization in Transformers 5
        # can block indefinitely on MPS; invalid losses still propagate and
        # fail evaluation, so this optional filter is unnecessary here.
        "logging_nan_inf_filter": False,
        "load_best_model_at_end": True,
        "metric_for_best_model": "token_f1_ad",
        "greater_is_better": True,
        "seed": int(config.get("seed", 42)),
        "fp16": False,
        "bf16": False,
        "report_to": [],
        "remove_unused_columns": False,
        "dataloader_pin_memory": False,
    }
    # Transformers 5 renamed evaluation_strategy and removed warmup_ratio.
    # Build the arguments against the installed signature so the project also
    # remains usable with the older 4.x releases allowed by pyproject.toml.
    parameters = inspect.signature(TrainingArguments).parameters
    if "evaluation_strategy" in parameters:
        arguments["evaluation_strategy"] = "epoch"
    elif "eval_strategy" in parameters:
        arguments["eval_strategy"] = "epoch"
    else:
        raise RuntimeError("installed Transformers has no evaluation strategy argument")
    warmup_ratio = float(config["warmupRatio"])
    if "warmup_ratio" in parameters:
        arguments["warmup_ratio"] = warmup_ratio
    elif "warmup_steps" in parameters:
        batches_per_epoch = max(
            1,
            math.ceil(len(train_dataset) / int(config["perDeviceBatch"])),
        )
        update_steps = max(1, math.ceil(batches_per_epoch / int(config["gradientAccumulation"])))
        arguments["warmup_steps"] = int(round(update_steps * float(config["epochs"]) * warmup_ratio))
    else:
        raise RuntimeError("installed Transformers has no warmup argument")
    training_args = TrainingArguments(**arguments)
    def collate(features: list[dict[str, Any]]) -> dict[str, Any]:
        result = {
            key: torch.tensor([feature[key] for feature in features], dtype=torch.long)
            for key in ("input_ids", "attention_mask", "labels")
        }
        if all("teacher_logits" in feature for feature in features):
            result["teacher_logits"] = torch.tensor(
                [feature["teacher_logits"] for feature in features], dtype=torch.float32
            )
        return result

    return WeightedTrainer(
        model=model,
        args=training_args,
        train_dataset=train_dataset,
        eval_dataset=eval_dataset,
        data_collator=collate,
        compute_metrics=token_f1_metric,
    )


def _collate_features(features: list[dict[str, Any]]) -> dict[str, Any]:
    """Collate fixed-shape token windows without an accelerator dependency."""
    import torch

    result = {
        key: torch.tensor([feature[key] for feature in features], dtype=torch.long)
        for key in ("input_ids", "attention_mask", "labels")
    }
    if all("teacher_logits" in feature for feature in features):
        result["teacher_logits"] = torch.tensor(
            [feature["teacher_logits"] for feature in features], dtype=torch.float32
        )
    return result


def _loss_and_logits(
    model: Any,
    batch: Mapping[str, Any],
    weights: Any,
    config: Mapping[str, Any],
    *,
    distill: bool,
) -> tuple[Any, Any]:
    import torch

    labels = batch["labels"]
    inputs = {
        key: value for key, value in batch.items()
        if key in ("input_ids", "attention_mask")
    }
    outputs = model(**inputs)
    if distill and "teacher_logits" in batch:
        from .distill import blended_token_loss

        loss = blended_token_loss(
            outputs.logits,
            batch["teacher_logits"].to(device=outputs.logits.device, dtype=outputs.logits.dtype),
            labels,
            weights.to(device=outputs.logits.device, dtype=outputs.logits.dtype),
            temperature=float(config.get("distillTemperature", 2.0)),
            alpha=float(config.get("distillAlpha", 0.5)),
        )
    else:
        loss = torch.nn.functional.cross_entropy(
            outputs.logits.reshape(-1, 2), labels.reshape(-1),
            weight=weights.to(device=outputs.logits.device, dtype=outputs.logits.dtype),
            ignore_index=-100,
        )
    return loss, outputs.logits


def _evaluate_model(
    model: Any,
    examples: list[TokenExample],
    weights: list[float],
    config: Mapping[str, Any],
    *,
    device: Any,
    batch_size: int,
) -> dict[str, Any]:
    """Evaluate without Trainer's accelerator synchronization machinery."""
    import torch
    from torch.utils.data import DataLoader

    model.eval()
    loader = DataLoader(
        WindowDataset(examples), batch_size=batch_size, shuffle=False,
        collate_fn=_collate_features, pin_memory=False,
    )
    weight_tensor = torch.tensor(weights, dtype=torch.float32, device=device)
    prediction_rows: list[np.ndarray] = []
    label_rows: list[np.ndarray] = []
    losses: list[float] = []
    with torch.no_grad():
        for raw_batch in loader:
            batch = {key: value.to(device) for key, value in raw_batch.items()}
            loss, logits = _loss_and_logits(
                model, batch, weight_tensor, config, distill=False,
            )
            losses.append(float(loss.detach().cpu().item()))
            prediction_rows.append(logits.detach().argmax(dim=-1).cpu().numpy())
            label_rows.append(batch["labels"].cpu().numpy())
    predictions = np.concatenate(prediction_rows, axis=0) if prediction_rows else np.empty((0, 0))
    labels = np.concatenate(label_rows, axis=0) if label_rows else np.empty((0, 0))
    from sklearn.metrics import f1_score

    mask = labels != -100
    token_f1 = (
        float(f1_score(labels[mask], predictions[mask], pos_label=1, zero_division=0))
        if mask.any() else 0.0
    )
    return {
        "eval_loss": float(sum(losses) / max(1, len(losses))),
        "eval_token_f1_ad": token_f1,
    }


def _cpu_tree(value: Any) -> Any:
    import torch

    if isinstance(value, torch.Tensor):
        return value.detach().cpu()
    if isinstance(value, dict):
        return {key: _cpu_tree(item) for key, item in value.items()}
    if isinstance(value, list):
        return [_cpu_tree(item) for item in value]
    if isinstance(value, tuple):
        return tuple(_cpu_tree(item) for item in value)
    return value


def _device_tree(value: Any, device: Any) -> Any:
    import torch

    if isinstance(value, torch.Tensor):
        return value.to(device)
    if isinstance(value, dict):
        return {key: _device_tree(item, device) for key, item in value.items()}
    if isinstance(value, list):
        return [_device_tree(item, device) for item in value]
    if isinstance(value, tuple):
        return tuple(_device_tree(item, device) for item in value)
    return value


def _save_loop_checkpoint(
    checkpoint_dir: Path,
    model: Any,
    optimizer: Any,
    scheduler: Any,
    state: Mapping[str, Any],
) -> None:
    import torch

    checkpoint_dir.mkdir(parents=True, exist_ok=True)
    torch.save(_cpu_tree(model.state_dict()), checkpoint_dir / "model_state.pt")
    torch.save(_cpu_tree(optimizer.state_dict()), checkpoint_dir / "optimizer_state.pt")
    torch.save(scheduler.state_dict(), checkpoint_dir / "scheduler_state.pt")
    (checkpoint_dir / "state.json").write_text(
        json.dumps(dict(state), indent=2, sort_keys=True) + "\n", encoding="utf-8"
    )


def _run_training_loop(
    model: Any,
    train_examples: list[TokenExample],
    dev_examples: list[TokenExample],
    weights: list[float],
    config: Mapping[str, Any],
    output_dir: Path,
    *,
    device: str,
    distill: bool,
) -> dict[str, Any]:
    """Train the HF model with a small deterministic loop.

    The generic HF Trainer performs accelerator-wide scalar and gradient
    reductions that intermittently block on this project's MPS/Torch build.
    This loop retains its model/loss/schedule semantics while keeping all
    synchronization points explicit and checkpointable.
    """
    import torch
    from torch.utils.data import DataLoader

    torch_device = torch.device(device)
    batch_size = int(config["perDeviceBatch"])
    accumulation = int(config["gradientAccumulation"])
    epochs = int(config["epochs"])
    if batch_size < 1 or accumulation < 1 or epochs < 1:
        raise ValueError("perDeviceBatch, gradientAccumulation, and epochs must be positive")
    loader_steps = math.ceil(len(train_examples) / batch_size)
    updates_per_epoch = max(1, math.ceil(loader_steps / accumulation))
    total_updates = updates_per_epoch * epochs
    warmup_steps = int(round(total_updates * float(config["warmupRatio"])))

    if device == "mps":
        # AdamW's MPS addcmul_ state update progressively stalls on this
        # Torch build. Adafactor is adaptive, keeps the same configured
        # learning rate/decay, and remains stable for long MPS runs.
        from transformers import Adafactor

        optimizer = Adafactor(
            model.parameters(), lr=float(config["learningRate"]),
            relative_step=False, scale_parameter=False, warmup_init=False,
            weight_decay=float(config["weightDecay"]), clip_threshold=1.0,
        )
        optimizer_name = "adafactor"
    else:
        optimizer = torch.optim.AdamW(
            model.parameters(), lr=float(config["learningRate"]),
            weight_decay=float(config["weightDecay"]),
        )
        optimizer_name = "adamw_torch"

    def schedule(step: int) -> float:
        if warmup_steps and step < warmup_steps:
            return float(step) / float(max(1, warmup_steps))
        return max(0.0, float(total_updates - step) / float(max(1, total_updates - warmup_steps)))

    scheduler = torch.optim.lr_scheduler.LambdaLR(optimizer, schedule)
    checkpoint_dir = output_dir / "checkpoint-latest"
    state_path = checkpoint_dir / "state.json"
    best_state_path = output_dir / "best_model_state.pt"
    start_epoch = 0
    best_metric = -1.0
    best_loss = float("inf")
    best_epoch = 0
    if state_path.exists():
        state = json.loads(state_path.read_text(encoding="utf-8"))
        model.load_state_dict(torch.load(checkpoint_dir / "model_state.pt", map_location="cpu"))
        optimizer.load_state_dict(torch.load(checkpoint_dir / "optimizer_state.pt", map_location="cpu"))
        scheduler.load_state_dict(torch.load(checkpoint_dir / "scheduler_state.pt", map_location="cpu"))
        optimizer.state = _device_tree(optimizer.state, torch_device)
        start_epoch = int(state.get("epoch", -1)) + 1
        best_metric = float(state.get("bestMetric", best_metric))
        best_loss = float(state.get("bestLoss", best_loss))
        best_epoch = int(state.get("bestEpoch", best_epoch))

    weight_tensor = torch.tensor(weights, dtype=torch.float32, device=torch_device)
    last_train_loss = 0.0
    for epoch in range(start_epoch, epochs):
        generator = torch.Generator().manual_seed(int(config.get("seed", 42)) + epoch)
        loader = DataLoader(
            WindowDataset(train_examples), batch_size=batch_size, shuffle=True,
            generator=generator, collate_fn=_collate_features, pin_memory=False,
        )
        model.train()
        optimizer.zero_grad(set_to_none=True)
        running_loss = 0.0
        batch_count = 0
        update_count = 0
        for batch_index, raw_batch in enumerate(loader):
            batch = {key: value.to(torch_device) for key, value in raw_batch.items()}
            loss, logits = _loss_and_logits(
                model, batch, weight_tensor, config, distill=distill,
            )
            (loss / accumulation).backward()
            running_loss += float(loss.detach().cpu().item())
            batch_count += 1
            is_update = (batch_index + 1) % accumulation == 0 or (batch_index + 1) == loader_steps
            if is_update:
                optimizer.step()
                scheduler.step()
                optimizer.zero_grad(set_to_none=True)
                update_count += 1
                if device == "mps" and torch.backends.mps.is_available():
                    # Keep MPS's asynchronous command queue from retaining
                    # completed autograd graphs across effective batches.
                    torch.mps.synchronize()
                    torch.mps.empty_cache()
                if update_count % 25 == 0:
                    print(
                        f"epoch {epoch + 1}/{epochs} update {update_count}/{updates_per_epoch}",
                        flush=True,
                    )
            del logits, loss, batch
        last_train_loss = running_loss / max(1, batch_count)
        metrics = _evaluate_model(
            model, dev_examples, weights, config, device=torch_device,
            batch_size=int(config.get("evalBatch", batch_size)),
        )
        metric = float(metrics["eval_token_f1_ad"])
        if metric > best_metric:
            best_metric = metric
            best_loss = float(metrics["eval_loss"])
            best_epoch = epoch
            torch.save(_cpu_tree(model.state_dict()), best_state_path)
        _save_loop_checkpoint(
            checkpoint_dir, model, optimizer, scheduler,
            {
                "epoch": epoch,
                "bestMetric": best_metric,
                "bestLoss": best_loss,
                "bestEpoch": best_epoch,
                "trainLoss": last_train_loss,
            },
        )
        print(
            f"epoch {epoch + 1}/{epochs}: train_loss={last_train_loss:.4f} "
            f"eval_loss={metrics['eval_loss']:.4f} eval_token_f1_ad={metric:.4f}",
            flush=True,
        )

    if best_state_path.exists():
        model.load_state_dict(torch.load(best_state_path, map_location="cpu"))
    return {
        "eval_loss": best_loss,
        "eval_token_f1_ad": best_metric,
        "train_loss": last_train_loss,
        "best_epoch": float(best_epoch),
        "global_steps": float(total_updates),
        "runtimeBatchSize": float(batch_size),
        "runtimeGradientAccumulation": float(accumulation),
        "optimizer": optimizer_name,
    }


def train(
    config_path: str | Path,
    project_root: str | Path,
    *,
    device: str = "mps",
    teacher_checkpoint: str | Path | None = None,
) -> dict[str, Any]:
    config = _load_config(config_path)
    root = Path(project_root).resolve()
    seed_everything(int(config.get("seed", 42)))
    from transformers import AutoModelForTokenClassification, AutoTokenizer

    base = str(config["base"])
    tokenizer = AutoTokenizer.from_pretrained(base)
    labels_manifest = Path(str(config.get("labelsManifest", "data/manifests/labels-v1.json")))
    if not labels_manifest.is_absolute():
        labels_manifest = root / labels_manifest
    split_manifest = config.get("splitsManifest")
    if split_manifest is not None:
        split_manifest = Path(str(split_manifest))
        if not split_manifest.is_absolute():
            split_manifest = root / split_manifest
    labels = load_labels(labels_manifest)
    train_episodes = load_manifest_episodes(root, "train", split_manifest=split_manifest)
    dev_episodes = load_manifest_episodes(root, "dev", split_manifest=split_manifest)
    is_v2 = labels_manifest.name == "labels-v2.json" or bool(config.get("v2", False))
    distill_enabled = teacher_checkpoint is not None or bool(config.get("distill", False))
    teacher_line_logits: dict[str, dict[int, tuple[float, float]]] | None = None
    if distill_enabled:
        selected_teacher = teacher_checkpoint or config.get("teacherCheckpoint")
        if not selected_teacher:
            raise ValueError("distillation is enabled but no teacher checkpoint was supplied")
        teacher_path = Path(selected_teacher)
        if not teacher_path.is_absolute():
            teacher_path = root / teacher_path
        if not teacher_path.exists():
            raise FileNotFoundError(f"teacher checkpoint not found: {teacher_path}")
        from .infer import load_tokenizer_and_model, predict_windows

        teacher_tokenizer, teacher_model = load_tokenizer_and_model(teacher_path, device=device)
        teacher_line_logits = {}
        training_metadata_path = teacher_path / "training.json"
        teacher_config = (
            json.loads(training_metadata_path.read_text(encoding="utf-8")).get("config", {})
            if training_metadata_path.exists()
            else {}
        )
        teacher_base = str(teacher_config.get("base", teacher_path)).casefold()
        teacher_window = int(teacher_config.get("windowTokens", 1024 if "modernbert" in teacher_base else 512))
        teacher_stride = int(teacher_config.get("strideTokens", teacher_window // 2))
        for episode in train_episodes:
            transcript = read_transcript(episode["transcript"], episode["slug"])
            _, probabilities = predict_windows(
                list(transcript.lines), teacher_tokenizer, teacher_model,
                max_tokens=teacher_window, stride=teacher_stride, device=device,
            )
            teacher_line_logits[episode["slug"]] = {
                int(line_index): (
                    float(np.log(max(1e-6, 1.0 - probability))),
                    float(np.log(max(1e-6, probability))),
                )
                for line_index, probability in probabilities.items()
            }
        del teacher_model
        if device == "mps":
            import torch

            if torch.backends.mps.is_available():
                torch.mps.empty_cache()
    kwargs: dict[str, Any] = {"num_labels": 2}
    if device == "mps":
        kwargs["attn_implementation"] = "sdpa"
    model = AutoModelForTokenClassification.from_pretrained(base, **kwargs)
    import torch

    if device == "mps" and not torch.backends.mps.is_available():
        raise RuntimeError("MPS requested but torch.backends.mps.is_available() is false")
    if device == "cuda" and not torch.cuda.is_available():
        raise RuntimeError("CUDA requested but torch.cuda.is_available() is false")
    model.to(torch.device(device))
    train_examples = build_examples(
        train_episodes, labels, tokenizer, max_tokens=int(config["windowTokens"]), stride=int(config["strideTokens"]),
        augment=bool(config.get("augment", False)), entity_path=root / "data/ground_truth/entity_accuracy.json",
        teacher_line_logits=teacher_line_logits,
    )
    dev_examples = build_examples(
        dev_episodes, labels, tokenizer, max_tokens=int(config["windowTokens"]), stride=int(config["strideTokens"]),
    )
    training_stats: dict[str, Any] | None = None
    if is_v2:
        novelty_manifest = config.get("noveltyManifest", "data/manifests/novelty-v2.json")
        novelty_path = Path(str(novelty_manifest))
        if not novelty_path.is_absolute():
            novelty_path = root / novelty_path
        # These are assertions rather than warnings: proceeding with a bad
        # projection or a lexical-only corpus recreates the v1 failure.
        training_stats = assert_v2_training_invariants(
            train_episodes,
            labels,
            train_examples,
            novelty_path=novelty_path,
        )
        print(
            "v2 training data: "
            f"positiveTokenRate={training_stats['positiveTokenRate']:.4%} "
            f"novelBlockShare={training_stats['novelBlockShare']:.4%}",
            flush=True,
        )
    weights = class_weights(train_examples, cap=float(config.get("classWeightCap", 5.0)))
    output_dir = root / "models" / str(config.get("name", Path(config_path).stem))
    output_dir.mkdir(parents=True, exist_ok=True)
    metrics = _run_training_loop(
        model, train_examples, dev_examples, weights, config, output_dir,
        device=device, distill=distill_enabled,
    )
    model.save_pretrained(output_dir)
    tokenizer.save_pretrained(output_dir)
    payload = {
        "config": {**config, **({"teacherCheckpoint": str(teacher_checkpoint)} if teacher_checkpoint else {})},
        "classWeights": weights,
        "trainWindows": len(train_examples),
        "devWindows": len(dev_examples),
        "labelsManifest": str(labels_manifest),
        "splitsManifest": str(split_manifest) if split_manifest else None,
        "dataContract": "v2" if is_v2 else "v1",
        "trainingDataStats": training_stats,
        "distillation": {"enabled": distill_enabled, "temperature": float(config.get("distillTemperature", 2.0)), "alpha": float(config.get("distillAlpha", 0.5))},
        "metrics": metrics,
    }
    sidecar = output_dir / "training.json"
    sidecar.write_text(json.dumps(payload, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    write_sidecar(sidecar, root, config)
    if Path(config_path).stem.startswith("minilm") and metrics.get("eval_token_f1_ad", 0.0) < 0.5:
        raise RuntimeError("MiniLM learnability gate failed (<0.5 ad-token F1); inspect projection/windowing/weights/silver labels before ModernBERT")
    return payload


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--project-root", default=".")
    parser.add_argument("--config", required=True)
    parser.add_argument("--device", choices=("mps", "cuda", "cpu"), default="mps")
    args = parser.parse_args()
    print(json.dumps(train(args.config, args.project_root, device=args.device), indent=2))


if __name__ == "__main__":
    main()
