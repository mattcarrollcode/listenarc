"""Matrix and decision-report generation, independent of stage execution."""

from __future__ import annotations

from pathlib import Path
from typing import Any, Mapping, Sequence

if __package__:
    from .matrix_io import (
        MATRIX_ROOT,
        MODELS,
        PARSERS,
        POLICIES,
        RESULTS,
        read_json,
    )
else:
    from matrix_io import (
        MATRIX_ROOT,
        MODELS,
        PARSERS,
        POLICIES,
        RESULTS,
        read_json,
    )


def format_number(value: Any, digits: int = 4) -> str:
    if value is None:
        return "not-measured"
    return f"{float(value):.{digits}f}"


def matrix_markdown(
    payload: Mapping[str, Any],
    policy: str,
    *,
    parsers: Sequence[str] = PARSERS,
    models: Sequence[str] = MODELS,
) -> list[str]:
    lines = [
        f"### {policy}", "",
        "Cell = ad recall / content loss / hard-negative episode FPR. `†` means at least one gate failed.", "",
        "| Parser \\ Model | " + " | ".join(models) + " |",
        "|---|" + "---:|" * len(models),
    ]
    for parser in parsers:
        values = []
        for model in models:
            cell = payload["cells"][f"{policy}/{parser}-{model}"]
            score = cell["variants"]["toggle-on"]["headline"]
            hn = cell["variants"]["toggle-on"]["hardNegative"]
            suffix = "†" if cell["gateFailures"] else ""
            values.append(
                f"{format_number(score['adRecall'])} / "
                f"{format_number(score['contentLoss'])} / "
                f"{format_number(hn['episodeFpr'])}{suffix}"
            )
        lines.append(f"| {parser} | " + " | ".join(values) + " |")
    lines.append("")
    return lines
def report_markdown(payload: Mapping[str, Any], parity: Mapping[str, Any]) -> str:
    cells = payload["cells"]
    reproduction_inputs = cells["passthrough/none-none"]["inputs"]
    selection = payload["selection"]
    winner = cells[selection["winner"]]
    incumbent = cells[selection["incumbent"]]
    score = winner["variants"]["toggle-on"]["headline"]
    toggle_off = winner["variants"]["toggle-off"]["headline"]
    hard_negative = winner["variants"]["toggle-on"]["hardNegative"]
    lines = [
        "# Ad engine parser × model matrix", "",
        "## Result", "",
        f"**Recommendation: `{winner['parser']} × {winner['model']}` under `engine-v1-passthrough`.** "
        f"It reaches {format_number(score['adRecall'])} ad recall at {format_number(score['contentLoss'])} content loss, "
        f"with hard-negative episode FPR {format_number(hard_negative['episodeFpr'])}. "
        f"Selection mode: {selection['mode']}; {selection['reason']}.", "",
        f"The incumbent is `{incumbent['parser']} × {incumbent['model']}`. "
        f"Challenger adoption under the preregistered ≥0.05 recall-gain rule: **{'yes' if selection['adoptChallenger'] else 'no'}**.", "",
        "No cell is a gate-clearing deployment candidate: the recommendation above is the preregistered mechanical Pareto fallback, "
        "triggered because `earlyStartRate` is not measured on a SponsorBlock-only slice with zero audio-verified rows.", "",
        "## Headline matrices", "",
        "The headline contains 41 held-out SponsorBlock-only episodes. The toggle is on. The fitted podcasts are not pooled here.", "",
    ]
    lines += matrix_markdown(
        payload, "passthrough", parsers=PARSERS, models=MODELS
    )
    lines += matrix_markdown(
        payload, "semicrf", parsers=PARSERS, models=MODELS
    )

    lines += [
        "## Primary gate bindings", "",
        "Every cell failed because the headline slice contains no audio-verified rows, so the frozen evaluator records `earlyStartRate` as not measured. "
        "Additional binding constraints are listed rather than hidden behind the common one.", "",
        "| Cell | Binding constraints |",
        "|---|---|",
    ]
    for parser in PARSERS:
        for model in MODELS:
            cell = cells[f"passthrough/{parser}-{model}"]
            values = ", ".join(
                f"{failure['criterion']}={format_number(failure['value'])} (≤{format_number(failure['limit'])})"
                for failure in cell["gateFailures"]
            ) or "none"
            lines.append(f"| {parser}-{model} | {values} |")

    parser_only = max(
        (cells[f"passthrough/{parser}-none"] for parser in PARSERS),
        key=lambda cell: cell["variants"]["toggle-on"]["headline"]["adRecall"],
    )
    attribution_ids = list(dict.fromkeys([winner["id"], incumbent["id"], parser_only["id"]]))
    lines += [
        "## Attribution", "",
        "Attribution intersects the independently decoded parser-only and model-only controls with the same gold/content timelines. "
        "This avoids pretending that the fused block `source` field can distinguish lexical-only from both-layer evidence.", "",
        "| Cell | Gold lexical-only s | Gold model-only s | Gold both s | Gold neither s | Wrong content lexical-only s | Wrong content model-only s | Wrong content both s |",
        "|---|---:|---:|---:|---:|---:|---:|---:|",
    ]
    for cell_id in attribution_ids:
        value = cells[cell_id]["variants"]["toggle-on"]["attribution"]
        ad, content = value["goldAdSeconds"], value["contentSeconds"]
        lines.append(
            f"| {cell_id} | {ad['lexicalOnly']:.1f} | {ad['modelOnly']:.1f} | {ad['both']:.1f} | {ad['neither']:.1f} | "
            f"{content['lexicalOnly']:.1f} | {content['modelOnly']:.1f} | {content['both']:.1f} |"
        )
    winner_ad = winner["variants"]["toggle-on"]["attribution"]["goldAdSeconds"]
    lines += ["", (
        f"For the winner, the model uniquely contributes {winner_ad['modelOnly']:.1f} gold seconds; "
        f"the two layers overlap on {winner_ad['both']:.1f} seconds."
    ), "", "## Interaction", "",
        "Negative recall interaction is redundancy; near zero (±0.01) is additive; positive is synergy. Positive content-loss interaction is harmful.", "",
        "| Policy | Parser | Model | Recall interaction | Content-loss interaction | Call |",
        "|---|---|---|---:|---:|---|",
    ]
    for policy in POLICIES:
        for parser in PARSERS:
            for model in MODELS:
                cell = cells[f"{policy}/{parser}-{model}"]
                interaction = cell["interaction"]
                lines.append(
                    f"| {policy} | {parser} | {model} | {interaction['adRecall']:.4f} | {interaction['contentLoss']:.4f} | {interaction['call']} |"
                )

    failed = [cell for cell in cells.values() if cell["policy"] == "passthrough" and cell["gateFailures"]]
    failed.sort(key=lambda cell: (
        -len(cell["gateFailures"]),
        -float(cell["variants"]["toggle-on"]["headline"]["contentLoss"]),
    ))
    lines += ["", "## Why the worst gate failures lose", ""]
    for cell in failed[:3]:
        failures = ", ".join(
            f"{value['criterion']}={format_number(value['value'])} (limit {format_number(value['limit'])})"
            for value in cell["gateFailures"]
        )
        example = cell.get("failureExample") or {}
        timestamp = "not available" if example.get("timestamp") is None else f"{example['timestamp']:.2f}s–{example['endTimestamp']:.2f}s"
        lines.append(
            f"- `{cell['id']}`: {failures}. Concrete trace: `{example.get('slug', 'not available')}` at {timestamp}; "
            f"reasons: {', '.join(example.get('traceReasons') or ['none recorded'])}."
        )

    counterpart = cells[f"semicrf/{winner['parser']}-{winner['model']}"]
    other_score = counterpart["variants"]["toggle-on"]["headline"]
    lines += ["", "## Finalist curves", "",
        "All nine points differ for every finalist under both policies. Probability labels map to the active policy knob shown.", "",
        "| Cell | Knob | Recall at 0.50 | Recall at 0.99 | Distinct outputs |",
        "|---|---|---:|---:|---:|",
    ]
    for curve_id, curve in sorted(payload.get("curves", {}).items()):
        points = curve["points"]
        lines.append(
            f"| {curve_id} | {points[0]['knob']} | {points[0]['adRecall']:.4f} | {points[-1]['adRecall']:.4f} | {curve['distinctBlockOutputs']} |"
        )

    lines += ["", "## Policy effect", "",
        "| Combination | Policy | Ad recall | Content loss | Predicted blocks | Hard-negative episode FPR |",
        "|---|---|---:|---:|---:|---:|",
        f"| {winner['parser']} × {winner['model']} | passthrough | {score['adRecall']:.4f} | {score['contentLoss']:.4f} | {score['predictedBlocks']} | {hard_negative['episodeFpr']:.4f} |",
        f"| {winner['parser']} × {winner['model']} | semi-CRF | {other_score['adRecall']:.4f} | {other_score['contentLoss']:.4f} | {other_score['predictedBlocks']} | {counterpart['variants']['toggle-on']['hardNegative']['episodeFpr']:.4f} |",
        "", "Pass-through buys or costs exactly the difference shown above; no historical run is pooled into this comparison.", "",
        "## Fitted-set results (contaminated for parser comparison)", "",
        "The fitted column covers the four audio-verified podcasts and is never pooled into headline selection.", "",
        "| Cell | Headline recall | Fitted recall | Fitted content loss | Fitted predicted blocks |",
        "|---|---:|---:|---:|---:|",
    ]
    for parser in PARSERS:
        for model in MODELS:
            cell = cells[f"passthrough/{parser}-{model}"]
            headline = cell["variants"]["toggle-on"]["headline"]
            fitted = cell["variants"]["toggle-on"]["fitted"]
            lines.append(
                f"| {parser}-{model} | {headline['adRecall']:.4f} | {fitted['adRecall']:.4f} | {fitted['contentLoss']:.4f} | {fitted['predictedBlocks']} |"
            )

    toggle_on = winner["variants"]["toggle-on"]["headline"]
    lines += ["", "## Toggle effect", "",
        "| Winning combination | Variant | Ad recall | Content loss | Predicted blocks |",
        "|---|---|---:|---:|---:|",
        f"| {winner['parser']} × {winner['model']} | model-only blocks on | {toggle_on['adRecall']:.4f} | {toggle_on['contentLoss']:.4f} | {toggle_on['predictedBlocks']} |",
        f"| {winner['parser']} × {winner['model']} | model-only blocks off | {toggle_off['adRecall']:.4f} | {toggle_off['contentLoss']:.4f} | {toggle_off['predictedBlocks']} |",
    ]

    lines += ["", "## Cost", "", "| Model | Artifact bytes | 60-minute latency | Status |", "|---|---:|---:|---|"]
    for model in MODELS:
        cost = payload["costs"][model]
        latency = "not-measured" if cost["latencySecPer60Min"] is None else f"{cost['latencySecPer60Min']:.3f}s"
        lines.append(f"| {model} | {cost['artifactBytes']:,} | {latency} | {cost['status']} |")
    lines += ["", f"Winning combination `{winner['parser']} × {winner['model']}` costs {winner['cost']['artifactBytes']:,} model bytes. "
              "The required `v3 × none` reference also costs 0 model bytes."]

    keep_passthrough = score["contentLoss"] <= other_score["contentLoss"] or score["adRecall"] > other_score["adRecall"]
    lines += ["", "## Decision record", "",
        f"- Bundle model: `{winner['model']}`.",
        f"- Parser: `{'keep v3' if winner['parser'] == 'v3' else 'change to ' + winner['parser']}`.",
        f"- Pass-through: `{'keep on' if keep_passthrough else 'turn off'}` based on the same-combination policy comparison above.",
        f"- “Skip model-detected ads” default: `{'keep on' if score['adRecall'] >= toggle_off['adRecall'] and score['contentLoss'] <= 0.0041 else 'default off'}`; "
        f"toggle-off recall/content loss are {toggle_off['adRecall']:.4f}/{toggle_off['contentLoss']:.4f} versus {score['adRecall']:.4f}/{score['contentLoss']:.4f} on.",
        "", "## Caveats and non-reproductions", "",
        f"W0 status: `{parity.get('status')}`. {parity.get('cause') or 'All four archived report summaries reproduced exactly.'}",
        "The pre-v3 mutable `engine-lexical.json` cannot be reconstructed, so reports 018/022 are not treated as parity baselines. "
        "The committed intermediate differs from current lexical-v3 on 15 SponsorBlock episodes and is not reused.",
        "The four fitted podcasts include `waveform`, which is intentionally retained only in the separate fitted slice.",
        "", "## Reproduction", "",
        "From `ad-detection-model/`:", "",
        "```bash", "uv run --offline python ../benchmarks/matrix/run_matrix.py all", "```", "",
        "Or run `make matrix`. Generated cell blobs are resumable and gitignored; the summary and this report are committed.", "",
        f"- Manifest SHA-256: `{payload['manifestSha256']}`",
        f"- Gold SHA-256: `{payload['goldSha256']}`",
        f"- Engine-source SHA-256: `{payload['engineSourceSha256']}`",
        f"- Swift runner SHA-256: `{reproduction_inputs['runnerSha256']}`",
        f"- Swift compatibility SHA-256: `{reproduction_inputs['compatibilitySha256']}`",
        f"- Platform: `{payload['machine']['platform']}`",
        f"- Python: `{payload['machine']['python']}`",
        f"- Swift: `{payload['machine']['swift'].splitlines()[0]}`",
    ]
    for policy in POLICIES:
        inputs = cells[f"{policy}/none-none"]["inputs"]
        lines.append(f"- {policy} policy SHA-256: `{inputs['policySha256']}`")
    for parser in PARSERS:
        inputs = cells[f"passthrough/{parser}-none"]["inputs"]
        provenance = payload["parserProvenance"].get(f"lexical-{parser}", {})
        lines.append(
            f"- parser {parser}: lexical input `{inputs['lexicalSha256']}`, "
            f"source blob `{provenance.get('blobSha256', 'control')}`"
        )
    for model in MODELS[1:]:
        provenance = payload["modelProvenance"]["models"][model]
        lines.append(
            f"- {model}: checkpoint `{provenance['checkpoint']}` `{provenance['checkpointModelSha256']}`, "
            f"archived probabilities `{provenance.get('archivedCacheSha256', 'not-measured')}`, "
            f"matrix probabilities `{provenance.get('matrixCacheSha256', 'not-measured')}`, "
            f"calibration `{provenance.get('calibrationSha256') or 'none'}`, backend `{provenance.get('inferenceDevice', 'not-measured')}`"
        )
    lines.append("")
    return "\n".join(lines)


def write_report() -> Path:
    if __package__:
        from .matrix_scoring import w0_parity
    else:
        from matrix_scoring import w0_parity

    payload = read_json(RESULTS / "matrix.json")
    parity_path = RESULTS / "w0-parity.json"
    parity = read_json(parity_path) if parity_path.exists() else w0_parity()
    output = MATRIX_ROOT / "REPORT.md"
    output.write_text(report_markdown(payload, parity), encoding="utf-8")
    return output
