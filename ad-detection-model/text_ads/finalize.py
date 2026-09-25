"""Export and grade the preselected campaign winner exactly once.

This command cannot qualify or install an app model. It never uses human32 to
select a checkpoint or decoder; grade.py freezes every prediction first.
"""

from __future__ import annotations

import argparse
import json
from pathlib import Path
import subprocess
import sys

from .package import artifact_digest, sha256, swift_resource_sha256


def _invoke(*args: str) -> None:
    subprocess.run([sys.executable, "-m", *args], check=True)


def finalize(campaign_directory: Path) -> dict:
    parent = Path(campaign_directory).resolve()
    campaign = json.loads((parent / "campaign-result.json").read_text())
    selected = campaign["selected_run"]
    if not isinstance(selected, str) or not selected or ".." in Path(selected).parts:
        raise ValueError("selected run is not a completed campaign child")
    # Historical receipts may name the cloud checkout. Never follow that path:
    # only a direct child of the campaign being finalized is eligible.
    run = parent / Path(selected).name
    if (run.is_symlink() or run.resolve().parent != parent or not run.is_dir()
            or not (run / "training-result.json").is_file()):
        raise ValueError("selected run is not a completed campaign child")
    config = json.loads((run / "config.json").read_text())
    if config.get("train_limit") is not None or config.get("selection_limit") is not None:
        raise ValueError("debug-limited training cannot be finalized")
    if campaign.get("kind") == "modernbert-timing-campaign-v1" and config.get("architecture") != "timed":
        # The text-only run is an ablation for comparison, never the candidate.
        raise ValueError("timing campaign must finalize a timed baseline run")
    checkpoint = run / "best-model.safetensors"
    if not checkpoint.is_file():
        raise FileNotFoundError(checkpoint)
    training = json.loads((run / "training-result.json").read_text())
    if checkpoint.is_symlink() or training.get("checkpoint_sha256") != sha256(checkpoint):
        raise ValueError("selected checkpoint digest differs from training-result")
    model = parent / "selected-model.mlpackage"
    export_receipt = parent / "selected-export.json"
    if model.exists() != export_receipt.exists():
        raise ValueError("partial Core ML export; investigate without overwriting it")
    if not model.exists():
        _invoke("text_ads.export_coreml", str(model), "--checkpoint", str(checkpoint),
                "--length", str(config["max_length"]), "--precision", "float32",
                "--receipt", str(export_receipt))
    grade = parent / "human32-grade"
    if grade.exists() and not (grade / "metrics.json").is_file():
        raise ValueError("partial benchmark freeze; investigate without overwriting it")
    if not grade.exists():
        _invoke("text_ads.grade", "run", "--run", str(run), "--out", str(grade),
                "--export-receipt", str(export_receipt), "--model-package", str(model))
    metrics = json.loads((grade / "metrics.json").read_text())
    candidate = parent / "candidate"
    if not candidate.exists():
        _invoke("text_ads.package", "--checkpoint", str(checkpoint),
                "--model-package", str(model), "--export-receipt", str(export_receipt),
                "--calibration", str(grade / "calibration.json"),
                "--training-config", str(run / "config.json"),
                "--destination", str(candidate))
    manifest = json.loads((candidate / "manifest.json").read_text())
    if manifest.get("qualification", {}).get("qualified") is not False:
        raise ValueError("finalizer may only stage unqualified candidates")
    for name, digest in (("model", swift_resource_sha256),
                         ("tokenizer", sha256), ("configuration", sha256)):
        entry = manifest.get(name, {})
        relative = Path(entry.get("path", ""))
        if (relative.is_absolute() or ".." in relative.parts or not relative.parts
                or digest(candidate / relative) != entry.get("sha256")):
            raise ValueError(f"changed candidate {name} resource")
    if manifest["qualification"].get("artifactDigest") != artifact_digest(manifest):
        raise ValueError("changed candidate artifact identity")
    result = {"selected_run": str(run), "checkpoint": str(checkpoint),
              "coreml_package": str(model), "export_receipt": str(export_receipt),
              "pytorch_grade": str(grade), "candidate": str(candidate),
              "benchmark_qualified": bool(metrics.get("benchmark_qualified")),
              "release_qualified": False,
              "shipping_path_grade": "not_run", "physical_iphone_receipt": "not_run"}
    destination = parent / "finalize-result.json"
    content = json.dumps(result, indent=2, sort_keys=True) + "\n"
    if destination.exists():
        previous = json.loads(destination.read_text())
        # Preserve historical receipts byte-for-byte after relocating a campaign.
        for field in ("selected_run", "checkpoint", "coreml_package", "export_receipt",
                      "pytorch_grade", "candidate"):
            old_path = previous.get(field)
            if (not isinstance(old_path, str) or ".." in Path(old_path).parts
                    or Path(old_path).name != Path(result[field]).name):
                raise ValueError("finalize result changed")
            previous[field] = result[field]
        if previous != result:
            raise ValueError("finalize result changed")
    else:
        destination.write_text(content)
    return result


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("campaign_directory", type=Path)
    args = parser.parse_args()
    print(json.dumps(finalize(args.campaign_directory), indent=2, sort_keys=True))


if __name__ == "__main__":
    main()
