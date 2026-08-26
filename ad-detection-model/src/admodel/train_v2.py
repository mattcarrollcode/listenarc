"""Run the two prescribed MiniLM v2 training passes and write W5 evidence."""

from __future__ import annotations

import argparse
import json
from pathlib import Path
from typing import Any

from .provenance import write_sidecar
from .train import train
from .v2 import project_root, write_v2_artifact


def run(
    root: Path,
    *,
    device: str = "cpu",
    output: str = "reports/014-training-v2.json",
    run_augmented: bool = True,
) -> dict[str, Any]:
    rows: dict[str, Any] = {}
    configs = [root / "configs" / "minilm-v2.yaml"]
    if run_augmented:
        configs.append(root / "configs" / "minilm-aug-v2.yaml")
    for config_path in configs:
        name = config_path.stem
        try:
            payload = train(config_path, root, device=device)
        except Exception as error:  # noqa: BLE001 - recorded as evidence
            rows[name] = {"status": "failed", "error": str(error)}
            break
        rows[name] = {
            "status": "complete",
            "checkpoint": str(root / "models" / str(payload["config"].get("name", name))),
            "positiveTokenRate": (payload.get("trainingDataStats") or {}).get("positiveTokenRate"),
            "novelBlockShare": (payload.get("trainingDataStats") or {}).get("novelBlockShare"),
            "devAdTokenF1": payload.get("metrics", {}).get("eval_token_f1_ad"),
            "payload": payload,
        }
        # A failed learnability probe must keep the run's measurements: they are
        # exactly the evidence W5 asks the report to carry when it fails.
        if float(rows[name]["devAdTokenF1"] or 0.0) <= 0.5:
            rows[name]["status"] = "probeFailed"
            rows[name]["error"] = (
                f"{name} learnability probe failed: dev ad-token F1="
                f"{rows[name]['devAdTokenF1']!r} (must exceed 0.5)"
            )
            break
    complete = [row for row in rows.values() if row.get("status") == "complete"]
    payload = {
        "schemaVersion": 2,
        "stage": "W5 training-v2",
        "device": device,
        "runs": rows,
        "pass": len(complete) == len(configs) and all(
            float(row.get("devAdTokenF1") or 0.0) > 0.5 for row in complete
        ),
        "recipe": {
            "base": "microsoft/MiniLM-L12-H384-uncased",
            "learningRate": 3e-5,
            "epochs": 3,
            "batch": "16 x accumulation 2",
            "weightedCrossEntropy": "inverse-frequency class weights capped at 5.0",
            "precision": "fp32",
            "seed": 42,
            "windowTokens": 512,
            "strideTokens": 256,
        },
    }
    destination = write_v2_artifact(output, payload, root, {"stage": "W5 training-v2", "device": device})
    markdown = destination.with_suffix(".md")
    lines = [
        "# W5 training v2",
        "",
        "| Run | Status | Positive-token rate | Novel-block share | Dev ad-token F1 |",
        "|---|---|---:|---:|---:|",
    ]
    for name, row in rows.items():
        lines.append(
            f"| {name} | {row.get('status', 'unknown')} | "
            f"{row.get('positiveTokenRate', '—')} | {row.get('novelBlockShare', '—')} | "
            f"{row.get('devAdTokenF1', '—')} |"
        )
    lines.extend(["", f"Verdict: **{'PASS' if payload['pass'] else 'FAIL'}**", ""])
    markdown.write_text("\n".join(lines), encoding="utf-8")
    write_sidecar(markdown, root, {"stage": "W5 training-v2", "device": device})
    return payload


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--project-root", default=".")
    parser.add_argument("--device", choices=("cpu", "mps", "cuda"), default="cpu")
    parser.add_argument("--output", default="reports/014-training-v2.json")
    parser.add_argument("--only-base", action="store_true")
    args = parser.parse_args(argv)
    result = run(project_root(args.project_root), device=args.device, output=args.output, run_augmented=not args.only_base)
    print(json.dumps(result, indent=2, sort_keys=True, default=str))
    return 0 if result["pass"] else 1


if __name__ == "__main__":
    raise SystemExit(main())

