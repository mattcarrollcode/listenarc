"""Development (selection-role) report for a finished timing campaign.

Run on the Mac after the campaign returns::

    python -m text_ads.devreport runs/<experiment-id>/<campaign> --device mps

Reads training receipts for every run, then re-scores the selection role with
the selected timed baseline (timing present and absent) and the text ablation
to report strata by episode duration and by position in the episode. Never
reads human32. Writes ``dev-report.json`` next to ``campaign-result.json``.
"""

from __future__ import annotations

import argparse
import json
from pathlib import Path
import statistics

from .data import Catalog
from .model import cached_backbone_path, load_checkpoint, load_tokenizer
from .runtime import _digest
from .selection import CONTENT_LOSS_LIMIT, _overlap, _selection_evaluation, _union
from .window_cache import WindowCache

METRICS = ("ad_time_recall", "content_loss_fraction", "complete_ad_rate",
           "ad_free_edge_false_fraction")
DURATION_STRATA = ((0, 1800, "under_30_min"), (1800, 3600, "30_to_60_min"),
                   (3600, float("inf"), "over_60_min"))
POSITION_STRATA = ((0.0, 0.1, "first_10_percent"), (0.1, 0.9, "middle"),
                   (0.9, 1.0, "last_10_percent"))


def _strata(details: list[dict]) -> dict:
    """Ad-time recall and wrongly skipped content per stratum."""
    rows = {}
    def add(name, truth, predicted, span):
        region = _union([span])
        truth_in = _union([(max(a, span[0]), min(b, span[1])) for a, b in truth if min(b, span[1]) > max(a, span[0])])
        predicted_in = _union([(max(a, span[0]), min(b, span[1])) for a, b in predicted
                               if min(b, span[1]) > max(a, span[0])])
        ad = sum(b - a for a, b in truth_in)
        hit = _overlap(truth_in, predicted_in)
        entry = rows.setdefault(name, {"ad_seconds": 0.0, "hit_seconds": 0.0,
                                       "content_seconds": 0.0, "false_seconds": 0.0, "episodes": 0})
        entry["ad_seconds"] += ad
        entry["hit_seconds"] += hit
        entry["content_seconds"] += sum(b - a for a, b in region) - ad
        entry["false_seconds"] += sum(b - a for a, b in predicted_in) - hit
        entry["episodes"] += 1
    for row in details:
        duration = row["duration_seconds"]
        for low, high, name in DURATION_STRATA:
            if low <= duration < high:
                add(f"duration:{name}", row["truth"], row["predicted"], (0.0, duration))
        for low, high, name in POSITION_STRATA:
            add(f"position:{name}", row["truth"], row["predicted"], (low * duration, high * duration))
    for entry in rows.values():
        entry["ad_time_recall"] = entry["hit_seconds"] / entry["ad_seconds"] if entry["ad_seconds"] else None
        entry["content_loss_fraction"] = (entry["false_seconds"] / entry["content_seconds"]
                                          if entry["content_seconds"] else None)
    return rows


def _best(run: Path) -> dict:
    result = json.loads((run / "training-result.json").read_text())
    row = next(row for row in result["history"] if row["epoch"] == result["best_epoch"])
    config = json.loads((run / "config.json").read_text())
    return {"run": run.name, "architecture": config.get("architecture", "text"),
            "seed": config["seed"], "learning_rate": config["learning_rate"],
            "best_epoch": result["best_epoch"], "selection_loss": row["selection_loss"],
            "selection_safety_met": row["selection_safety_met"],
            **{key: row["selection_metrics"].get(key) for key in METRICS}}


def report(campaign: Path, *, root: Path, device: str = "auto") -> dict:
    campaign = Path(campaign).resolve()
    result = json.loads((campaign / "campaign-result.json").read_text())
    runs = [_best(campaign / Path(entry["path"]).name) for entry in result["runs"]]
    selected = next(row for row in runs if row["run"] == Path(result["selected_run"]).name)
    seeds = [row for row in runs if row["architecture"] == "timed"
             and row["learning_rate"] == selected["learning_rate"]]
    spread = {key: {"mean": statistics.fmean(values), "min": min(values), "max": max(values),
                    "n": len(values)}
              for key in METRICS
              if (values := [row[key] for row in seeds if row[key] is not None])}
    ablation = next(row for row in runs if row["architecture"] == "text")
    baseline_same_seed = next(row for row in runs if row["architecture"] == "timed"
                              and row["seed"] == ablation["seed"]
                              and row["learning_rate"] == ablation["learning_rate"])

    import torch
    catalog = Catalog(root)
    split = json.loads((campaign / selected["run"] / "split-audit.json").read_text())
    tokenizer = load_tokenizer()
    config = json.loads((campaign / selected["run"] / "config.json").read_text())
    if device == "auto":
        device = "mps" if torch.backends.mps.is_available() else "cpu"
    cache = WindowCache(campaign / "window-cache", catalog, tokenizer,
                        tokenizer_sha256=_digest(cached_backbone_path() / "tokenizer.json"),
                        max_length=config["max_length"], overlap=config["overlap"])
    for eid in split["eligible_roles"]["selection"]:
        cache.ensure(eid, "selection")
    pos_weight = json.loads((campaign / selected["run"] / "label-counts.json").read_text())["positive_weight"]
    rescored = {}
    for name, run, absent in (("baseline", selected["run"], False),
                              ("baseline_timing_absent", selected["run"], True),
                              ("text_ablation", ablation["run"], False)):
        model = load_checkpoint(campaign / run / "best-model.safetensors").to(device).eval()
        details = []
        loss, metrics = _selection_evaluation(model, catalog, split, cache, device=device,
                                              pos_weight=pos_weight, timing_absent=absent,
                                              details=details)
        rescored[name] = {"run": run, "selection_loss": loss, "metrics": metrics,
                          "strata": _strata(details)}
    absent = rescored["baseline_timing_absent"]["metrics"]
    output = {"kind": "modernbert-timing-dev-report-v1", "role": "selection",
              "human32_labels_read": False, "content_loss_limit": CONTENT_LOSS_LIMIT,
              "runs": runs, "selected_run": selected["run"],
              "baseline_seed_spread": spread,
              "timed_minus_text_same_seed": {key: baseline_same_seed[key] - ablation[key]
                                             for key in METRICS
                                             if baseline_same_seed[key] is not None
                                             and ablation[key] is not None},
              "baseline_timing_absent_safety_met": absent["content_loss_fraction"] <= CONTENT_LOSS_LIMIT,
              "rescored": rescored, "gate": result.get("gate")}
    (campaign / "dev-report.json").write_text(json.dumps(output, indent=2, sort_keys=True) + "\n")
    return output


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("campaign", type=Path)
    parser.add_argument("--root", type=Path, default=Path(__file__).resolve().parents[1] / "data")
    parser.add_argument("--device", choices=("auto", "cpu", "mps", "cuda"), default="auto")
    args = parser.parse_args()
    value = report(args.campaign, root=args.root, device=args.device)
    print(json.dumps({key: value[key] for key in ("selected_run", "baseline_seed_spread",
                                                  "timed_minus_text_same_seed",
                                                  "baseline_timing_absent_safety_met")},
                     indent=2, sort_keys=True))


if __name__ == "__main__":
    main()
