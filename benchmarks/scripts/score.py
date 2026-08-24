#!/usr/bin/env python3
"""Score ad detections against hand-verified ground truth.

Two levels, because they answer different questions:

SECOND-LEVEL (the product metric). Build a per-second mask of ground-truth ad
audio and predicted ad audio, then:
    TP = seconds correctly marked as ad
    FP = seconds of REAL CONTENT wrongly marked as ad  <-- the expensive error
    FN = seconds of ad we failed to catch
    precision = TP/(TP+FP), recall = TP/(TP+FN)
    content-preservation rate = 1 - FP/(total non-ad seconds)
        i.e. the fraction of real content a listener would still hear.
    ad-removal rate = TP / total ad seconds

BLOCK-LEVEL (the UX question). A ground-truth block counts as detected when at
least `COVER` of its duration is covered by predictions. A predicted block is a
false alarm when less than `COVER` of it overlaps any real ad. Boundary error is
reported only for matched blocks.

Over-skipping real content is far worse than missing an ad, so
content-preservation is the headline number.
"""
import json, os, sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
COVER = 0.5
RES = 0.1   # seconds per mask cell


def mask(spans, dur):
    n = int(dur / RES) + 1
    m = bytearray(n)
    for s in spans:
        a = max(0, int(s[0] / RES)); b = min(n, int(s[1] / RES))
        for i in range(a, b):
            m[i] = 1
    return m


def overlap_sec(a, b):
    return max(0.0, min(a[1], b[1]) - max(a[0], b[0]))


def score_episode(gt_spans, pred_spans, dur):
    g, p = mask(gt_spans, dur), mask(pred_spans, dur)
    tp = fp = fn = 0
    for i in range(len(g)):
        if g[i] and p[i]: tp += 1
        elif p[i]: fp += 1
        elif g[i]: fn += 1
    tp, fp, fn = tp * RES, fp * RES, fn * RES
    non_ad = dur - sum(s[1] - s[0] for s in gt_spans)
    ad_total = sum(s[1] - s[0] for s in gt_spans)

    detected, boundary = 0, []
    for gs in gt_spans:
        cov = sum(overlap_sec(gs, ps) for ps in pred_spans)
        if cov >= COVER * (gs[1] - gs[0]):
            detected += 1
            best = max(pred_spans, key=lambda ps: overlap_sec(gs, ps))
            boundary.append((best[0] - gs[0], best[1] - gs[1]))
    false_alarms = 0
    for ps in pred_spans:
        cov = sum(overlap_sec(ps, gs) for gs in gt_spans)
        if cov < COVER * (ps[1] - ps[0]):
            false_alarms += 1
    return {
        "tpSec": round(tp, 1), "fpSec": round(fp, 1), "fnSec": round(fn, 1),
        "precisionSec": round(tp / (tp + fp), 4) if tp + fp else None,
        "recallSec": round(tp / (tp + fn), 4) if tp + fn else 0.0,
        "contentPreservationRate": round(1 - fp / non_ad, 4) if non_ad else None,
        "contentWronglySkippedSec": round(fp, 1),
        "adRemovalRate": round(tp / ad_total, 4) if ad_total else None,
        "gtBlocks": len(gt_spans), "predBlocks": len(pred_spans),
        "blocksDetected": detected, "falseAlarmBlocks": false_alarms,
        "boundaryStartErrs": [round(b[0], 1) for b in boundary],
        "boundaryEndErrs": [round(b[1], 1) for b in boundary],
    }


def load_gt():
    with open(os.path.join(ROOT, "ground_truth", "ads.json")) as f:
        gt = json.load(f)
    return {e["slug"]: ([(a["startSec"], a["endSec"]) for a in e["ads"]],
                        e["audioDurationSec"]) for e in gt["episodes"]}


def report(name, per_slug_preds, gtmap, min_conf=None):
    # Only score episodes we actually have predictions for. Silently treating a
    # missing episode as "predicted nothing" would tank recall and misreport the
    # detector, so scored episodes are named explicitly in the output.
    gtmap = {k: v for k, v in gtmap.items() if k in per_slug_preds}
    rows, agg = [], {"tpSec": 0, "fpSec": 0, "fnSec": 0, "nonAd": 0, "ad": 0,
                     "gtBlocks": 0, "det": 0, "fa": 0, "predBlocks": 0, "bs": [], "be": []}
    for slug, (gts, dur) in gtmap.items():
        preds = per_slug_preds.get(slug, [])
        r = score_episode(gts, preds, dur)
        r["slug"] = slug
        rows.append(r)
        agg["tpSec"] += r["tpSec"]; agg["fpSec"] += r["fpSec"]; agg["fnSec"] += r["fnSec"]
        agg["nonAd"] += dur - sum(b - a for a, b in gts)
        agg["ad"] += sum(b - a for a, b in gts)
        agg["gtBlocks"] += r["gtBlocks"]; agg["det"] += r["blocksDetected"]
        agg["fa"] += r["falseAlarmBlocks"]; agg["predBlocks"] += r["predBlocks"]
        agg["bs"] += r["boundaryStartErrs"]; agg["be"] += r["boundaryEndErrs"]
    tp, fp, fn = agg["tpSec"], agg["fpSec"], agg["fnSec"]
    summary = {
        "detector": name,
        "precisionSec": round(tp / (tp + fp), 4) if tp + fp else None,
        "recallSec": round(tp / (tp + fn), 4) if tp + fn else 0.0,
        "contentPreservationRate": round(1 - fp / agg["nonAd"], 4),
        "contentWronglySkippedSec": round(fp, 1),
        "adRemovalRate": round(tp / agg["ad"], 4),
        "blocksDetected": agg["det"], "gtBlocks": agg["gtBlocks"],
        "predBlocks": agg["predBlocks"], "falseAlarmBlocks": agg["fa"],
        "meanAbsStartErrSec": round(sum(abs(x) for x in agg["bs"]) / len(agg["bs"]), 2) if agg["bs"] else None,
        "meanAbsEndErrSec": round(sum(abs(x) for x in agg["be"]) / len(agg["be"]), 2) if agg["be"] else None,
        "medianStartErrSec": round(sorted(agg["bs"])[len(agg["bs"]) // 2], 2) if agg["bs"] else None,
        "medianEndErrSec": round(sorted(agg["be"])[len(agg["be"]) // 2], 2) if agg["be"] else None,
        "episodesScored": sorted(gtmap.keys()),
        "perEpisode": rows,
    }
    return summary


def fmt(s):
    return (f"{s['detector']:26} P={s['precisionSec'] if s['precisionSec'] is not None else float('nan'):.3f} "
            f"R={s['recallSec']:.3f} CPR={s['contentPreservationRate']:.4f} "
            f"lostContent={s['contentWronglySkippedSec']:7.1f}s "
            f"adRemoved={s['adRemovalRate']:.3f} "
            f"blocks={s['blocksDetected']}/{s['gtBlocks']} FA={s['falseAlarmBlocks']} "
            f"startErr={s['meanAbsStartErrSec']} endErr={s['meanAbsEndErrSec']} "
            f"n={len(s['episodesScored'])}ep")


def main():
    gtmap = load_gt()
    out = {}

    # ---- lexical baseline
    lp = os.path.join(ROOT, "data", "analysis", "lexical_baseline.json")
    if os.path.exists(lp):
        lex = json.load(open(lp))
        preds = {k: [(a["startSec"], a["endSec"]) for a in v["ads"]] for k, v in lex.items()}
        out["lexical"] = report("lexical (patterns only)", preds, gtmap)

    # ---- LLM passes
    for pas in ["ads", "chapters", "combined"]:
        preds, found = {}, False
        for slug in gtmap:
            f = os.path.join(ROOT, "data", "analysis", slug + ".analysis.json")
            if not os.path.exists(f):
                continue
            d = json.load(open(f))
            po = next((x for x in d["passes"] if x["pass"] == pas), None)
            if po is None:
                continue
            found = True
            preds[slug] = [(a["startSec"], a["endSec"]) for a in po["ads"]]
        if found and pas != "chapters":
            out[pas] = report(f"LLM {pas}", preds, gtmap)
            for thr in (50, 80):
                pr = {}
                for slug in gtmap:
                    f = os.path.join(ROOT, "data", "analysis", slug + ".analysis.json")
                    if not os.path.exists(f): continue
                    d = json.load(open(f))
                    po = next((x for x in d["passes"] if x["pass"] == pas), None)
                    if po is None: continue
                    pr[slug] = [(a["startSec"], a["endSec"]) for a in po["ads"]
                                if a["confidence"] >= thr]
                out[f"{pas}_conf{thr}"] = report(f"LLM {pas} conf>={thr}", pr, gtmap)

    # ---- union / intersection of lexical + LLM ads
    if "lexical" in out and "ads" in out:
        lex = json.load(open(lp))
        uni, inter = {}, {}
        for slug in gtmap:
            f = os.path.join(ROOT, "data", "analysis", slug + ".analysis.json")
            if not os.path.exists(f): continue
            d = json.load(open(f))
            po = next((x for x in d["passes"] if x["pass"] == "ads"), None)
            L = [(a["startSec"], a["endSec"]) for a in lex[slug]["ads"]]
            M = [(a["startSec"], a["endSec"]) for a in (po["ads"] if po else [])]
            uni[slug] = L + M
            dur = gtmap[slug][1]
            gm, lm = mask(M, dur), mask(L, dur)
            cells, cur = [], None
            for i in range(len(gm)):
                if gm[i] and lm[i]:
                    if cur is None: cur = i
                elif cur is not None:
                    cells.append((cur * RES, i * RES)); cur = None
            if cur is not None: cells.append((cur * RES, len(gm) * RES))
            inter[slug] = cells
        out["union"] = report("lexical OR LLM", uni, gtmap)
        out["intersection"] = report("lexical AND LLM", inter, gtmap)

    with open(os.path.join(ROOT, "data", "analysis", "scores.json"), "w") as f:
        json.dump(out, f, indent=2)
    order = ["lexical", "ads", "ads_conf50", "ads_conf80", "combined",
             "combined_conf50", "combined_conf80", "union", "intersection"]
    for k in order:
        if k in out:
            print(fmt(out[k]))


if __name__ == "__main__":
    main()
