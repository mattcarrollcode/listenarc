"""Freeze ModernBERT predictions, then grade the 32 original manual reviews.

Run from ``ad-detection-model`` after training::

    python -m text_ads.grade run --run runs/my-training-run --out runs/my-training-run/human32-grade

Required training run files: ``best-model.safetensors``, ``training-result.json``,
``config.json``, ``inputs.json``, and ``split-audit.json``. The default workflow
scores the eligible selection and calibration roles and creates calibration.json
before human32 inference. You can supply a prior frozen ``--calibration`` receipt;
it must bind the checkpoint, both manifests, the exact eligible development
IDs, training-only duration prior, and ``selected.config`` with every
DecodeConfig field.
This command never searches thresholds on human32. It fits the duration prior
only from eligible training annotations.

``freeze`` produces all 32 predictions, a train-only duration-prior receipt,
role membership, and an exclusive read-only candidate receipt. It does not open
manual reviews. ``evaluate`` rechecks that receipt and writes ``metrics.json``,
``per-episode.json``, ``per-ad.json``, and ``errors.md``. ``run`` performs both in that order. Output
folders must be new; an incomplete freeze must be investigated in its directory,
never overwritten. Supply ``--export-receipt`` together with ``--model-package``
to bind every Core ML export file; otherwise the receipt explicitly says no
export exists.

The original benchmark transcript is ``segments[].words[]`` with ``s/e/t``
keys, and ``audioDurationSec``. It is not the curated training transcript schema.
Reference audio is not loaded, re-downloaded, or re-transcribed. A grade made from
this PyTorch path is not a Core ML/device result. The fixed human32 benchmark was
historically exposed, so results are regression evidence, not a pristine holdout.

For app-path grading, ``shipping-run`` (or ``shipping-freeze`` followed by
``shipping-evaluate``) reads the harness's ``harness-receipt.json``, sibling
``complete.json`` and ``predictions.json``, and 32 hashed
``modernbert-swift-human32-prediction-v1`` receipts. The prediction array is
``{"episode_id": str, "transcript_sha256": str,
"spans": [{"start": sec, "end": sec}]}`` and is frozen before opening reviews.
The source candidate must bind an exported Core ML package.
"""

from __future__ import annotations

import argparse
from dataclasses import asdict, replace
import json
import math
import os
from pathlib import Path
import re

from .calibrate import calibrate, file_sha256, freeze_candidate, select_decoder
from .data import Episode, Word
from .decode import DecodeConfig, DurationPrior, Word as EvidenceWord, fit_duration_prior, semi_markov
from .evaluate import (_validated_prediction_spans, evaluate_frozen,
                       verify_frozen_artifacts, verify_shipping_evidence)


PACKAGE = Path(__file__).resolve().parents[1]
CODE_FILES = tuple(PACKAGE / "text_ads" / name for name in (
    "grade.py", "predict.py", "windows.py", "model.py", "decode.py",
    "calibrate.py", "evaluate.py", "data.py", "splits.py", "time_features.py"))


def _read(path: Path) -> dict:
    return json.loads(path.read_text(encoding="utf-8"))


def _write_once(path: Path, value) -> None:
    """Never replace a frozen artifact, even after an interrupted invocation."""
    path.parent.mkdir(parents=True, exist_ok=True)
    content = json.dumps(value, ensure_ascii=False, sort_keys=True, indent=2, allow_nan=False) + "\n"
    with path.open("x", encoding="utf-8") as stream:
        stream.write(content)
        stream.flush()
        os.fsync(stream.fileno())
    path.chmod(0o444)


def _checked(base: Path, descriptor: dict, prefix: str) -> Path:
    relative = Path(descriptor["path"])
    if relative.is_absolute() or ".." in relative.parts or not relative.parts or relative.parts[0] != prefix:
        raise ValueError("unsafe benchmark transcript path")
    path = base / relative
    if any((base / Path(*relative.parts[:i])).is_symlink() for i in range(1, len(relative.parts) + 1)):
        raise ValueError("symlink benchmark transcript path")
    if not path.is_file() or file_sha256(path) != descriptor["sha256"]:
        raise ValueError("changed benchmark transcript")
    return path


def benchmark_episode(row: dict, base: Path) -> Episode:
    """Input-only conversion. No review or source_record path is opened."""
    transcript = _read(_checked(base, row["files"]["transcript"], "transcripts"))
    duration = row["duration_seconds"]
    if not isinstance(duration, (int, float)) or not math.isfinite(duration) or duration <= 0:
        raise ValueError("invalid benchmark duration")
    if abs(transcript["audioDurationSec"] - duration) > 1e-5:
        raise ValueError("benchmark transcript duration mismatch")
    if transcript.get("segmentCount") != len(transcript["segments"]):
        raise ValueError("benchmark segment count mismatch")
    parts: list[str] = []
    words: list[Word] = []
    offset = 0
    previous_start = -1.0
    for segment_index, segment in enumerate(transcript["segments"]):
        if segment.get("index") != segment_index:
            raise ValueError("unordered benchmark segment")
        for word_index, raw in enumerate(segment["words"]):
            piece, start, end = raw["t"], raw["s"], raw["e"]
            if (not isinstance(piece, str) or not piece.strip()
                    or any(not isinstance(v, (int, float)) or isinstance(v, bool) or not math.isfinite(v)
                           for v in (start, end))
                    or not 0 <= start <= end <= duration + 1e-6 or start < previous_start):
                raise ValueError("invalid benchmark word")
            previous_start = start
            if words:
                parts.append(" ")
                offset += 1
            begin = offset
            parts.append(piece)
            offset += len(piece)
            word_id = f"{row['episode_id']}:s{segment_index}:w{word_index}"
            words.append(Word(word_id, len(words), piece, begin, offset, start, min(end, duration), 0, 0, 0))
    if not words:
        raise ValueError("empty benchmark transcript")
    return Episode(row["episode_id"], "benchmark", "".join(parts), tuple(words), duration)


def _preflight(root: Path, run: Path, calibration_path: Path | None,
               export_receipt: Path | None, model_package: Path | None = None):
    """Check immutable training/development identities before benchmark inference."""
    corpus_manifest = root / "text-corpus-v1" / "manifest.json"
    benchmark_manifest = root / "human32" / "manifest.json"
    training_inputs = run / "inputs.json"
    split_path = run / "split-audit.json"
    training_config = run / "config.json"
    training_result = run / "training-result.json"
    checkpoint = run / "best-model.safetensors"
    for path in (corpus_manifest, benchmark_manifest, training_inputs, split_path,
                 training_config, training_result, checkpoint):
        if not path.is_file():
            raise FileNotFoundError(path)
    if calibration_path is not None and not calibration_path.is_file():
        raise FileNotFoundError(calibration_path)
    benchmark_base = (root / "human32").resolve()
    for candidate in (run, calibration_path, export_receipt, model_package):
        if candidate is not None and (candidate.resolve() == benchmark_base or benchmark_base in candidate.resolve().parents):
            raise ValueError("model/development artifact points inside benchmark package")
    manifest = _read(benchmark_manifest)
    rows = manifest["records"]
    if (manifest.get("kind") != "listenarc_human32_benchmark"
            or manifest.get("training_allowed") is not False
            or manifest.get("calibration_allowed") is not False
            or manifest.get("label_authority") != "user_manual_reviews"
            or len(rows) != 32 or len({r["episode_id"] for r in rows}) != 32):
        raise ValueError("human32 manifest is not the frozen 32-episode benchmark")
    corpus = _read(corpus_manifest)
    corpus_ids = {r["episode_id"] for r in corpus["records"]}
    if (corpus.get("kind") != "listenarc_text_corpus" or len(corpus_ids) != 1000
            or len(corpus["records"]) != 1000 or corpus_ids & {r["episode_id"] for r in rows}):
        raise ValueError("training/benchmark corpus membership mismatch")
    def show_key(value):
        return " ".join(re.findall(r"[a-z0-9]+", value.casefold()))
    for field, train_values, benchmark_values in (
        ("show", {show_key(r["show"]) for r in corpus["records"]},
         {show_key(r["show"]) for r in rows}),
        ("audio", {r.get("audio_sha256") for r in corpus["records"]},
         {r.get("audio_sha256") for r in rows}),
        ("guid", {r.get("episode_guid") for r in corpus["records"]},
         {r.get("episode_guid") for r in rows}),
        ("feed", {r.get("source_metadata", {}).get("canonical_feed_url") for r in corpus["records"]},
         {r.get("feed_url") for r in rows})):
        if (train_values - {None, ""}) & (benchmark_values - {None, ""}):
            raise ValueError(f"training/benchmark {field} identity overlap")
    inputs = _read(training_inputs)
    if (inputs.get("kind") != "modernbert-train-v1"
            or inputs.get("corpus_manifest_sha256") != file_sha256(corpus_manifest)
            or inputs.get("benchmark_manifest_sha256") != file_sha256(benchmark_manifest)):
        raise ValueError("training input receipt differs from current manifests")
    split = _read(split_path)
    frozen = split.get("frozen_roles")
    eligible = split.get("eligible_roles")
    if not isinstance(frozen, dict) or set(frozen) != {"train", "selection", "calibration"} or not isinstance(eligible, dict):
        raise ValueError("missing frozen role audit")
    all_frozen = [eid for role in frozen for eid in frozen[role]]
    if len(all_frozen) != 1000 or set(all_frozen) != corpus_ids or len(set(all_frozen)) != 1000:
        raise ValueError("frozen roles do not cover corpus exactly")
    for role in frozen:
        if not set(eligible[role]) <= set(frozen[role]):
            raise ValueError("eligible role differs from frozen membership")
    if split.get("corpus_manifest_sha256") != file_sha256(corpus_manifest) or split.get("benchmark_manifest_sha256") != file_sha256(benchmark_manifest):
        raise ValueError("split audit identity mismatch")
    if inputs.get("eligible_roles") != eligible:
        raise ValueError("train input/role audit mismatch")
    result = _read(training_result)
    if result.get("checkpoint_sha256") != file_sha256(checkpoint) or result.get("best_epoch", 0) < 1:
        raise ValueError("best-model checkpoint differs from training result")
    config = _read(training_config)
    if not 8 <= config["max_length"] <= 8192 or not 0 <= config["overlap"] < config["max_length"] - 2:
        raise ValueError("invalid training window configuration")
    if config.get("train_limit") is not None or config.get("selection_limit") is not None:
        raise ValueError("debug-limited training/selection run cannot be final benchmark candidate")
    decoder = None
    if calibration_path is not None:
        calibration = _read(calibration_path)
        if calibration.get("stage") != "calibration" or not isinstance(calibration.get("selected"), dict):
            raise ValueError("development calibration receipt required")
        chosen = calibration["selected"].get("config")
        if not isinstance(chosen, dict) or set(chosen) != set(DecodeConfig.__dataclass_fields__):
            raise ValueError("complete frozen decoder config required")
        decoder = DecodeConfig(**chosen)
        if (calibration.get("benchmark_labels_used") is not False
                or calibration.get("selection_ids") != sorted(eligible["selection"])
                or calibration.get("calibration_ids") != sorted(eligible["calibration"])):
            raise ValueError("calibration role membership or benchmark isolation mismatch")
        for field, expected in (("checkpoint_sha256", file_sha256(checkpoint)),
                                ("corpus_manifest_sha256", file_sha256(corpus_manifest)),
                                ("benchmark_manifest_sha256", file_sha256(benchmark_manifest))):
            if calibration.get(field) != expected:
                raise ValueError(f"calibration {field} differs from candidate")
    export_files = None
    if (export_receipt is None) != (model_package is None):
        raise ValueError("Core ML export receipt and model package must be supplied together")
    if export_receipt is not None:
        if not export_receipt.is_file() or not model_package.is_dir():
            raise FileNotFoundError("Core ML export receipt or model package missing")
        exported = _read(export_receipt)
        export_files = exported.get("files")
        if (exported.get("kind") != "modernbert-coreml-export" or exported.get("smoke_only") is not False
                or exported.get("checkpoint_sha256") != file_sha256(checkpoint)
                or not isinstance(export_files, dict) or not export_files):
            raise ValueError("export is not bound to frozen trained checkpoint")
        if {p.relative_to(model_package).as_posix() for p in model_package.rglob("*") if p.is_file()} != set(export_files):
            raise ValueError("Core ML package file inventory differs from export")
        for relative, checksum in export_files.items():
            path = _checked(model_package, {"path": relative, "sha256": checksum}, Path(relative).parts[0])
            if not path.is_file():
                raise ValueError("Core ML export file missing")
    return {"rows": rows, "corpus_manifest": corpus_manifest, "benchmark_manifest": benchmark_manifest,
            "training_inputs": training_inputs, "split_path": split_path,
            "training_config": training_config, "training_result": training_result,
            "checkpoint": checkpoint, "frozen_roles": frozen, "eligible_roles": eligible,
            "decoder": decoder, "window": config, "export_receipt": export_receipt,
            "model_package": model_package, "export_files": export_files}


def _duration_prior(root: Path, frozen: dict) -> DurationPrior:
    """Fit once from eligible training finals. Human32 labels are never accessed."""
    base = root / "text-corpus-v1"
    manifest = _read(frozen["corpus_manifest"])
    by_id = {r["episode_id"]: r for r in manifest["records"]}
    benchmark_ids = {r["episode_id"] for r in frozen["rows"]}
    allowed = set(frozen["eligible_roles"]["train"])
    def rows():
        for eid in sorted(allowed):
            row = by_id[eid]
            transcript_path = _checked(base, row["files"]["transcript"], "transcripts")
            annotation_path = _checked(base, row["files"]["annotation"], "annotations")
            yield {"episode_id": eid, "role": "train", "quality_flags": row.get("quality_flags"),
                   "transcript": _read(transcript_path), "annotation": _read(annotation_path)}
    return fit_duration_prior(rows(), benchmark_ids=benchmark_ids, allowed_ids=allowed)


def _load_model(checkpoint: Path, tokenizer_path: Path, device: str):
    import torch
    from .model import load_checkpoint, load_tokenizer
    if device == "auto":
        device = "mps" if torch.backends.mps.is_available() else "cpu"
    if device not in {"cpu", "mps"} or device == "mps" and not torch.backends.mps.is_available():
        raise ValueError("unsupported device")
    tokenizer = load_tokenizer(tokenizer_path.parent)
    # The checkpoint's schema metadata selects text-only or timed; timed models
    # read each episode's asset duration and word starts as inputs.
    model = load_checkpoint(checkpoint, tokenizer_path.parent)
    return model.to(device).eval(), tokenizer, device


def _tokenizer_path() -> Path:
    from .model import cached_backbone_path
    return cached_backbone_path() / "tokenizer.json"


def _predict_episode(model, episode, tokenizer, **options):
    from .predict import predict_episode
    return predict_episode(model, episode, tokenizer, **options)


def _dense_words(episode: Episode, dense: dict) -> list[EvidenceWord]:
    if dense.get("episode_id") != episode.episode_id or len(dense.get("words", [])) != len(episode.words):
        raise ValueError("predictor omitted episode words")
    evidence = []
    for original, score in zip(episode.words, dense["words"]):
        if (score["id"], score["start"], score["end"]) != (original.id, original.start, original.end):
            raise ValueError("predictor changed word identity/timing")
        evidence.append(EvidenceWord(original.id, original.start, original.end,
            score["adness_logit"], score["start_logit"], score["end_logit"]))
    return evidence


def _development_example(root: Path, row: dict, role: str, model, tokenizer,
                         device: str, window: dict, predict=None) -> dict:
    """Read only a manifest-listed development pair for selection/calibration.

    ``predict(episode) -> dense`` replaces the ModernBERT predictor (the
    structure model grades through here too)."""
    base = root / "text-corpus-v1"
    transcript = _read(_checked(base, row["files"]["transcript"], "transcripts"))
    annotation = _read(_checked(base, row["files"]["annotation"], "annotations"))
    if (transcript.get("episode_id") != row["episode_id"] or annotation.get("episode_id") != row["episode_id"]
            or annotation.get("complete") is not True):
        raise ValueError("wrong or incomplete development pair")
    raw_words = [word for segment in transcript["segments"] for word in segment["words"]]
    by_id = {word["id"]: i for i, word in enumerate(raw_words)}
    if len(by_id) != len(raw_words) or not raw_words:
        raise ValueError("duplicate or missing development words")
    starts, ends, ads = set(), set(), []
    ad_indices = set()
    for span in annotation["ads"]:
        first, last = by_id[span["first_word_id"]], by_id[span["last_word_id"]]
        if first > last or first in starts or ad_indices & set(range(first, last + 1)):
            raise ValueError("overlapping development annotation")
        starts.add(first)
        ends.add(last)
        ad_indices.update(range(first, last + 1))
        ads.append({"start": raw_words[first]["start"], "end": raw_words[last]["end"]})
    parts, words, offset = [], [], 0
    for i, raw in enumerate(raw_words):
        if i:
            parts.append(" ")
            offset += 1
        begin = offset
        parts.append(raw["text"])
        offset += len(raw["text"])
        words.append(Word(raw["id"], i, raw["text"], begin, offset,
                          raw["start"], raw["end"], int(i in ad_indices),
                          int(i in starts), int(i in ends)))
    episode = Episode(row["episode_id"], role, "".join(parts), tuple(words), transcript["duration_seconds"])
    dense = predict(episode) if predict else _predict_episode(
        model, episode, tokenizer, device=device,
        max_length=window["max_length"], overlap=window["overlap"])
    return {"episode_id": episode.episode_id, "role": role, "words": _dense_words(episode, dense),
            "ads": ads, "duration_seconds": episode.duration_seconds}


def _development_calibration(root: Path, frozen: dict, prior: DurationPrior,
                             model, tokenizer, device: str, predict=None) -> dict:
    manifest = _read(frozen["corpus_manifest"])
    by_id = {r["episode_id"]: r for r in manifest["records"]}
    benchmark = _read(frozen["benchmark_manifest"])
    examples = {}
    for role in ("selection", "calibration"):
        ids = frozen["eligible_roles"][role]
        if not ids:
            raise ValueError(f"no eligible {role} episodes for calibration")
        examples[role] = [_development_example(root, by_id[eid], role, model, tokenizer,
                                               device, frozen["window"], predict) for eid in ids]
    # Fixed grid declared before any benchmark prediction or review access.
    selection_grid = (DecodeConfig(), replace(DecodeConfig(), boundary_weight=0.5))
    selected = select_decoder(examples["selection"], selection_grid, prior, benchmark,
                              allowed_ids=set(frozen["eligible_roles"]["selection"]))
    chosen = DecodeConfig(**selected["selected"]["config"])
    calibrated = calibrate(examples["calibration"], chosen, prior, benchmark,
                           allowed_ids=set(frozen["eligible_roles"]["calibration"]),
                           temperatures=(0.75, 1.0, 1.25), thresholds=(-0.5, 0.0, 0.5))
    calibrated.update({"selection": selected, "checkpoint_sha256": file_sha256(frozen["checkpoint"]),
                       "corpus_manifest_sha256": file_sha256(frozen["corpus_manifest"]),
                       "benchmark_manifest_sha256": file_sha256(frozen["benchmark_manifest"]),
                       "duration_prior": asdict(prior), "selection_ids": sorted(frozen["eligible_roles"]["selection"]),
                       "calibration_ids": sorted(frozen["eligible_roles"]["calibration"]),
                       "benchmark_labels_used": False})
    return calibrated


def freeze(*, root: Path, run: Path, calibration_path: Path | None = None, out: Path,
           export_receipt: Path | None = None, model_package: Path | None = None,
           device: str = "auto") -> Path:
    """Create all predictions and the exclusive receipt before any review read."""
    root, run, out = (Path(p).resolve() for p in (root, run, out))
    calibration_path = Path(calibration_path).resolve() if calibration_path is not None else None
    export_receipt = Path(export_receipt).resolve() if export_receipt is not None else None
    model_package = Path(model_package).resolve() if model_package is not None else None
    if out.exists():
        raise FileExistsError(f"grade output already exists: {out}")
    if out == root or root in out.parents or out == run:
        raise ValueError("grade output would overlap immutable input data or training run")
    frozen = _preflight(root, run, calibration_path, export_receipt, model_package)
    tokenizer_path = _tokenizer_path()
    if file_sha256(tokenizer_path) != _read(frozen["training_inputs"])["tokenizer_sha256"]:
        raise ValueError("tokenizer differs from training input receipt")
    prior = _duration_prior(root, frozen)
    if calibration_path is not None:
        calibration = _read(calibration_path)
        if calibration.get("duration_prior") != asdict(prior):
            raise ValueError("calibration duration prior differs from eligible training labels")
    model, tokenizer, actual_device = _load_model(frozen["checkpoint"], tokenizer_path, device)
    out.mkdir(parents=True, exist_ok=False)
    _write_once(out / "roles.json", {"roles": frozen["frozen_roles"],
                                      "eligible_roles": frozen["eligible_roles"]})
    _write_once(out / "duration-prior.json", {"kind": "train-only-duration-prior",
                                                 "prior": asdict(prior),
                                                 "training_ids": sorted(frozen["eligible_roles"]["train"]),
                                                 "corpus_manifest_sha256": file_sha256(frozen["corpus_manifest"])})
    if calibration_path is None:
        calibration_path = out / "calibration.json"
        _write_once(calibration_path, _development_calibration(root, frozen, prior,
                                                                model, tokenizer, actual_device))
        frozen["decoder"] = DecodeConfig(**_read(calibration_path)["selected"]["config"])
    if export_receipt is None:
        export_receipt = out / "export-status.json"
        _write_once(export_receipt, {"kind": "modernbert-export-status", "status": "not_exported",
                                     "evaluation_path": "PyTorch", "checkpoint_sha256": file_sha256(frozen["checkpoint"])})
    predictions = []
    benchmark_base = root / "human32"
    for row in sorted(frozen["rows"], key=lambda item: item["episode_id"]):
        episode = benchmark_episode(row, benchmark_base)
        dense = _predict_episode(model, episode, tokenizer, device=actual_device,
                                max_length=frozen["window"]["max_length"],
                                overlap=frozen["window"]["overlap"])
        evidence = _dense_words(episode, dense)
        intervals = semi_markov(evidence, prior, frozen["decoder"])
        predictions.append({"episode_id": episode.episode_id,
                            "transcript_sha256": row["files"]["transcript"]["sha256"],
                            "spans": [{"start": span.start, "end": span.end} for span in intervals]})
    _write_once(out / "predictions.json", predictions)
    receipt = freeze_candidate(checkpoint=frozen["checkpoint"], tokenizer=tokenizer_path,
        export=export_receipt, corpus_manifest=frozen["corpus_manifest"],
        benchmark_manifest=frozen["benchmark_manifest"], role_receipt=out / "roles.json",
        calibration_receipt=calibration_path, decoder_config=frozen["decoder"],
        code_files=CODE_FILES, predictions=out / "predictions.json",
        prediction_ids=[item["episode_id"] for item in predictions])
    receipt["inputs"].update({name: {"path": str(path), "sha256": file_sha256(path)} for name, path in {
        "training_inputs": frozen["training_inputs"], "split_audit": frozen["split_path"],
        "training_config": frozen["training_config"], "training_result": frozen["training_result"],
        "duration_prior": out / "duration-prior.json"}.items()})
    receipt["inference"] = {"path": "PyTorch", "device": actual_device,
                            "max_length": frozen["window"]["max_length"],
                            "overlap": frozen["window"]["overlap"],
                            "manual_reviews_opened_before_freeze": False}
    if model_package is not None:
        receipt["model_package"] = {"path": str(model_package), "files": frozen["export_files"]}
    _write_once(out / "candidate-receipt.json", receipt)
    return out / "candidate-receipt.json"


def grade(receipt_path: Path, *, root: Path, out: Path, bootstrap_samples: int = 1000) -> dict:
    """Read manual labels only through evaluate_frozen after receipt verification."""
    receipt_path, root, out = (Path(p).resolve() for p in (receipt_path, root, out))
    if out != receipt_path.parent:
        raise ValueError("evaluation output must be the frozen candidate directory")
    if any((out / name).exists() for name in ("metrics.json", "per-episode.json", "per-ad.json", "errors.md")):
        raise FileExistsError("candidate has already been graded; reports are immutable")
    return evaluate_frozen(receipt_path, root / "human32", root / "text-corpus-v1" / "manifest.json",
                           output_dir=out, bootstrap_samples=bootstrap_samples)


def freeze_shipping(*, root: Path, candidate_receipt: Path, harness_receipt: Path,
                    out: Path) -> Path:
    """Snapshot 32 app predictions and verify their provenance before review access."""
    root, candidate_receipt, harness_receipt, out = (
        Path(p).resolve() for p in (root, candidate_receipt, harness_receipt, out))
    benchmark = root / "human32"
    if out.exists():
        raise FileExistsError(f"shipping grade output already exists: {out}")
    if out == root or root in out.parents or out == candidate_receipt.parent:
        raise ValueError("shipping output overlaps immutable inputs")
    for source_path in (candidate_receipt, harness_receipt):
        if source_path == benchmark or benchmark in source_path.parents:
            raise ValueError("shipping input points inside benchmark package")
    source = _read(candidate_receipt)
    for name, binding in source.get("inputs", {}).items():
        source_file = Path(binding["path"]).resolve()
        if name != "benchmark_manifest" and (source_file == benchmark or benchmark in source_file.parents):
            raise ValueError("source candidate input points inside benchmark package")
    verify_frozen_artifacts(source)
    if not source.get("model_package") or source.get("inference", {}).get("path") != "PyTorch":
        raise ValueError("shipping source must be frozen exported PyTorch candidate")
    if (Path(source["inputs"]["benchmark_manifest"]["path"]).resolve() != benchmark / "manifest.json"
            or Path(source["inputs"]["corpus_manifest"]["path"]).resolve() != root / "text-corpus-v1" / "manifest.json"):
        raise ValueError("shipping source uses different corpus or benchmark")
    rows = _read(benchmark / "manifest.json")["records"]
    ids = {row["episode_id"] for row in rows}
    if len(rows) != 32 or len(ids) != 32 or set(source.get("prediction_ids", [])) != ids:
        raise ValueError("shipping requires complete human32 membership")
    harness = _read(harness_receipt)
    complete_path = harness_receipt.parent / "complete.json"
    predictions_path = harness_receipt.parent / "predictions.json"
    for path in (complete_path, predictions_path):
        if path.resolve() == benchmark or benchmark in path.resolve().parents:
            raise ValueError("shipping input points inside benchmark package")
    complete = _read(complete_path)
    episode_hashes = complete.get("episode_sha256")
    predictions = _read(predictions_path)
    if (harness.get("kind") != "listenarc-swift-coreml-human32-preview-v1"
            or harness.get("schema_version") != 1
            or harness.get("source_candidate_receipt_sha256") != file_sha256(candidate_receipt)
            or harness.get("predictions_sha256") != file_sha256(predictions_path)
            or complete.get("schema") != "modernbert-swift-human32-complete-v1"
            or complete.get("source_candidate_receipt_sha256") != file_sha256(candidate_receipt)
            or complete.get("artifact_digest") != harness.get("artifact_digest")
            or not isinstance(episode_hashes, dict) or set(episode_hashes) != ids
            or not isinstance(predictions, list) or len(predictions) != 32):
        raise ValueError("incomplete or unbound shipping harness receipt")
    by_id = {}
    for prediction in predictions:
        if not isinstance(prediction, dict) or set(prediction) != {"episode_id", "transcript_sha256", "spans"}:
            raise ValueError("shipping prediction contains unexpected fields or labels")
        eid = prediction["episode_id"]
        if eid not in ids or eid in by_id:
            raise ValueError("duplicate or foreign shipping prediction")
        by_id[eid] = prediction
    entries = harness.get("episodes")
    if not isinstance(entries, list) or len(entries) != 32 or {e.get("episode_id") for e in entries} != ids:
        raise ValueError("incomplete Swift episode receipt list")
    originals = {}
    for entry in entries:
        eid = entry["episode_id"]
        path = Path(entry["path"]).resolve()
        row = next(row for row in rows if row["episode_id"] == eid)
        if path.resolve() == benchmark or benchmark in path.resolve().parents or file_sha256(path) != episode_hashes[eid]:
            raise ValueError("invalid or changed Swift episode receipt")
        if entry.get("sha256") != episode_hashes[eid]:
            raise ValueError("Swift episode hash list differs from complete receipt")
        swift = _read(path)
        if swift.get("schema") != "modernbert-swift-human32-prediction-v1" or swift.get("episode_id") != eid:
            raise ValueError("invalid Swift episode receipt")
        intervals = swift.get("prediction", {}).get("intervals")
        if not isinstance(intervals, list):
            raise ValueError("Swift intervals missing")
        prediction = by_id[eid]
        if prediction["transcript_sha256"] != row["files"]["transcript"]["sha256"]:
            raise ValueError("shipping transcript hash mismatch")
        _validated_prediction_spans(prediction, row["duration_seconds"])
        originals[eid] = path
    out.mkdir(parents=True, exist_ok=False)

    def snapshot(source_path: Path, destination: Path) -> None:
        destination.parent.mkdir(parents=True, exist_ok=True)
        with destination.open("xb") as stream:
            stream.write(source_path.read_bytes())
            stream.flush()
            os.fsync(stream.fileno())
        destination.chmod(0o444)

    frozen_predictions = out / "predictions.json"
    snapshot(predictions_path, frozen_predictions)
    frozen_episodes = {}
    for eid, original in originals.items():
        frozen_path = out / "swift-episodes" / f"{eid}.json"
        snapshot(original, frozen_path)
        frozen_episodes[eid] = {"path": str(frozen_path), "sha256": file_sha256(frozen_path)}
    harness_path = out / "harness-receipt.json"
    snapshot(harness_receipt, harness_path)
    complete_copy = out / "complete.json"
    snapshot(complete_path, complete_copy)
    first = _read(out / "swift-episodes" / f"{predictions[0]['episode_id']}.json")
    identity = [first.get("configuration_sha256")]
    receipt = json.loads(json.dumps(source))
    receipt["inputs"]["predictions"] = {"path": str(frozen_predictions), "sha256": file_sha256(frozen_predictions)}
    receipt["inputs"]["source_candidate_receipt"] = {"path": str(candidate_receipt),
                                                       "sha256": file_sha256(candidate_receipt)}
    receipt["inputs"]["harness_receipt"] = {"path": str(harness_path), "sha256": file_sha256(harness_path)}
    receipt["inputs"]["complete_receipt"] = {"path": str(complete_copy), "sha256": file_sha256(complete_copy)}
    receipt["inference"] = {"path": "Swift/CoreML", "manual_reviews_opened_before_freeze": False}
    receipt["shipping"] = {"artifact_digest": harness.get("artifact_digest"),
                           "swift_identity": identity, "model_sha256": first.get("model_sha256"),
                           "device": harness.get("device"), "episodes": frozen_episodes}
    receipt["code"] = {str(path): file_sha256(path) for path in CODE_FILES}
    verify_frozen_artifacts(receipt)
    verify_shipping_evidence(receipt, rows, predictions)
    path = out / "candidate-receipt.json"
    _write_once(path, receipt)
    return path


def main(argv=None) -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("command", choices=("freeze", "evaluate", "run", "shipping-freeze", "shipping-evaluate", "shipping-run"))
    parser.add_argument("--root", type=Path, default=PACKAGE / "data",
                        help="directory containing text-corpus-v1 and human32")
    parser.add_argument("--run", type=Path, help="training run with best-model.safetensors")
    parser.add_argument("--calibration", type=Path, help="optional existing development calibration JSON")
    parser.add_argument("--export-receipt", type=Path,
                        help="optional Core ML export receipt; otherwise record PyTorch-only grading")
    parser.add_argument("--model-package", type=Path,
                        help="Core ML .mlpackage directory paired with --export-receipt")
    parser.add_argument("--out", type=Path, required=True, help="new grade directory")
    parser.add_argument("--receipt", type=Path, help="candidate-receipt.json for evaluate")
    parser.add_argument("--candidate-receipt", type=Path, help="frozen exported Python candidate for shipping inference")
    parser.add_argument("--harness-receipt", type=Path, help="Swift harness-receipt.json")
    parser.add_argument("--device", choices=("auto", "cpu", "mps"), default="auto")
    parser.add_argument("--bootstrap-samples", type=int, default=1000)
    args = parser.parse_args(argv)
    if args.command in {"shipping-freeze", "shipping-run"}:
        if args.candidate_receipt is None or args.harness_receipt is None or args.receipt or args.run:
            parser.error("shipping freeze/run require --candidate-receipt and --harness-receipt")
        receipt = freeze_shipping(root=args.root, candidate_receipt=args.candidate_receipt,
                                  harness_receipt=args.harness_receipt, out=args.out)
        if args.command == "shipping-freeze":
            print(json.dumps({"receipt": str(receipt), "predictions_frozen": 32}, sort_keys=True))
            return 0
    elif args.command in {"freeze", "run"}:
        if args.run is None or args.receipt is not None:
            parser.error("freeze/run require --run, without --receipt")
        receipt = freeze(root=args.root, run=args.run, calibration_path=args.calibration,
                         out=args.out, export_receipt=args.export_receipt,
                         model_package=args.model_package, device=args.device)
        if args.command == "freeze":
            print(json.dumps({"receipt": str(receipt), "predictions_frozen": 32}, sort_keys=True))
            return 0
    else:
        if args.receipt is None or args.run is not None or args.calibration is not None:
            parser.error("evaluate requires --receipt and no --run/--calibration")
        receipt = args.receipt
    result = grade(receipt, root=args.root, out=args.out, bootstrap_samples=args.bootstrap_samples)
    print(json.dumps({"receipt": str(receipt), "evaluation_complete": result["evaluation_complete"],
                      "benchmark_qualified": result["benchmark_qualified"],
                      "release_qualified": result["release_qualified"],
                      "metrics": str(Path(args.out).resolve() / "metrics.json")}, sort_keys=True))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
