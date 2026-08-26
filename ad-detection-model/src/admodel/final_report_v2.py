"""Write the explicit W7 negative-result report when v2 does not ship."""

from __future__ import annotations

import argparse
import json
from pathlib import Path
from typing import Any

from .provenance import write_sidecar
from .v2 import label_stats, project_root, read_episode_manifest, read_v2_labels, resolve_path, write_v2_artifact


def _floor_section(evaluation: dict) -> str:
    """Separate criteria the model fails from criteria lexical alone fails.

    Fusion is a union, so the frozen lexical detector's own score is a floor no
    threshold can get under. Reporting the fused number alone would blame the
    model for failures it cannot cause or fix.
    """
    floor = evaluation.get("lexicalFloorDev")
    chosen = evaluation.get("chosen")
    if not floor or not chosen:
        return "Not scored: the evaluation did not reach a threshold."
    added = evaluation.get("falseAlarmsAttributableToModel")
    return "\n".join([
        "Scored with the model fully disabled, the lexical detector alone already produces "
        f"**{floor['falseAlarmBlocks']} false-alarm blocks** on the dev set and a content-preservation "
        f"rate of **{floor['contentPreservationRate']:.4f}**.",
        "",
        "Because fusion is a union that can never shrink a lexical block, both "
        "`zeroFusedFalseAlarmsDev` (requires 0) and `fusedCprDev` (requires >= 0.999) are "
        "**unreachable at any threshold**, with or without a model.",
        "",
        f"At the reported threshold the fused system has **{chosen['falseAlarmBlocks']}** false-alarm "
        f"blocks, so the count attributable to the model is **{added}**.",
    ])


def run(
    root: Path,
    *,
    evaluation: str = "reports/015-final-eval-v2.json",
    corpus: str = "reports/013-corpus-v2.json",
    training: str = "reports/014-training-v2.json",
    output: str = "reports/016-final-report-v2.json",
) -> dict[str, Any]:
    evaluation_path = resolve_path(root, evaluation)
    if evaluation_path.exists():
        evaluation_payload = json.loads(evaluation_path.read_text(encoding="utf-8"))
    else:
        evaluation_payload = {
            "status": "not-run",
            "blockedStage": "W3/W4 manual corpus labeling",
            "reason": "The held-out evaluation is intentionally unavailable until the lexical-blind silver corpus passes its corpus gate.",
            "curve": [],
            "criteria": {},
            "safetyRegression": {"status": "not-run"},
            "missedNovelBlockExcerpts": [],
        }
    corpus_path = resolve_path(root, corpus)
    training_path = resolve_path(root, training)
    corpus_payload = json.loads(corpus_path.read_text(encoding="utf-8")) if corpus_path.exists() else {"status": "missing"}
    training_payload = json.loads(training_path.read_text(encoding="utf-8")) if training_path.exists() else {"status": "missing"}
    manifest_rows = read_episode_manifest(root)
    silver_slugs = {str(row["slug"]) for row in manifest_rows if row.get("tier") == "silver"}
    labeled_rows = [row for row in read_v2_labels(root) if str(row.get("slug")) in silver_slugs]
    labeling_status = {
        "silverEpisodes": len(silver_slugs),
        "labeledSilverEpisodes": len(labeled_rows),
        "remainingSilverEpisodes": len(silver_slugs) - len(labeled_rows),
        "silverLabelStats": label_stats(labeled_rows),
    }
    failed_criteria = [
        name for name, passed in evaluation_payload.get("criteria", {}).items() if not passed
    ]
    if not corpus_path.exists():
        failed_criteria.append("w3W4CorpusGateNotRun")
    elif not corpus_payload.get("pass", False):
        failed_criteria.append("w3W4CorpusGateFailed")
    if not training_path.exists():
        failed_criteria.append("w5TrainingNotRun")
    elif not training_payload.get("pass", False):
        failed_criteria.append("w5TrainingGateFailed")
    if not evaluation_path.exists():
        failed_criteria.extend(["w6EvaluationNotRun", "w7ReleaseNotPermitted"])
    payload = {
        "schemaVersion": 2,
        "stage": "W7 final report v2",
        "verdict": "FAIL",
        "reason": (
            evaluation_payload.get("reason")
            if evaluation_payload.get("status") == "not-run"
            else "At least one mandatory v2 gate failed; no release was assembled."
        ),
        "labelingStatus": labeling_status,
        "corpus": corpus_payload,
        "training": training_payload,
        "evaluation": {
            "status": evaluation_payload.get("status", "scored"),
            "blockedStage": evaluation_payload.get("blockedStage"),
            "reason": evaluation_payload.get("reason"),
            "selection": evaluation_payload.get("selection"),
            "curve": evaluation_payload.get("curve", []),
            "chosen": evaluation_payload.get("chosen"),
            "criteria": evaluation_payload.get("criteria", {}),
            "safetyRegression": evaluation_payload.get("safetyRegression"),
            "lexicalFloorDev": evaluation_payload.get("lexicalFloorDev"),
            "falseAlarmsAttributableToModel": evaluation_payload.get("falseAlarmsAttributableToModel"),
            "missedNovelBlockExcerpts": evaluation_payload.get("missedNovelBlockExcerpts", []),
        },
        "failedCriteria": sorted(set(failed_criteria)),
    }
    write_v2_artifact(output, payload, root, {"stage": "W7 final report v2"})
    markdown = resolve_path(root, output).with_suffix(".md")
    lines = [
        "# W7 final report v2",
        "",
        "## Verdict",
        "",
        "**FAIL — no v2 release was assembled.**",
        "",
        "The model is not permitted to ship until the novel-block and safety gates pass. "
        "The threshold was not raised to hide false alarms, and fused lexical numbers are not used as evidence of learned recall.",
        "",
        f"Failed criteria: `{', '.join(payload['failedCriteria']) or 'none recorded'}`.",
        "",
        "## Which failures are the model's",
        "",
        _floor_section(evaluation_payload),
        "",
        "## τ curve",
        "",
        "| τ | Fused false alarms | Novel-block recall | Fused CPR |",
        "|---:|---:|---:|---:|",
    ]
    for row in payload["evaluation"]["curve"]:
        lines.append(
            f"| {row.get('threshold')} | {row.get('falseAlarmBlocks')} | "
            f"{row.get('novelBlockRecall')} | {row.get('contentPreservationRate')} |"
        )
    lines.extend(["", "## Corpus/training evidence", "", f"```json\n{json.dumps({'corpus': corpus_payload, 'training': training_payload}, indent=2, sort_keys=True)}\n```", ""])
    lines.extend([
        "## Labeling status",
        "",
        f"```json\n{json.dumps(labeling_status, indent=2, sort_keys=True)}\n```",
        "",
    ])
    if evaluation_payload.get("status") == "not-run":
        lines.extend([
            "W6 was not run because the lexical-blind manual corpus has not yet reached the W3/W4 gate. No threshold was selected and no v2 release is eligible.",
            "",
        ])
    markdown.parent.mkdir(parents=True, exist_ok=True)
    markdown.write_text("\n".join(lines), encoding="utf-8")
    write_sidecar(markdown, root, {"stage": "W7 final report v2"})
    return payload


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--project-root", default=".")
    parser.add_argument("--evaluation", default="reports/015-final-eval-v2.json")
    parser.add_argument("--corpus", default="reports/013-corpus-v2.json")
    parser.add_argument("--training", default="reports/014-training-v2.json")
    parser.add_argument("--output", default="reports/016-final-report-v2.json")
    args = parser.parse_args(argv)
    result = run(project_root(args.project_root), evaluation=args.evaluation, corpus=args.corpus, training=args.training, output=args.output)
    print(json.dumps({"verdict": result["verdict"], "failedCriteria": result["failedCriteria"]}, indent=2, sort_keys=True))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
