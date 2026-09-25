"""Development-only decoder selection and calibration.

Examples must carry an explicit frozen role and episode ID. Fitting APIs reject
the benchmark manifest membership even if a caller lies about the role.
"""

from dataclasses import asdict, replace
import hashlib
import json
import math
from pathlib import Path

from .decode import DecodeConfig, semi_markov


def _ids(manifest):
    if manifest.get("kind") != "listenarc_human32_benchmark" or manifest.get("training_allowed") is not False:
        raise ValueError("invalid benchmark exclusion manifest")
    return {row["episode_id"] for row in manifest["records"]}


def assert_role(examples, role, benchmark_manifest, *, allowed_ids=None):
    """Call before reading example annotations, including in nested searches."""
    reserved = _ids(benchmark_manifest)
    if allowed_ids is None:
        raise ValueError("frozen role membership required")
    allowed_ids = set(allowed_ids)
    if role not in {"selection", "calibration"} or not allowed_ids or allowed_ids & reserved:
        raise ValueError("invalid or benchmark-contaminated development role")
    examples = tuple(examples)
    if not examples:
        raise ValueError("empty development role")
    seen = set()
    for item in examples:
        eid = item["episode_id"]
        if eid in reserved or item.get("benchmark") or item.get("role") != role:
            raise ValueError("benchmark or wrong-role example offered to fitting")
        if eid not in allowed_ids:
            raise ValueError("episode absent from frozen role membership")
        if eid in seen:
            raise ValueError("duplicate development episode")
        seen.add(eid)
    if seen != allowed_ids:
        raise ValueError("development role was only partially evaluated")
    return examples


def _union(intervals):
    merged = []
    for start, end in sorted(intervals):
        if not 0 <= start <= end or not all(math.isfinite(x) for x in (start, end)):
            raise ValueError("invalid interval")
        if merged and start <= merged[-1][1]:
            merged[-1] = (merged[-1][0], max(end, merged[-1][1]))
        else:
            merged.append((start, end))
    return merged


def _length(intervals):
    return sum(b - a for a, b in intervals)


def _intersection(a, b):
    i = j = 0
    total = 0.0
    while i < len(a) and j < len(b):
        total += max(0.0, min(a[i][1], b[j][1]) - max(a[i][0], b[j][0]))
        if a[i][1] <= b[j][1]:
            i += 1
        else:
            j += 1
    return total


def development_score(examples, config, prior):
    ad = hit = false = content = complete = total_ads = 0.0
    for item in examples:
        truth = _union((s["start"], s["end"]) for s in item["ads"])
        predicted = _union((s.start, s.end) for s in semi_markov(item["words"], prior, config))
        duration = item["duration_seconds"]
        if not math.isfinite(duration) or duration <= 0 or any(b > duration for _, b in truth + predicted):
            raise ValueError("interval outside episode")
        overlap = _intersection(truth, predicted)
        ad += _length(truth)
        hit += overlap
        false += _length(predicted) - overlap
        content += duration - _length(truth)
        for span in item["ads"]:
            total_ads += 1
            if _intersection(_union([(span["start"], span["end"])]), predicted) >= span["end"] - span["start"] - 1e-6:
                complete += 1
    return {"ad_time_recall": hit / ad if ad else None,
            "content_loss_fraction": false / content if content else None,
            "complete_ad_rate": complete / total_ads if total_ads else None,
            "ad_seconds": ad, "content_seconds": content}


def _rank(score, constraint):
    # A safe candidate outranks every unsafe candidate. No ad truth => no success.
    safe = score["ad_time_recall"] is not None and score["content_loss_fraction"] is not None and score["content_loss_fraction"] <= constraint
    return (safe, score["ad_time_recall"] if score["ad_time_recall"] is not None else -1,
            score["complete_ad_rate"] if score["complete_ad_rate"] is not None else -1,
            -(score["content_loss_fraction"] if score["content_loss_fraction"] is not None else math.inf))


def select_decoder(examples, grid, prior, benchmark_manifest, *, allowed_ids=None, content_loss_limit=0.0005):
    examples = assert_role(examples, "selection", benchmark_manifest, allowed_ids=allowed_ids)
    grid = tuple(grid)
    if not grid or any(not isinstance(c, DecodeConfig) for c in grid):
        raise ValueError("predeclared DecodeConfig grid required")
    trials = [{"config": asdict(c), "score": development_score(examples, c, prior)} for c in grid]
    index = max(range(len(trials)), key=lambda i: (_rank(trials[i]["score"], content_loss_limit), -i))
    return {"stage": "selection", "selected": trials[index], "trials": trials,
            "safety_constraint_met": _rank(trials[index]["score"], content_loss_limit)[0]}


def calibrate(examples, selected_config, prior, benchmark_manifest, *, allowed_ids=None,
              temperatures=(0.75, 1.0, 1.25), thresholds=(-0.5, 0.0, 0.5),
              bounded_grid=None, content_loss_limit=0.0005):
    examples = assert_role(examples, "calibration", benchmark_manifest, allowed_ids=allowed_ids)
    if not isinstance(selected_config, DecodeConfig):
        raise ValueError("selection configuration required")
    structural = tuple(bounded_grid) if bounded_grid is not None else (selected_config,)
    if not structural or any(not isinstance(c, DecodeConfig) for c in structural):
        raise ValueError("invalid bounded decoder grid")
    configs = []
    for base in structural:
        for temperature in temperatures:
            for threshold in thresholds:
                if not math.isfinite(temperature) or temperature <= 0 or not math.isfinite(threshold):
                    raise ValueError("invalid calibration grid")
                configs.append(replace(base, temperature=temperature, threshold=threshold))
    trials = [{"config": asdict(c), "score": development_score(examples, c, prior)} for c in configs]
    index = max(range(len(trials)), key=lambda i: (_rank(trials[i]["score"], content_loss_limit), -i))
    return {"stage": "calibration", "selected": trials[index], "trials": trials,
            "safety_constraint_met": _rank(trials[index]["score"], content_loss_limit)[0]}


def file_sha256(path):
    h = hashlib.sha256()
    with Path(path).open("rb") as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b""):
            h.update(block)
    return h.hexdigest()


def freeze_candidate(*, checkpoint, tokenizer, export, corpus_manifest, benchmark_manifest,
                     role_receipt, calibration_receipt, decoder_config, code_files,
                     predictions, prediction_ids):
    """Create a receipt *after* all predictions exist and *before* label access.

    The caller persists this JSON unchanged. External signing/timestamps can add
    audit evidence; hashes alone cannot establish historical chronology.
    """
    if not isinstance(decoder_config, DecodeConfig):
        raise ValueError("decoder configuration required")
    if not isinstance(prediction_ids, (list, tuple)) or len(prediction_ids) != len(set(prediction_ids)):
        raise ValueError("duplicate prediction ID")
    manifest = json.loads(Path(benchmark_manifest).read_text())
    if set(prediction_ids) != _ids(manifest):
        raise ValueError("predictions must cover the entire benchmark")
    benchmark_root = Path(benchmark_manifest).resolve().parent
    prediction_path = Path(predictions).resolve()
    if prediction_path == benchmark_root or benchmark_root in prediction_path.parents:
        raise ValueError("prediction artifact overlaps immutable benchmark")
    prediction_rows = json.loads(Path(predictions).read_text(encoding="utf-8"))
    if (not isinstance(prediction_rows, list) or len(prediction_rows) != len(prediction_ids)
            or any(not isinstance(row, dict) or set(row) != {"episode_id", "transcript_sha256", "spans"}
                   for row in prediction_rows)
            or {row["episode_id"] for row in prediction_rows} != set(prediction_ids)):
        raise ValueError("prediction artifact is incomplete or contains labels")
    if any(not isinstance(row["spans"], list)
           or any(not isinstance(span, dict) or set(span) != {"start", "end"}
                  for span in row["spans"]) for row in prediction_rows):
        raise ValueError("prediction spans contain unexpected fields or labels")
    transcript_hashes = {row["episode_id"]: row["files"]["transcript"]["sha256"]
                         for row in manifest["records"]}
    if any(row["transcript_sha256"] != transcript_hashes[row["episode_id"]]
           for row in prediction_rows):
        raise ValueError("prediction transcript binding mismatch")
    inputs = {name: {"path": str(path), "sha256": file_sha256(path)} for name, path in {
        "checkpoint": checkpoint, "tokenizer": tokenizer, "export": export,
        "corpus_manifest": corpus_manifest, "benchmark_manifest": benchmark_manifest,
        "role_receipt": role_receipt, "calibration_receipt": calibration_receipt,
        "predictions": predictions}.items()}
    return {"schema_version": 1, "frozen": True, "historically_exposed": True,
            "prediction_ids": sorted(prediction_ids), "inputs": inputs,
            "code": {str(path): file_sha256(path) for path in code_files},
            "decoder_config": asdict(decoder_config)}
