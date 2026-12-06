"""Frozen, interval-based evaluation of user-reviewed human32 episodes.

Prediction bytes and every benchmark transcript are verified before any review is
opened. Original manual reviews are the sole truth; source_record labels are never
read. This benchmark is historically exposed and cannot become a fresh holdout.
"""

from collections import defaultdict
import json
import math
from pathlib import Path
import random
import re
import statistics

from .calibrate import _intersection, _length, _union, file_sha256
from .package import swift_resource_sha256


# Release gates, set September 30, 2026 just below the shipped timing-v1 model's
# human32 grade (results/timing-v1-final/human32-grade): a new model must do at
# least as well as the one users already have.
TARGETS = {"ad_time_recall": (0.90, ">="), "content_loss_fraction": (0.003, "<="),
           "complete_break_rate": (0.07, ">="), "false_skip_events_per_hour": (0.30, "<="),
           "residual_ad_fraction": (0.10, "<="), "start_error_p95": (20.0, "<="),
           "end_error_p95": (13.0, "<=")}
EPSILON = 1e-6


def _read(path):
    return json.loads(Path(path).read_text(encoding="utf-8"))


def _safe_file(base, descriptor):
    relative = Path(descriptor["path"])
    if relative.is_absolute() or ".." in relative.parts or not relative.parts:
        raise ValueError("unsafe benchmark file path")
    path = base / relative
    if any((base / Path(*relative.parts[:i])).is_symlink() for i in range(1, len(relative.parts) + 1)) or not path.is_file() or file_sha256(path) != descriptor["sha256"]:
        raise ValueError(f"missing or changed benchmark file: {relative}")
    return path


def _validated_prediction_spans(row, duration):
    spans = []
    previous_end = -1.0
    for span in row["spans"]:
        if not isinstance(span, dict) or set(span) != {"start", "end"}:
            raise ValueError("prediction span contains unexpected fields or labels")
        start, end = span["start"], span["end"]
        if any(not isinstance(x, (int, float)) or isinstance(x, bool) or not math.isfinite(x) for x in (start, end)):
            raise ValueError("nonfinite predicted interval")
        if start < 0 or end <= start or end > duration + EPSILON or start < previous_end - EPSILON:
            raise ValueError("invalid or overlapping prediction")
        spans.append((max(0.0, start), min(duration, end)))
        previous_end = end
    return spans


def _percentile(values, q):
    if not values:
        return None
    ordered = sorted(values)
    point = (len(ordered) - 1) * q
    low = math.floor(point)
    return ordered[low] + (ordered[math.ceil(point)] - ordered[low]) * (point - low)


def _matching(truth, predicted):
    """Chronological one-to-one match maximizing matched events, then overlap."""
    order = sorted(range(len(truth)), key=lambda i: (truth[i]["start"], truth[i]["end"], i))
    n, m = len(order), len(predicted)
    # The intervals are ordered and nonoverlapping within each sequence. This
    # dynamic program avoids greedy matches hiding an otherwise matchable ad.
    dp = [[(0, 0.0) for _ in range(m + 1)] for _ in range(n + 1)]
    choice = [[None for _ in range(m + 1)] for _ in range(n + 1)]
    for i in range(1, n + 1):
        for j in range(1, m + 1):
            best, action = dp[i - 1][j], "truth"
            if dp[i][j - 1] > best:
                best, action = dp[i][j - 1], "prediction"
            ad = truth[order[i - 1]]
            start, end = predicted[j - 1]
            overlap = max(0.0, min(ad["end"], end) - max(ad["start"], start))
            if overlap > 0:
                candidate = (dp[i - 1][j - 1][0] + 1, dp[i - 1][j - 1][1] + overlap)
                if candidate > best:
                    best, action = candidate, "match"
            dp[i][j], choice[i][j] = best, action
    pairs = []
    i, j = n, m
    while i and j:
        action = choice[i][j]
        if action == "match":
            pairs.append((order[i - 1], j - 1))
            i -= 1
            j -= 1
        elif action == "truth":
            i -= 1
        else:
            j -= 1
    pairs.reverse()
    return pairs, n - len(pairs), m - len(pairs)


def _episode(row, prediction, review):
    duration = row["duration_seconds"]
    if review.get("episode_id") != row["episode_id"] or review.get("complete") is not True or review.get("audio_reviewed") is not True:
        raise ValueError("incomplete or wrong manual review")
    if review.get("audio_sha256") != row["audio_sha256"] or review.get("transcript_sha256") != row["files"]["transcript"]["sha256"]:
        raise ValueError("manual review/media binding mismatch")
    ranges = review.get("reviewed_ranges", [])
    if _union((item[0], item[1]) for item in ranges) != [(0.0, duration)]:
        raise ValueError("manual review does not cover full episode")
    truth = review["spans"]
    truth_ids = set()
    previous_end = -1.0
    for ad in truth:
        if any(not isinstance(ad.get(k), (int, float)) or isinstance(ad.get(k), bool) or not math.isfinite(ad[k]) for k in ("start", "end")):
            raise ValueError("invalid manual interval")
        if (not isinstance(ad.get("id"), str) or not ad["id"]
                or not 0 <= ad["start"] < ad["end"] <= duration + EPSILON
                or ad["start"] < previous_end - EPSILON or ad["id"] in truth_ids):
            raise ValueError("duplicate or invalid manual ad")
        truth_ids.add(ad["id"])
        previous_end = ad["end"]
    predicted = _validated_prediction_spans(prediction, duration)
    truth_union = _union((ad["start"], ad["end"]) for ad in truth)
    pred_union = _union(predicted)
    ad_seconds = _length(truth_union)
    hit = _intersection(truth_union, pred_union)
    skipped = _length(pred_union)
    comparisons = []
    for ad in truth:
        covered = _intersection([(ad["start"], ad["end"])], pred_union)
        length = ad["end"] - ad["start"]
        fragments = sum(max(0.0, min(ad["end"], b) - max(ad["start"], a)) > 0 for a, b in predicted)
        comparisons.append({"episode_id": row["episode_id"], "ad_id": ad.get("id"),
                            "break_id": ad.get("break_id"), "category": ad.get("category"),
                            "creative_id": ad.get("creative_id"), "dynamic": ad.get("dynamically_inserted"),
                            "start": ad["start"], "end": ad["end"], "seconds": length,
                            "covered_seconds": covered, "recall": covered / length,
                            "complete": covered >= length - EPSILON,
                            "covered_95_percent": covered >= 0.95 * length - EPSILON,
                            "fragments": fragments, "missed": fragments == 0})
    pairs, unmatched_truth, unmatched_prediction = _matching(truth, predicted)
    matched_truth = {i: j for i, j in pairs}
    matched_predictions = {j for _, j in pairs}
    for i, comparison in enumerate(comparisons):
        j = matched_truth.get(i)
        comparison["matched_prediction_index"] = j
        comparison["matched_prediction"] = ({"start": predicted[j][0], "end": predicted[j][1]}
                                             if j is not None else None)
        comparison["matched_prediction_precision"] = (
            max(0.0, min(truth[i]["end"], predicted[j][1]) - max(truth[i]["start"], predicted[j][0]))
            / (predicted[j][1] - predicted[j][0]) if j is not None else None)
        comparison["start_error_seconds"] = predicted[j][0] - truth[i]["start"] if j is not None else None
        comparison["end_error_seconds"] = predicted[j][1] - truth[i]["end"] if j is not None else None
        comparison["overlapping_prediction_indices"] = [k for k, (a, b) in enumerate(predicted)
            if min(truth[i]["end"], b) > max(truth[i]["start"], a)]
    start_errors = [predicted[j][0] - truth[i]["start"] for i, j in pairs]
    end_errors = [predicted[j][1] - truth[i]["end"] for i, j in pairs]
    # A false skip event has no overlap with any manual ad, regardless of matching.
    false_events = sum(_intersection([(a, b)], truth_union) <= EPSILON for a, b in predicted)
    groups = defaultdict(list)
    missing_break_id = 0
    for ad in comparisons:
        if ad["break_id"]:
            groups[ad["break_id"]].append(ad)
        else:
            missing_break_id += 1
    breaks = [{"episode_id": row["episode_id"], "break_id": key,
               "ads": len(group), "complete": all(ad["complete"] for ad in group),
               "missing_creative_ids": sum(not isinstance(ad["creative_id"], str)
                                           or not ad["creative_id"].strip() for ad in group),
               "creative_ids": sorted({ad["creative_id"].strip().casefold() for ad in group
                                       if isinstance(ad["creative_id"], str) and ad["creative_id"].strip()})}
              for key, group in sorted(groups.items())]
    return {"episode_id": row["episode_id"], "show": row["show"], "duration_seconds": duration,
            "ad_seconds": ad_seconds, "hit_seconds": hit, "predicted_seconds": skipped,
            "content_seconds": duration - ad_seconds, "false_content_seconds": skipped - hit,
            "residual_ad_seconds": ad_seconds - hit, "false_events": false_events,
            "false_positive_episode": not truth and bool(predicted), "ad_free": not truth,
            "ads": comparisons, "breaks": breaks, "missing_break_id": missing_break_id,
            "start_errors": start_errors, "end_errors": end_errors,
            "unmatched_truth": unmatched_truth, "unmatched_prediction": unmatched_prediction,
            "unmatched_prediction_indices": [j for j in range(len(predicted)) if j not in matched_predictions],
            "predictions": [{"start": a, "end": b} for a, b in predicted]}


def _ratio(a, b):
    return a / b if b else None


def _aggregate(episodes):
    ads = [ad for ep in episodes for ad in ep["ads"]]
    breaks = [br for ep in episodes for br in ep["breaks"]]
    total = lambda key: sum(ep[key] for ep in episodes)
    ad_seconds, hit, content = total("ad_seconds"), total("hit_seconds"), total("content_seconds")
    start = [v for ep in episodes for v in ep["start_errors"]]
    end = [v for ep in episodes for v in ep["end_errors"]]
    return {"episodes": len(episodes), "shows": len({ep["show"] for ep in episodes}),
            "ads": len(ads), "breaks": len(breaks), "duration_seconds": total("duration_seconds"),
            "ad_seconds": ad_seconds, "content_seconds": content,
            "hit_ad_seconds": hit, "predicted_skip_seconds": total("predicted_seconds"),
            "ad_time_recall": _ratio(hit, ad_seconds),
            "ad_time_precision": _ratio(hit, total("predicted_seconds")),
            "content_loss_seconds": total("false_content_seconds"),
            "content_loss_fraction": _ratio(total("false_content_seconds"), content),
            "residual_ad_seconds": total("residual_ad_seconds"),
            "residual_ad_fraction": _ratio(total("residual_ad_seconds"), ad_seconds),
            "complete_ad_rate": _ratio(sum(ad["complete"] for ad in ads), len(ads)),
            "complete_ads": sum(ad["complete"] for ad in ads),
            "covered_95_percent_ad_rate": _ratio(sum(ad["covered_95_percent"] for ad in ads), len(ads)),
            "complete_break_rate": _ratio(sum(br["complete"] for br in breaks), len(breaks)),
            "complete_breaks": sum(br["complete"] for br in breaks),
            "false_skip_events": total("false_events"),
            "false_skip_events_per_hour": _ratio(total("false_events") * 3600, total("duration_seconds")),
            "fragmented_ads": sum(ad["fragments"] > 1 for ad in ads),
            "missed_ads": sum(ad["missed"] for ad in ads),
            "unmatched_truth_events": total("unmatched_truth"),
            "unmatched_prediction_events": total("unmatched_prediction"),
            "start_error_signed_median": _percentile(start, 0.5),
            "start_error_signed_p90": _percentile(start, 0.90),
            "start_error_signed_p95": _percentile(start, 0.95),
            "end_error_signed_median": _percentile(end, 0.5),
            "end_error_signed_p90": _percentile(end, 0.90),
            "end_error_signed_p95": _percentile(end, 0.95),
            "start_error_abs_median": _percentile([abs(v) for v in start], 0.5),
            "start_error_p90": _percentile([abs(v) for v in start], 0.90),
            "start_error_p95": _percentile([abs(v) for v in start], 0.95),
            "end_error_abs_median": _percentile([abs(v) for v in end], 0.5),
            "end_error_p90": _percentile([abs(v) for v in end], 0.90),
            "end_error_p95": _percentile([abs(v) for v in end], 0.95)}


def _coverage(episodes, training_shows):
    ads = [ad for ep in episodes for ad in ep["ads"]]
    blockers, slices = [], {}
    for name, subset, minimum in (
        ("paid_host_read", [a for a in ads if a["category"] == "host_read"], (5, 3)),
        ("paid_produced", [a for a in ads if a["category"] == "produced"], (5, 3)),
        ("dynamically_inserted", [a for a in ads if a["dynamic"] is True], (5, 3)),
        ("short_ads", [a for a in ads if a["seconds"] <= 15], (3, 0))):
        creative_ids = {a["creative_id"].strip().casefold() for a in subset
                        if isinstance(a["creative_id"], str) and a["creative_id"].strip()}
        ep_ids = {a["episode_id"] for a in subset}
        recall = _ratio(sum(a["covered_seconds"] for a in subset), sum(a["seconds"] for a in subset))
        missing_ids = sum(not isinstance(a["creative_id"], str) or not a["creative_id"].strip() for a in subset)
        slices[name] = {"ads": len(subset), "creatives_with_ids": len(creative_ids),
                        "episodes": len(ep_ids), "ad_time_recall": recall,
                        "missing_creative_ids": missing_ids}
        if len(creative_ids) < minimum[0] or len(ep_ids) < minimum[1]:
            blockers.append(f"{name}: {len(creative_ids)}/{minimum[0]} explicit creatives; {len(ep_ids)}/{minimum[1]} episodes")
        if missing_ids:
            blockers.append(f"{name}: {missing_ids} ads lack explicit creative IDs")
        if recall is None or recall < 0.90:
            blockers.append(f"{name}: recall below 0.90 or unavailable")
    missing_dai = sum(not isinstance(a["dynamic"], bool) for a in ads)
    if missing_dai:
        blockers.append(f"dynamically_inserted: {missing_dai} ads lack explicit boolean DAI status")
    ad_free = [ep for ep in episodes if ep["ad_free"]]
    ad_free_rate = _ratio(sum(ep["false_positive_episode"] for ep in ad_free), len(ad_free))
    if len(ad_free) < 3 or ad_free_rate is None or ad_free_rate > 0.05:
        blockers.append("ad_free: requires 3 episodes and false-positive episode rate <= 0.05")
    grouped = [br for ep in episodes for br in ep["breaks"] if br["ads"] >= 2]
    unclassified = [br for br in grouped if br["missing_creative_ids"]]
    if unclassified:
        blockers.append(f"multi_creative_breaks: {len(unclassified)} grouped breaks lack creative IDs")
    multi = [br for br in grouped if not br["missing_creative_ids"] and len(br["creative_ids"]) >= 2]
    multi_rate = _ratio(sum(br["complete"] for br in multi), len(multi))
    if len(multi) < 3 or multi_rate is None or multi_rate < 0.90:
        blockers.append(f"multi_creative_breaks: {len(multi)}/3 explicitly identified breaks; complete rate {multi_rate}")
    def normalize_show(value):
        return " ".join(re.findall(r"[a-z0-9]+", value.casefold()))
    absent_shows = {normalize_show(ep["show"]) for ep in episodes} - {normalize_show(show) for show in training_shows}
    if len(absent_shows) < 10:
        blockers.append("unseen_shows: requires 10 benchmark shows absent from fitting")
    missing_breaks = sum(ep["missing_break_id"] for ep in episodes)
    if missing_breaks:
        blockers.append(f"break_id: missing on {missing_breaks} manual ads")
    return {"slices": slices, "ad_free_episodes": len(ad_free),
            "ad_free_false_positive_episode_rate": ad_free_rate,
            "multi_creative_breaks": len(multi), "grouped_breaks_missing_creative_ids": len(unclassified),
            "multi_creative_complete_rate": multi_rate, "missing_dai_status": missing_dai,
            "unseen_shows": len(absent_shows), "blockers": blockers}


def _bootstrap(episodes, seed, samples):
    if samples < 1:
        raise ValueError("bootstrap samples must be positive")
    rng = random.Random(seed)
    keys = ("ad_time_recall", "ad_time_precision", "content_loss_fraction",
            "complete_ad_rate", "complete_break_rate", "false_skip_events_per_hour",
            "residual_ad_fraction", "start_error_p95", "end_error_p95")
    draws = defaultdict(list)
    for _ in range(samples):
        score = _aggregate([episodes[rng.randrange(len(episodes))] for _ in episodes])
        for key in keys:
            if score[key] is not None:
                draws[key].append(score[key])
    return {"seed": seed, "resamples": samples, "method": "episode bootstrap",
            "unit": "episode", "limitations": "Only 32 historically exposed episodes; resamples do not remove annotation or show dependence.",
            "valid_resamples": {key: len(draws[key]) for key in keys},
            "confidence_95": {key: [_percentile(draws[key], 0.025), _percentile(draws[key], 0.975)] for key in keys}}


def verify_frozen_artifacts(receipt):
    """Verify code/model/input bytes without opening any manual review."""
    if receipt.get("schema_version") != 1 or receipt.get("frozen") is not True or receipt.get("historically_exposed") is not True:
        raise ValueError("frozen candidate receipt required")
    required = {"checkpoint", "tokenizer", "export", "corpus_manifest", "benchmark_manifest",
                "role_receipt", "calibration_receipt", "predictions"}
    if not required <= receipt.get("inputs", {}).keys() or not receipt.get("code") or not receipt.get("decoder_config"):
        raise ValueError("incomplete candidate receipt")
    for entry in receipt["inputs"].values():
        if file_sha256(entry["path"]) != entry["sha256"]:
            raise ValueError("changed frozen artifact")
    export = _read(receipt["inputs"]["export"]["path"])
    package = receipt.get("model_package")
    if package is None:
        if (export.get("kind") not in ("modernbert-export-status", "structure-export-status")
                or export.get("status") != "not_exported"
                or export.get("checkpoint_sha256") != receipt["inputs"]["checkpoint"]["sha256"]):
            raise ValueError("export receipt lacks bound model package")
    else:
        base_package = Path(package["path"]).resolve()
        if (export.get("kind") != "modernbert-coreml-export" or export.get("smoke_only") is not False
                or export.get("checkpoint_sha256") != receipt["inputs"]["checkpoint"]["sha256"]
                or export.get("files") != package.get("files")
                or not isinstance(package.get("files"), dict) or not package["files"]):
            raise ValueError("Core ML export binding mismatch")
        actual = {p.relative_to(base_package).as_posix() for p in base_package.rglob("*") if p.is_file()}
        if actual != set(package["files"]):
            raise ValueError("Core ML package inventory changed")
        for relative, checksum in package["files"].items():
            _safe_file(base_package, {"path": relative, "sha256": checksum})
    for path, expected in receipt["code"].items():
        if file_sha256(path) != expected:
            raise ValueError("changed inference code")


def verify_shipping_evidence(receipt, rows, predictions):
    """Check the app's 32 per-episode receipts against frozen interval output."""
    shipping = receipt.get("shipping")
    if not isinstance(shipping, dict) or receipt.get("inference", {}).get("path") != "Swift/CoreML":
        raise ValueError("shipping inference provenance missing")
    source_path = receipt["inputs"].get("source_candidate_receipt", {}).get("path")
    source = _read(source_path) if source_path else None
    if not isinstance(source, dict) or not source.get("model_package"):
        raise ValueError("shipping path requires frozen exported source candidate")
    if (source.get("model_package") != receipt.get("model_package")
            or source.get("decoder_config") != receipt.get("decoder_config")
            or source.get("prediction_ids") != receipt.get("prediction_ids")):
        raise ValueError("shipping candidate identity differs from source")
    for key, entry in source["inputs"].items():
        if key != "predictions" and receipt["inputs"].get(key) != entry:
            raise ValueError("shipping candidate input differs from source")
    harness_path = receipt["inputs"].get("harness_receipt", {}).get("path")
    if not harness_path:
        raise ValueError("shipping harness receipt missing")
    harness = _read(harness_path)
    complete_path = receipt["inputs"].get("complete_receipt", {}).get("path")
    if not complete_path:
        raise ValueError("Swift complete receipt missing")
    complete = _read(complete_path)
    if (harness.get("kind") != "listenarc-swift-coreml-human32-preview-v1"
            or harness.get("schema_version") != 1
            or harness.get("source_candidate_receipt_sha256") != receipt["inputs"]["source_candidate_receipt"]["sha256"]
            or harness.get("predictions_sha256") != receipt["inputs"]["predictions"]["sha256"]
            or harness.get("artifact_digest") != shipping.get("artifact_digest")
            or harness.get("device") != shipping.get("device")
            or complete.get("schema") != "modernbert-swift-human32-complete-v1"
            or complete.get("source_candidate_receipt_sha256") != receipt["inputs"]["source_candidate_receipt"]["sha256"]
            or complete.get("artifact_digest") != shipping.get("artifact_digest")):
        raise ValueError("shipping harness receipt identity mismatch")
    device = shipping.get("device")
    if (not isinstance(device, dict) or not isinstance(device.get("physical"), bool)
            or not device.get("model") or not device.get("os_version")):
        raise ValueError("Swift device provenance missing")
    if shipping.get("model_sha256") != swift_resource_sha256(Path(receipt["model_package"]["path"])):
        raise ValueError("Swift model hash differs from frozen Core ML package")
    entries = complete.get("episode_sha256")
    if not isinstance(entries, dict) or set(entries) != {row["episode_id"] for row in rows}:
        raise ValueError("incomplete shipping episode receipts")
    by_row = {row["episode_id"]: row for row in rows}
    by_prediction = {row["episode_id"]: row for row in predictions}
    harness_entries = harness.get("episodes")
    if (not isinstance(harness_entries, list) or len(harness_entries) != len(rows)
            or {e.get("episode_id") for e in harness_entries} != set(entries)):
        raise ValueError("incomplete shipping harness episodes")
    by_harness = {e["episode_id"]: e for e in harness_entries}
    identity = None
    for eid, expected_hash in entries.items():
        if (expected_hash != shipping["episodes"][eid]["sha256"]
                or expected_hash != by_harness[eid].get("sha256")):
            raise ValueError("Swift episode hash map differs from frozen snapshot")
        path = shipping["episodes"][eid]["path"]
        if file_sha256(path) != expected_hash:
            raise ValueError("changed Swift episode receipt")
        swift = _read(path)
        row = by_row[eid]
        if (swift.get("schema") != "modernbert-swift-human32-prediction-v1"
                or swift.get("episode_id") != eid
                or swift.get("source_candidate_receipt_sha256") != receipt["inputs"]["source_candidate_receipt"]["sha256"]
                or swift.get("transcript_sha256") != row["files"]["transcript"]["sha256"]
                or swift.get("artifact_digest") != harness["artifact_digest"]
                or swift.get("model_sha256") != shipping["model_sha256"]
                or swift.get("tokenizer_sha256") != receipt["inputs"]["tokenizer"]["sha256"]):
            raise ValueError("Swift episode/model/transcript identity mismatch")
        if "duration_seconds" in swift and swift["duration_seconds"] != row["duration_seconds"]:
            # Timed models read this duration; it must be the manifest's asset duration.
            raise ValueError("Swift episode used a different episode duration")
        episode_identity = (swift.get("configuration_sha256"),)
        if not all(isinstance(value, str) and value for value in episode_identity):
            raise ValueError("incomplete Swift artifact identity")
        if identity is None:
            identity = episode_identity
        elif episode_identity != identity:
            raise ValueError("Swift episodes use different candidates")
        intervals = swift.get("prediction", {}).get("intervals")
        expected = by_prediction[eid]["spans"]
        if (not isinstance(intervals, list) or len(intervals) != len(expected)
                or any(interval.get("start") != span["start"] or interval.get("end") != span["end"]
                       for interval, span in zip(intervals, expected))):
            raise ValueError("Swift intervals differ from shipping prediction array")
    if shipping.get("swift_identity") != list(identity):
        raise ValueError("shipping Swift identity changed")


def evaluate_frozen(receipt_path, benchmark_root, training_manifest_path, *, output_dir=None,
                    bootstrap_seed=20260924, bootstrap_samples=1000, expected_episodes=32):
    """Verify freeze and prediction coverage, then load 32 authoritative reviews."""
    receipt = _read(receipt_path)
    base = Path(benchmark_root).resolve()
    for name, entry in receipt.get("inputs", {}).items():
        path = Path(entry["path"]).resolve()
        if name != "benchmark_manifest" and (path == base or base in path.parents):
            raise ValueError("frozen candidate input points inside benchmark package")
    verify_frozen_artifacts(receipt)
    manifest_path = base / "manifest.json"
    if Path(receipt["inputs"]["benchmark_manifest"]["path"]).resolve() != manifest_path:
        raise ValueError("wrong benchmark manifest")
    if Path(receipt["inputs"]["corpus_manifest"]["path"]).resolve() != Path(training_manifest_path).resolve():
        raise ValueError("wrong training manifest")
    manifest = _read(manifest_path)
    if manifest.get("kind") != "listenarc_human32_benchmark" or manifest.get("training_allowed") is not False or manifest.get("calibration_allowed") is not False or manifest.get("historically_exposed") is not True or manifest.get("label_authority") != "user_manual_reviews":
        raise ValueError("benchmark policy changed")
    rows = manifest["records"]
    ids = {r["episode_id"] for r in rows}
    prediction_ids = receipt.get("prediction_ids", [])
    if (len(rows) != expected_episodes or len(ids) != expected_episodes
            or len(prediction_ids) != expected_episodes or set(prediction_ids) != ids):
        raise ValueError("incomplete benchmark membership")
    training = _read(training_manifest_path)
    train_ids = {r["episode_id"] for r in training["records"]}
    if train_ids & ids:
        raise ValueError("training/benchmark episode overlap")
    role_receipt = _read(receipt["inputs"]["role_receipt"]["path"])
    roles = role_receipt.get("roles")
    if not isinstance(roles, dict) or set(roles) != {"train", "selection", "calibration"}:
        raise ValueError("frozen role membership missing")
    role_ids = [eid for role in ("train", "selection", "calibration") for eid in roles[role]]
    if len(role_ids) != len(set(role_ids)) or set(role_ids) != train_ids or ids & set(role_ids):
        raise ValueError("role membership mismatch or benchmark leakage")
    eligible = role_receipt.get("eligible_roles")
    if not isinstance(eligible, dict) or set(eligible) != set(roles):
        raise ValueError("eligible role membership missing")
    for role in roles:
        if (not isinstance(eligible[role], list) or len(set(eligible[role])) != len(eligible[role])
                or not set(eligible[role]) <= set(roles[role]) or ids & set(eligible[role])):
            raise ValueError("eligible role membership mismatch or benchmark leakage")
    calibration = _read(receipt["inputs"]["calibration_receipt"]["path"])
    calibrated_config = calibration.get("selected", {}).get("config")
    if calibrated_config is None or calibrated_config != receipt["decoder_config"]:
        raise ValueError("frozen decoder differs from calibration")
    if (calibration.get("stage") != "calibration"
            or calibration.get("selection_ids") != sorted(eligible["selection"])
            or calibration.get("calibration_ids") != sorted(eligible["calibration"])
            or calibration.get("benchmark_labels_used") is not False
            or calibration.get("checkpoint_sha256") != receipt["inputs"]["checkpoint"]["sha256"]
            or calibration.get("corpus_manifest_sha256") != receipt["inputs"]["corpus_manifest"]["sha256"]
            or calibration.get("benchmark_manifest_sha256") != receipt["inputs"]["benchmark_manifest"]["sha256"]):
        raise ValueError("calibration provenance or benchmark isolation mismatch")
    prior_entry = receipt["inputs"].get("duration_prior")
    if prior_entry:
        prior = _read(prior_entry["path"])
        if calibration.get("duration_prior") != prior.get("prior") or prior.get("training_ids") != sorted(eligible["train"]):
            raise ValueError("calibration duration prior or training membership mismatch")
    for row in rows:
        _safe_file(base, row["files"]["transcript"])
    predictions = _read(receipt["inputs"]["predictions"]["path"])
    if not isinstance(predictions, list) or len(predictions) != expected_episodes:
        raise ValueError("prediction count mismatch")
    by_id = {}
    for prediction in predictions:
        if set(prediction) != {"episode_id", "transcript_sha256", "spans"}:
            raise ValueError("prediction contains unexpected fields or labels")
        eid = prediction["episode_id"]
        if eid in by_id or eid not in ids:
            raise ValueError("duplicate/foreign prediction")
        by_id[eid] = prediction
    for row in rows:
        pred = by_id[row["episode_id"]]
        if pred["transcript_sha256"] != row["files"]["transcript"]["sha256"]:
            raise ValueError("prediction transcript binding mismatch")
        _validated_prediction_spans(pred, row["duration_seconds"])
    if receipt.get("inference", {}).get("path") == "Swift/CoreML":
        verify_shipping_evidence(receipt, rows, predictions)
    elif receipt.get("shipping") is not None:
        raise ValueError("shipping provenance cannot use non-shipping inference path")
    # Review files are intentionally first opened only after every check above.
    episodes = [_episode(row, by_id[row["episode_id"]], _read(_safe_file(base, row["files"]["annotation"])))
                for row in rows]
    for ep in episodes:
        ep["metrics"] = _aggregate([ep])
    metrics = _aggregate(episodes)
    per_show = {show: _aggregate([ep for ep in episodes if ep["show"] == show])
                for show in sorted({ep["show"] for ep in episodes})}
    macro_keys = ("ad_time_recall", "ad_time_precision", "content_loss_fraction", "residual_ad_fraction",
                  "complete_ad_rate", "complete_break_rate", "false_skip_events_per_hour")
    episode_scores = [ep["metrics"] for ep in episodes]
    macro = {}
    for key in macro_keys:
        values = [score[key] for score in episode_scores if score[key] is not None]
        macro[key] = statistics.mean(values) if values else None
    training_by_id = {r["episode_id"]: r for r in training["records"]}
    training_shows = {training_by_id[eid]["show"] for eid in eligible["train"]}
    coverage = _coverage(episodes, training_shows)
    gates = {key: {"value": metrics[key], "required": target, "passed": metrics[key] is not None and
                    (metrics[key] >= target if direction == ">=" else metrics[key] <= target)}
             for key, (target, direction) in TARGETS.items()}
    show_macro = {}
    for key in macro_keys:
        values = [score[key] for score in per_show.values() if score[key] is not None]
        show_macro[key] = statistics.mean(values) if values else None
    # Coverage gaps describe the reviews (no creative IDs, DAI flags or break
    # groupings), not the model, so they are reported but do not gate.
    benchmark_qualified = all(g["passed"] for g in gates.values())
    result = {"benchmark": "human32", "historically_exposed": True, "evaluation_complete": True,
              "benchmark_qualified": benchmark_qualified, "release_qualified": False,
              "release_blockers": ["Full release qualification requires independent parity and device evidence beyond this fixed benchmark."],
              "inference_path": receipt.get("inference", {}).get("path"),
              "micro": metrics, "macro_per_episode": macro, "per_show": per_show,
              "macro_per_show": show_macro,
              "gates": gates, "coverage": coverage,
              "bootstrap": _bootstrap(episodes, bootstrap_seed, bootstrap_samples),
              "episodes": episodes,
              "other_categories": {name: {"ads": len(subset), "ad_time_recall": _ratio(sum(a["covered_seconds"] for a in subset), sum(a["seconds"] for a in subset))}
                                   for name, subset in ((name, [a for ep in episodes for a in ep["ads"] if a["category"] == name])
                                                        for name in sorted({a["category"] for ep in episodes for a in ep["ads"]}))},
              "asr_timing_uncertainty": "Word edges come from ASR; untranscribed audio has no inferred boundaries.",
              "boundary_matching": "One-to-one overlap match maximizes matched events then total overlap; unmatched events counted separately.",
              "benchmark_limitations": "Historical model-selection exposure; 32 episodes with dependent shows and incomplete coverage annotations."}
    if output_dir is not None:
        target = Path(output_dir).resolve()
        if target == base or base in target.parents or target == Path(training_manifest_path).resolve().parent:
            raise ValueError("evaluation output must be outside immutable data")
        target.mkdir(parents=True, exist_ok=True)
        (target / "metrics.json").write_text(json.dumps({k: v for k, v in result.items() if k != "episodes"}, indent=2, sort_keys=True, allow_nan=False) + "\n")
        (target / "per-episode.json").write_text(json.dumps(episodes, indent=2, sort_keys=True, allow_nan=False) + "\n")
        (target / "per-ad.json").write_text(json.dumps([a for ep in episodes for a in ep["ads"]], indent=2, sort_keys=True, allow_nan=False) + "\n")
        lines = ["# human32 error report", "", "Historically exposed fixed regression benchmark.",
                 f"Candidate receipt: {Path(receipt_path).resolve()}", "",
                 f"Ad recall: {metrics['ad_time_recall']}; content lost: {metrics['content_loss_seconds']:.3f}s; complete ads: {metrics['complete_ads']}/{metrics['ads']}; complete breaks: {metrics['complete_breaks']}/{metrics['breaks']}",
                 "", "## Coverage blockers", ""]
        lines += [f"- {x}" for x in coverage["blockers"]] or ["- None"]
        for ep in episodes:
            lines += ["", f"## {ep['episode_id']} ({ep['show']})", "",
                      f"Duration {ep['duration_seconds']:.3f}s; residual ads {ep['residual_ad_seconds']:.3f}s; wrongly skipped content {ep['false_content_seconds']:.3f}s; false skip events {ep['false_events']}; unmatched truth/predictions {ep['unmatched_truth']}/{ep['unmatched_prediction']}."]
            for ad in ep["ads"]:
                lines.append(f"- Ad {ad['ad_id']} [{ad['start']:.3f}, {ad['end']:.3f}) {ad['category']}; covered {ad['covered_seconds']:.3f}/{ad['seconds']:.3f}s; complete={ad['complete']}; fragments={ad['fragments']}; start/end error={ad['start_error_seconds']}/{ad['end_error_seconds']}s; matched prediction={ad['matched_prediction_index']} {ad['matched_prediction']}.")
            for j, predicted in enumerate(ep["predictions"]):
                if j in ep["unmatched_prediction_indices"]:
                    lines.append(f"- Unmatched prediction {j}: [{predicted['start']:.3f}, {predicted['end']:.3f}).")
        (target / "errors.md").write_text("\n".join(lines) + "\n")
    return result
