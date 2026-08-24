#!/usr/bin/env python3
"""Leave-one-episode-out evaluation of the lexical detector.

The patterns were written while reading these four episodes, so scoring them on
the same four is optimistic. This sweeps the three numeric parameters on three
episodes and evaluates the winner on the held-out fourth, rotating through all
four. The reported number is therefore held-out, not fitted.

The regex vocabulary itself is still authored from all four episodes - only the
numeric parameters are cross-validated. That residual optimism is stated in the
assessment.
"""
import json, os, sys, itertools
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from lexical_detector import detect, LOOKAHEAD, MERGE_GAP, MIN_SEC
from score import load_gt, score_episode

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SLUGS = ["indicator", "everyday-things", "p1-matt-tommy", "waveform"]
GRID = list(itertools.product([6, 8, 12, 16, 20], [3, 6, 10], [8.0, 12.0, 20.0]))
BASELINE = (LOOKAHEAD, MERGE_GAP, MIN_SEC)


def segs(slug):
    return json.load(open(os.path.join(ROOT, "data", "transcripts", slug + ".json")))["segments"]


def eval_params(slugs, gtmap, p):
    """Objective: content preservation first, then ad removal.

    Over-skipping real content is the expensive error, so we optimise
    (contentPreservation, adRemoval) lexicographically rather than F1.
    """
    tp = fp = fn = 0.0
    non_ad = ad = 0.0
    for s in slugs:
        gts, dur = gtmap[s]
        preds = [(a["startSec"], a["endSec"]) for a in detect(segs(s), *p)]
        r = score_episode(gts, preds, dur)
        tp += r["tpSec"]; fp += r["fpSec"]; fn += r["fnSec"]
        ad += sum(b - a for a, b in gts); non_ad += dur - sum(b - a for a, b in gts)
    cpr = 1 - fp / non_ad if non_ad else 0
    rem = tp / ad if ad else 0
    return cpr, rem


def main():
    gtmap = load_gt()
    rows = []
    for held in SLUGS:
        train = [s for s in SLUGS if s != held]
        # Several settings can tie on the content-first objective. Prefer the
        # detector's documented defaults on an exact tie instead of letting
        # grid ordering select a more aggressive/less stable configuration.
        best = max(GRID, key=lambda p: (eval_params(train, gtmap, p), p == BASELINE))
        gts, dur = gtmap[held]
        preds = [(a["startSec"], a["endSec"]) for a in detect(segs(held), *best)]
        r = score_episode(gts, preds, dur)
        rows.append({"heldOut": held, "params": {"lookahead": best[0], "mergeGap": best[1],
                                                 "minSec": best[2]}, **r})
        print(f"held-out {held:16} params={best} "
              f"CPR={r['contentPreservationRate']:.4f} "
              f"adRemoved={r['adRemovalRate']:.3f} "
              f"lostContent={r['contentWronglySkippedSec']:.1f}s "
              f"blocks={r['blocksDetected']}/{r['gtBlocks']} FA={r['falseAlarmBlocks']}")
    tot_fp = sum(r["fpSec"] for r in rows)
    tot_tp = sum(r["tpSec"] for r in rows)
    tot_non_ad = sum(gtmap[r["heldOut"]][1] - sum(b - a for a, b in gtmap[r["heldOut"]][0]) for r in rows)
    tot_ad = sum(sum(b - a for a, b in gtmap[r["heldOut"]][0]) for r in rows)
    print(f"\nPOOLED HELD-OUT: contentPreservation={1 - tot_fp/tot_non_ad:.4f} "
          f"adRemoval={tot_tp/tot_ad:.4f} lostContent={tot_fp:.1f}s "
          f"blocks={sum(r['blocksDetected'] for r in rows)}/{sum(r['gtBlocks'] for r in rows)} "
          f"FA={sum(r['falseAlarmBlocks'] for r in rows)}")
    json.dump(rows, open(os.path.join(ROOT, "data", "analysis", "lexical_loo.json"), "w"), indent=2)


main()
