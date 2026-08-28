#!/usr/bin/env python3
"""Model-free lexical ad detector.

The premise (from ASSESSMENT.md §3): the transcriber mangles brand names but
renders ad *structure* perfectly. Sponsor openers, calls to action, URLs read as
"dot com slash", and legal boilerplate all survive intact. This detector uses only
those, so it needs no LLM, no Apple Intelligence, and runs in milliseconds.

Algorithm
  1. Score every segment for two kinds of evidence:
       OPENER  - "this message comes from", "support for this show comes from", ...
       CTA     - a URL, "terms and conditions apply", "promo code", "% off", ...
  2. Seed a candidate block at each OPENER.
  3. Grow the block forward while any of the next `LOOKAHEAD` segments still shows
     evidence, and backward over immediately preceding evidence lines.
  4. Merge blocks separated by fewer than `MERGE_GAP` segments (ad breaks are runs
     of back-to-back spots, so two spots with a clean line between them are one break).
  5. Drop blocks shorter than `MIN_SEC` (guards against a passing mention of a URL
     inside editorial content).

CAVEAT: the patterns were written by reading these same four episodes, so the
scores below are optimistic - this is a fitted baseline, not a held-out one.
"""
import json, os, re, sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))

OPENER = re.compile(r"""
    (this\s+message\s+comes\s+from)
  | (support\s+for\s+(this|the)\s+\w*\s*(podcast|show|program)?\s*(and\s+the\s+following\s+message\s+)?come?s?\s+from)
  | (this\s+episode\s+is\s+(sponsored\s+by|brought\s+to\s+you\s+by))
  | (is\s+sponsored\s+by\b)
  | (brought\s+to\s+you\s+by\b)
  | (paid\s+(for\s+)?by\b)
""", re.I | re.X)

CTA = re.compile(r"""
    (\b[a-z0-9\-]+\s*\.\s*com\b)          # spoken "example.com"
  | (\bdot\s+com\b)
  | (\b\w+\.(com|org|net|ai|io)\b)
  | (\bslash\s+\w+)                        # "dot com slash podcast"
  | (terms\s+(and\s+conditions\s+)?apply)
  | (restrictions\s+(and\s+exclusions\s+)?apply)
  | (promo\s+code|use\s+code\b)
  | (\d+\s*%\s*off|\bpercent\s+off\b)
  | (free\s+trial)
  | (download\s+the\s+app)
  | (taxes\s+and\s+fees\s+extra)
  | (see\s+\w+\s*\.?\s*com\s+for\s+details)
  | (visit\s+\w+\.?\s*(com|org))
  | (learn\s+more\s+at\b)
  | (get\s+started\s+at\b)
  | (sign\s+up\s+(today|now|at)\b)
  | (\bfor\s+full\s+details\b)
  | (available\s+on\s+plus\s+and\s+pro\s+plans)
""", re.I | re.X)

# Defaults chosen by the leave-one-episode-out sweep in scripts/score.py.
LOOKAHEAD = 16     # segments of slack before a block is closed; ad copy runs long
                   # stretches with no URL, so this must be generous
MERGE_GAP  = 3     # segments; ad breaks are runs of back-to-back spots
MIN_SEC    = 8.0   # ignore a stray URL mention inside editorial content
# These three won every fold of the leave-one-episode-out sweep
# (scripts/loo_lexical.py), so they are not fitted to any single episode.


def detect(segments, lookahead=LOOKAHEAD, merge_gap=MERGE_GAP, min_sec=MIN_SEC):
    n = len(segments)
    opener = [bool(OPENER.search(s["text"])) for s in segments]
    cta    = [bool(CTA.search(s["text"]))    for s in segments]
    evid   = [opener[i] or cta[i] for i in range(n)]

    blocks = []
    i = 0
    while i < n:
        if not opener[i]:
            i += 1
            continue
        start = i
        # grow backwards over contiguous evidence immediately preceding the opener
        while start > 0 and evid[start - 1]:
            start -= 1
        # grow forwards while evidence appears within LOOKAHEAD segments
        end = i
        j = i
        while j < n:
            window = range(j + 1, min(n, j + 1 + lookahead))
            nxt = [k for k in window if evid[k]]
            if not nxt:
                break
            end = max(nxt)
            j = end
        blocks.append([start, end])
        i = end + 1

    # merge blocks that are close together
    merged = []
    for b in blocks:
        if merged and b[0] - merged[-1][1] <= merge_gap:
            merged[-1][1] = max(merged[-1][1], b[1])
        else:
            merged.append(b)

    out = []
    for s_i, e_i in merged:
        st, en = segments[s_i]["start"], segments[e_i]["end"]
        if en - st < min_sec:
            continue
        out.append({"startLine": s_i, "endLine": e_i, "startSec": round(st, 2),
                    "endSec": round(en, 2), "category": "lexical",
                    "advertiser": "", "confidence": 100,
                    "openerHits": sum(1 for k in range(s_i, e_i + 1) if opener[k]),
                    "ctaHits": sum(1 for k in range(s_i, e_i + 1) if cta[k])})
    return out


def main():
    outdir = os.path.join(ROOT, "data", "analysis")
    results = {}
    for slug in ["indicator", "everyday-things", "p1-matt-tommy", "waveform"]:
        tf = json.load(open(os.path.join(ROOT, "data", "transcripts", slug + ".json")))
        ads = detect(tf["segments"])
        results[slug] = {"slug": slug, "audioDurationSec": tf["audioDurationSec"], "ads": ads}
        total = sum(a["endSec"] - a["startSec"] for a in ads)
        print(f"{slug:16} {len(ads)} blocks  {total:7.1f}s "
              f"({total/tf['audioDurationSec']*100:5.1f}% of episode)")
    with open(os.path.join(outdir, "lexical_baseline.json"), "w") as f:
        json.dump(results, f, indent=2)

if __name__ == "__main__":
    main()
