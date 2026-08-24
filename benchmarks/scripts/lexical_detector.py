#!/usr/bin/env python3
"""Model-free lexical advertisement detector.

The transcriber often mangles brand names but preserves advertising structure:
sponsor openers, calls to action, spoken URLs, and legal boilerplate. Version 2
adds ASR normalization, phrase-level commercial evidence, openerless candidate
seeds, and position-aware pre/post-roll handling. It still has a conservative
default: a lone URL or brand mention is not an advertisement.

The output contains matched phrases so a false positive can be audited against
the transcript. ``detect`` remains compatible with the v1 positional API used
by ``loo_lexical.py``.
"""

import argparse
import bisect
import json
import os
import re


ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))


OPENER = re.compile(r"""
    (this\s+message\s+comes\s+from)
  | (support\s+for\s+(?:this|the|our)\b[^.?!]{0,90}?\bcome?s?\s+from)
  | ((?:this|the)\s+(?:episode|show|podcast)\s+is\s+(?:sponsored\s+by|brought\s+to\s+you\s+by))
  | (\b(?:is\s+)?sponsored\s+by\b)
  | (brought\s+to\s+you\s+by\b)
  | (paid\s+(?:for\s+)?by\b)
  | (presented?\s+by\b)
  | (\b[\w.-]+\s+presents\b)
""", re.I | re.X)

# CTA is separate from OPENER. In dynamically inserted spots it can be the only
# surviving evidence, but it needs a nearby second signal before it starts a
# mid-episode block.
CTA = re.compile(r"""
    (\b[a-z0-9\-]+\s*\.\s*(?:com|org|net|ai|io)\b)
  | (\bdot\s*(?:com|org|net|ai|io)\b)
  | (\b\w+\.(?:com|org|net|ai|io)\b)
  | (\b(?:d\s*com|dotcom)\b)
  | (\b(?:forward\s+)?slash\s+\w+)
  | (terms\s+(?:and\s+conditions\s+)?apply)
  | (restrictions\s+(?:and\s+exclusions\s+)?apply)
  | (promo\s+code|use\s+code\b)
  | (\d+\s*%\s*off|\bpercent\s+off\b|up\s+to\s+\d+\s*%\s+off)
  | (free\s+(?:trial|audiobook|quote))
  | (download\s+(?:the\s+)?app\b)
  | (listen\s+(?:to|at)\s+(?:the\s+)?(?:free\s+)?(?:audiobook|podcast|show)\b)
  | (find\s+more\s+on\b)
  | (taxes\s+and\s+fees\s+extra)
  | (see\s+\w+\s*\.?\s*(?:com|org)\s+for\s+details)
  | (\b(?:visit|go\s+to)\s+\w+\s*\.?\s*(?:com|org|net|ai|io))
  | (learn\s+more\s+at\b|find\s+out\s+more\s+at\b)
  | (get\s+started\s+at\b|start\s+your\s+free\s+trial\b)
  | (sign\s+up\s+(?:today|now|at)\b)
  | (\bfor\s+full\s+details\b)
  | (available\s+on\s+plus\s+and\s+pro\s+plans)
""", re.I | re.X)

# Phrase-level patterns only. Single brand names, "app", "bank", and
# "business" are frequent editorial words and are intentionally not evidence.
COMMERCIAL_COPY = re.compile(r"""
    (\b(?:new\s+fall\s+arrivals|save\s+big|limited\s+availability)\b)
  | (\bget\s+(?:home\s+)?internet\b)
  | (\b(?:your\s+home|wireless|home)\s+internet\b)
  | (\b(?:wifi|wi-?fi)\s+(?:coverage|service|reaches)\b)
  | (\bnew\s+wireless\s+plan\b)
  | (\b(?:extended\s+)?wi-?fi\s+covered\s+service\b)
  | (\bcover\s+your\s+whole\s+house\b)
  | (\b(?:live\s+without\s+limits|free\s+yourself\s+from|sponsored\s+jobs)\b)
  | (\b(?:built\s+for\s+your\s+business|run\s+your\s+business\s+smarter)\b)
  | (\b(?:licensed\s+provider|delivered\s+right\s+to\s+your\s+door|no\s+insurance\s+necessary)\b)
  | (\b(?:same\s+day\s+coverage|application\s+times\s+and\s+rates\s+may\s+vary)\b)
  | (\b(?:top\s+rated\s+pro|compare\s+prices|hire\s+top\s+rated)\b)
  | ((?:a|an)\s+incredible\s+\w+\s+solution\b)
  | (\binnovative\s+minds?\s+at\b)
  | (\bthis\s+is\s+the\s+love\s+story\s+of\s+real\s+\w+\s+couple\b)
  | (\bwho\s+knew\s+\w+(?:\s+\w+)?\s+could\s+help\b)
  | (\bmore\s+than\s+\d[\d,]*\s+\w+\s+are\s+made\s+using\b)
  | (\bkids\s+really\s+love\s+that\s+playhouse\b)
  | (\byour\s+(?:wi-?fi|wifi)\s+reaches\b)
  | (\bflex\s+alert\b|pre-?cooling\s+before\b|\bthe\s+power\s+is\s+ours\b)
  | (\bso\s+good(?:,?\s+so\s+good){2,}\b)
""", re.I | re.X)


# The old numeric defaults remain the starting point for the leave-one-out
# sweep. v2's important change is the evidence model and seed strategy.
LOOKAHEAD = 16
MERGE_GAP = 3
MIN_SEC = 8.0


def normalize(text):
    """Normalize common spellings produced by SpeechTranscriber."""
    value = (text or "").lower().replace("’", "'").replace("`", "'")
    value = value.replace("&", " and ")
    value = re.sub(r"\bforward\s+slash\b", " slash ", value)
    value = re.sub(r"\bdotcom\b", "dot com", value)
    value = re.sub(r"\bdcom\b", "d com", value)
    value = re.sub(r"\s+", " ", value)
    return value.strip()


def _hits(pattern, text):
    return [match.group(0) for match in pattern.finditer(text)]


def evidence(text, metadata_terms=()):
    """Return weighted evidence and the phrases that caused it."""
    value = normalize(text)
    openers = _hits(OPENER, value)
    ctas = _hits(CTA, value)
    commercial = _hits(COMMERCIAL_COPY, value)
    metadata = []
    for term in metadata_terms:
        term = normalize(term)
        if len(term) >= 3 and re.search(r"\b" + re.escape(term) + r"\b", value):
            metadata.append(term)

    # An opener is strongest. Commercial copy counts as a bridge, but all
    # non-edge candidates still need a cluster or an explicit opener.
    score = len(openers) * 5 + len(ctas) * 3 + len(commercial) * 2 + len(metadata) * 2
    return {
        "score": score,
        "opener": bool(openers),
        "openers": openers,
        "ctas": ctas,
        "commercial": commercial,
        "metadata": metadata,
        "hard": bool(openers or ctas or commercial or metadata),
    }


def _has_nearby_evidence(segments, signals, index, radius=60.0, times=None):
    """Check a time window in O(log n), important for the parameter sweep."""
    if times is None:
        times = [segment["start"] for segment in segments]
    lo = bisect.bisect_left(times, times[index] - radius)
    hi = bisect.bisect_right(times, times[index] + radius)
    return any(i != index and signals[i]["hard"] for i in range(lo, hi))


def _grow(seed, segments, signals, lookahead):
    """Grow over the nearest evidence window in both directions."""
    start = end = seed
    j = seed
    while j > 0:
        prior = [i for i in range(max(0, j - lookahead), j) if signals[i]["hard"]]
        if not prior:
            break
        start = max(prior)
        j = start
    j = seed
    while j < len(segments) - 1:
        following = [i for i in range(j + 1, min(len(segments), j + lookahead + 1))
                     if signals[i]["hard"]]
        if not following:
            break
        end = max(following)
        j = end
    return start, end


def _edge_seeds(segments, signals, times=None):
    """Seed pre-roll/post-roll candidates when no opener is spoken."""
    if not segments:
        return []
    seeds = []
    early = [i for i, segment in enumerate(segments)
             if segment["start"] <= 60.0 and signals[i]["hard"]]
    if early and (signals[early[0]]["opener"] or
                  _has_nearby_evidence(segments, signals, early[0], times=times)):
        seeds.append(0)

    finish = segments[-1]["end"]
    late = [i for i, segment in enumerate(segments)
            if segment["end"] >= finish - 120.0 and signals[i]["hard"]]
    if late and (signals[late[-1]]["opener"] or
                 _has_nearby_evidence(segments, signals, late[-1], 90.0, times=times)):
        seeds.append(late[0])
    return seeds


def detect(segments, lookahead=LOOKAHEAD, merge_gap=MERGE_GAP, min_sec=MIN_SEC,
           metadata=None):
    """Detect ad blocks from transcript segments.

    ``metadata`` may be a dict containing ``sponsorTerms`` or a list of terms.
    It is optional and never required for the parser to operate.
    """
    if not segments:
        return []
    if isinstance(metadata, dict):
        metadata_terms = metadata.get("sponsorTerms", []) or []
    elif isinstance(metadata, (list, tuple)):
        metadata_terms = metadata
    else:
        metadata_terms = []
    signals = [evidence(segment.get("text", ""), metadata_terms)
               for segment in segments]
    times = [segment["start"] for segment in segments]

    seeds = [i for i, signal in enumerate(signals) if signal["opener"]]
    for i, signal in enumerate(signals):
        if signal["opener"] or not signal["hard"]:
            continue
        if _has_nearby_evidence(segments, signals, i, times=times) and (
                signal["ctas"] or signal["commercial"] or signal["metadata"]):
            seeds.append(i)
    seeds.extend(_edge_seeds(segments, signals, times))

    blocks = [_grow(seed, segments, signals, lookahead)
              for seed in sorted(set(seeds))]
    merged = []
    for block in sorted(blocks):
        if merged and block[0] - merged[-1][1] <= merge_gap:
            merged[-1][1] = max(merged[-1][1], block[1])
        else:
            merged.append(list(block))

    output = []
    for start, end in merged:
        start_sec, end_sec = segments[start]["start"], segments[end]["end"]
        block_signals = signals[start:end + 1]
        opener_hits = sum(1 for signal in block_signals if signal["opener"])
        cta_hits = sum(len(signal["ctas"]) for signal in block_signals)
        commercial_hits = sum(len(signal["commercial"]) for signal in block_signals)
        edge = start_sec <= 1.0 or end_sec >= segments[-1]["end"] - 1.0
        strong = opener_hits > 0 or cta_hits >= 2 or commercial_hits >= 2
        if not strong and not (edge and (cta_hits or commercial_hits)):
            continue
        if end_sec - start_sec < min_sec and not (edge and strong):
            continue
        phrases = []
        for signal in block_signals:
            phrases.extend(signal["openers"] + signal["ctas"] + signal["commercial"])
        output.append({
            "startLine": start,
            "endLine": end,
            "startSec": round(start_sec, 2),
            "endSec": round(end_sec, 2),
            "category": "lexical",
            "advertiser": "",
            "confidence": 100,
            "openerHits": opener_hits,
            "ctaHits": cta_hits,
            "commercialHits": commercial_hits,
            "evidence": phrases[:24],
        })
    return output


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--manifest", help="top-100 manifest; use its transcript paths")
    parser.add_argument("--out", help="output JSON path")
    args = parser.parse_args()
    outdir = os.path.join(ROOT, "data", "analysis")
    results = {}

    if args.manifest:
        with open(os.path.abspath(args.manifest), encoding="utf-8") as handle:
            manifest = json.load(handle)
        for row in manifest.get("episodes", []):
            slug = row.get("slug", "")
            transcript_path = os.path.join(ROOT, row.get("transcript", ""))
            if not slug or not os.path.exists(transcript_path):
                print(f"{slug or '<missing slug>':16} skipped (transcript unavailable)")
                continue
            with open(transcript_path, encoding="utf-8") as handle:
                transcript = json.load(handle)
            ads = detect(transcript["segments"], metadata=row)
            results[slug] = {
                "slug": slug,
                "rank": row.get("rank"),
                "audioDurationSec": transcript["audioDurationSec"],
                "ads": ads,
            }
            total = sum(ad["endSec"] - ad["startSec"] for ad in ads)
            print(f"r{int(row.get('rank', 0)):03d} {slug:58} {len(ads):2d} blocks {total:7.1f}s")
        output = args.out or os.path.join(ROOT, "data", "analysis", "top100_lexical.json")
    else:
        for slug in ["indicator", "everyday-things", "p1-matt-tommy", "waveform"]:
            path = os.path.join(ROOT, "data", "transcripts", slug + ".json")
            with open(path, encoding="utf-8") as handle:
                transcript = json.load(handle)
            ads = detect(transcript["segments"])
            results[slug] = {"slug": slug, "audioDurationSec": transcript["audioDurationSec"], "ads": ads}
            total = sum(ad["endSec"] - ad["startSec"] for ad in ads)
            print(f"{slug:16} {len(ads)} blocks {total:7.1f}s "
                  f"({total / transcript['audioDurationSec'] * 100:5.1f}%)")
        output = args.out or os.path.join(outdir, "lexical_baseline.json")

    with open(output, "w", encoding="utf-8") as handle:
        json.dump(results, handle, indent=2)


if __name__ == "__main__":
    main()
