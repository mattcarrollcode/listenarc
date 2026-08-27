#!/usr/bin/env python3
"""Model-free lexical advertisement detector, version 3.

The transcriber often mangles brand names but preserves advertising structure:
sponsor speech acts, calls to action, offers, and legal boilerplate. Version 3
was derived from the read-only v3/v4 model corpora. It separates strong purchase
actions from bare URLs, adds explicit sponsor speech acts, and rejects common
counterfactual/reporting contexts. A repeated URL or self-promotion link cannot
seed a block by itself.

The output contains matched phrases so a false positive can be audited against
the transcript. ``detect`` remains compatible with the v1 positional API used
by ``loo_lexical.py``.
"""

import argparse
import bisect
import json
import math
import os
import re


ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
VERSION = "lexical-v3"


EXPLICIT_OPENER = re.compile(r"""
    (this\s+message\s+comes\s+from)
  | (support\s+for\s+(?:this|the|our)\b[^.?!]{0,90}?\bcome?s?\s+from)
  | ((?:this|the|today'?s)\s+(?:portion\s+of\s+(?:this|the|today'?s)\s+)?(?:episode|show|podcast|video)\s+(?:is|was)\s+(?:sponsored\s+by|brought\s+to\s+you\s+by))
  | ((?:this|today'?s)\s+(?:portion|segment)\s+(?:is|was)\s+(?:sponsored\s+by|brought\s+to\s+you\s+by))
  | (today'?s\s+sponsors?\b)
  | ((?:thanks|thank\s+you)(?:\s+to)?\b[^.?!]{0,80}?\bfor\s+sponsor(?:ing|ship)\b)
  | (thank\s+you\s+to\s+(?:our|the)\s+sponsors?\b)
  | (\bwe\s+(?:do\s+)?have\s+(?:some\s+|a\s+few\s+)?sponsors?\b)
  | (\ba\s+(?:quick\s+)?word\s+from\s+(?:our\s+)?sponsors?\b)
  | ((?:this|today'?s)\s+episode\s+of\b[^.?!]{0,60}?\b(?:is|was)\s+presented\s+by\b)
  | (\bour\s+sponsor\b[^.?!]{0,60}?\bcomes?\s+in\b)
  | (\bwe(?:'|’)?ve\s+partnered\s+with\b[^.?!]{0,80}?\bto\s+sponsor\b)
""", re.I | re.X)

# These phrases are useful but also occur in reporting and conversation. They
# seed only with independent offer/pitch evidence inside the candidate.
WEAK_OPENER = re.compile(r"""
    (\b(?:is\s+)?sponsored\s+by\b)
  | (brought\s+to\s+you\s+by\b)
  | (paid\s+(?:for\s+)?by\b)
  | (presented?\s+by\b)
  | (\b(?!(?:it|that|this|those|these|he|she|somebody|individual|opening)\b)[\w.-]{3,}\s+presents\b)
""", re.I | re.X)

# CTA is separate from OPENER. In dynamically inserted spots it can be the only
# surviving evidence, but it needs a nearby second signal before it starts a
# mid-episode block.
CTA = re.compile(r"""
    (terms\s+(?:and\s+conditions\s+)?apply)
  | (restrictions\s+(?:and\s+exclusions\s+)?apply)
  | (rules\s+and\s+restrictions\s+(?:may\s+)?apply)
  | (promo\s+code|use\s+code\b)
  | (\d+\s*%\s*off|\bpercent\s+off\b|up\s+to\s+\d+\s*%\s+off)
  | (\b\d+\s*%\s+off\b[^.?!]{0,45}\bfirst\s+(?:order|purchase|box)\b)
  | (\bfree\s+shipping\b)
  | (free\s+(?:trial|audiobook|quote))
  | (download\s+(?!(?:these|those|other|any)\b)[^.?!]{0,50}\bapp\b)
  | (listen\s+(?:to|at)\s+(?:the\s+)?(?:free\s+)?(?:audiobook|podcast|show)\b)
  | (find\s+more\s+on\b)
  | (taxes\s+and\s+fees\s+extra)
  | (learn\s+more\s+at\b|find\s+out\s+more\s+at\b)
  | (get\s+started\s+at\b|start\s+your\s+free\s+trial\b)
  | (sign\s+up\s+(?:today|now|at)\b)
  | (\bregister\s+(?:now|today|for\s+free)(?:\s+at)?\b)
  | (\bfor\s+full\s+details\b)
  | (available\s+on\s+plus\s+and\s+pro\s+plans)
  | (\b(?:scan|use|open)\s+(?:the\s+|this\s+|that\s+)?qr\s+code\b)
  | (\b(?:save|get)\s+\d+\s*%\s+on\s+your\s+first\s+(?:order|purchase|box)\b)
  | (\bget\s+started\s+building\s+for\s+free\s+today\b)
  | (\b(?:try|get)\s+it\s+for\s+free\s+today\s+at\b)
""", re.I | re.X)

ACTION_CTA = re.compile(r"""
    (see\s+(?:[a-z0-9][a-z0-9-]*\.)+(?:com|org)\s+for\s+details)
  | (\b(?:visit|go\s+to|head\s+to|check\s+out)\s+(?:[a-z0-9][a-z0-9-]*\.)+(?:com|org|net|ai|io|app|co|pro|bio)\b)
  | (\b(?:visit|go\s+to|head\s+to|check\s+out)\s+[a-z0-9][a-z0-9-]+\s+(?:dot|d)\s+(?:com|org|net|ai|io|app|co|pro|bio)\b)
  | (\bclick\s+(?:on\s+)?(?:the\s+)?link\s+(?:down\s+)?below\b)
""", re.I | re.X)

# Domains are retained as boundary/audit evidence after a candidate is armed;
# they never seed or qualify a block by themselves.
# Literal punctuation is mandatory: the v2 optional-dot action rule turned
# conversational "go to jail" into the synthetic domain "j.ai".
URL = re.compile(r"""
    (\b(?:[a-z0-9][a-z0-9-]*\.)+(?:com|org|net|ai|io|app|co|pro|bio)\b)
  | (\bdot\s+(?:com|org|net|ai|io|app|co|pro|bio)\b)
  | (\b(?:d\s*com|dotcom)\b)
""", re.I | re.X)

VETO = re.compile(r"""
    (\b(?:would|could|might|may)\s+(?:be\s+)?sponsored\s+by\b)
  | (\bif\b[^.?!]{0,80}\bsponsored\s+by\b)
  | (\b(?:do\s+not|don'?t|does\s+not|doesn'?t|never)\b[^.?!]{0,70}\b(?:sponsor|sponsorships?)\b)
  | (\bsponsored\s+(?:tweet|post|content)\b)
  | (\bteams?\b[^.?!]{0,50}\bsponsored\s+by\b)
  | (\bpaid\s+by\s+(?:consumers|customers|families|patients|people|taxpayers|the\s+public)\b)
""", re.I | re.X)

SELF_PROMO = re.compile(r"""
    (\bpatreon\b)
  | (\bfan\s+club\b)
  | (\bchannel\s+members?\b)
  | (\b(?:our|my|the\s+show'?s)\s+(?:merch|store|newsletter|membership)\b)
  | (\b(?:support|fund)\s+(?:us|me|our|my|this\s+(?:show|channel|work))\b)
  | (\b(?:tour|live\s+show|tickets?)\b)
""", re.I | re.X)

# Phrase-level patterns only. Single brand names, "app", "bank", and
# "business" are frequent editorial words and are intentionally not evidence.
COMMERCIAL_COPY = re.compile(r"""
    (\b(?:new\s+fall\s+arrivals|save\s+big|limited\s+availability)\b)
  | (\bget\s+home\s+internet\b)
  | (\b(?:your\s+home|wireless|home)\s+internet\b)
  | (\b(?:wifi|wi-?fi)\s+(?:coverage|service|reaches)\b)
  | (\bnew\s+wireless\s+plan\b)
  | (\b(?:extended\s+)?wi-?fi\s+covered\s+service\b)
  | (\bcover\s+your\s+whole\s+house\b)
  | (\b(?:live\s+without\s+limits|free\s+yourself\s+from|sponsored\s+jobs)\b)
  | (\b(?:built\s+for\s+your\s+business|run\s+your\s+business\s+smarter)\b)
  | (\b(?:licensed\s+provider|delivered\s+right\s+to\s+your\s+door|no\s+insurance\s+necessary)\b)
  | (\b(?:same\s+day\s+coverage|application\s+times\s+and\s+rates\s+may\s+vary)\b)
  | (\bsave\s+you\s+hundreds\s+on\s+car\s+insurance\b)
  | (\bget\s+your\s+llc\s+filed\b)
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

# These phrases are useful inside a larger pitch but common enough in ordinary
# conversation that they cannot be the only independent qualifying evidence.
WEAK_OFFER = re.compile(r"^(?:promo\s+code|use\s+code|free\s+shipping)$", re.I)
WEAK_COMMERCIAL = re.compile(
    r"(?:\bhome\s+internet\b|\bso\s+good\b|\bincredible\b.+\bsolution\b)", re.I)


# Numeric defaults remain compatible with the leave-one-out sweep; v3 changes
# evidence typing and safety gates rather than tuning them on a held-out set.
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


def _round2(value):
    """Canonical positive-time rounding shared with the Swift port."""
    return math.floor(float(value) * 100.0 + 0.5) / 100.0


def evidence(text, metadata_terms=(), following_text=""):
    """Return weighted evidence and the phrases that caused it."""
    value = normalize(text)
    if VETO.search(value):
        return {
            "score": 0, "opener": False, "explicitOpener": False,
            "openers": [], "ctas": [], "actionCtas": [], "urls": [],
            "commercial": [], "metadata": [], "anchor": False, "hard": False,
        }
    explicit_openers = _hits(EXPLICIT_OPENER, value)
    if following_text:
        following = normalize(following_text)
        joined = f"{value} {following}".strip()
        if not VETO.search(joined):
            current_hits = {hit.casefold() for hit in explicit_openers}
            following_hits = {hit.casefold() for hit in _hits(EXPLICIT_OPENER, following)}
            for hit in _hits(EXPLICIT_OPENER, joined):
                folded = hit.casefold()
                if folded not in current_hits and folded not in following_hits:
                    explicit_openers.append(hit)
    weak_openers = _hits(WEAK_OPENER, value)
    openers = explicit_openers + weak_openers
    ctas = _hits(CTA, value)
    action_ctas = _hits(ACTION_CTA, value)
    urls = _hits(URL, value)
    commercial = _hits(COMMERCIAL_COPY, value)
    if SELF_PROMO.search(value):
        # Creator subscriptions, merch, tours, and donation links are useful
        # product features but are not paid third-party spots.
        ctas, action_ctas, urls, commercial = [], [], [], []
    metadata = []
    for term in metadata_terms:
        term = normalize(term)
        if len(term) >= 3 and re.search(r"\b" + re.escape(term) + r"\b", value):
            metadata.append(term)

    # An opener is strongest. Commercial copy counts as a bridge, but all
    # non-edge candidates still need a cluster or an explicit opener.
    score = (len(explicit_openers) * 6 + len(weak_openers) * 4 +
             len(ctas) * 3 + len(action_ctas) * 2 +
             len(commercial) * 2 + len(metadata) * 2)
    anchor = bool(openers or ctas or commercial or metadata)
    return {
        "score": score,
        "opener": bool(openers),
        "explicitOpener": bool(explicit_openers),
        "openers": openers,
        "ctas": ctas,
        "actionCtas": action_ctas,
        "urls": urls,
        "commercial": commercial,
        "metadata": metadata,
        # Bare domains may extend an armed candidate but never seed one.
        "anchor": anchor,
        "hard": bool(anchor or action_ctas or urls),
    }


def _has_nearby_evidence(segments, signals, index, radius=60.0, times=None):
    """Check a time window in O(log n), important for the parameter sweep."""
    if times is None:
        times = [segment["start"] for segment in segments]
    lo = bisect.bisect_left(times, times[index] - radius)
    hi = bisect.bisect_right(times, times[index] + radius)
    return any(i != index and signals[i]["hard"] for i in range(lo, hi))


def _growth_evidence(signals, times, source, target):
    """Return whether target evidence may extend the current candidate.

    Anchor evidence retains the canonical line-window behavior. A URL or
    action-only boundary hint is much weaker and must be immediately adjacent
    in both transcript and time. This prevents a valid opener from chaining
    through sparse editorial URL mentions.
    """
    line_gap = abs(target - source)
    time_gap = abs(times[target] - times[source])
    if signals[target].get("anchor", False):
        return True
    return (signals[source].get("anchor", False) and signals[target]["hard"] and
            line_gap <= 16 and time_gap <= 45.0)


def _grow(seed, segments, signals, lookahead, times=None):
    """Grow over nearby evidence in both directions."""
    if times is None:
        times = [segment["start"] for segment in segments]
    start = end = seed
    j = seed
    while j > 0:
        prior = [i for i in range(max(0, j - lookahead), j)
                 if _growth_evidence(signals, times, j, i)]
        if not prior:
            break
        start = max(prior)
        j = start
    j = seed
    while j < len(segments) - 1:
        following = [i for i in range(j + 1, min(len(segments), j + lookahead + 1))
                     if _growth_evidence(signals, times, j, i)]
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
             if segment["start"] <= 60.0 and signals[i].get("anchor", signals[i]["hard"])]
    if early and (signals[early[0]]["opener"] or
                  _has_nearby_evidence(segments, signals, early[0], times=times)):
        # Preserve a genuine pre-roll boundary only when corroboration begins
        # in the first ten seconds. Later insertions must not eat the intro.
        seeds.append(0 if segments[early[0]]["start"] <= 10.0 else early[0])

    finish = segments[-1]["end"]
    late = [i for i, segment in enumerate(segments)
            if segment["end"] >= finish - 120.0 and signals[i].get("anchor", signals[i]["hard"])]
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
    signals = [evidence(segment.get("text", ""), metadata_terms,
                        segments[index + 1].get("text", "")
                        if index + 1 < len(segments) else "")
               for index, segment in enumerate(segments)]
    times = [segment["start"] for segment in segments]

    seeds = [i for i, signal in enumerate(signals) if signal["explicitOpener"]]
    for i, signal in enumerate(signals):
        if signal["explicitOpener"] or not signal["hard"]:
            continue
        # Weak generic sponsor language must have a pitch/action nearby. Strong
        # CTA/commercial clusters can still recover openerless inserted spots.
        nearby = _has_nearby_evidence(segments, signals, i, times=times)
        if signal["opener"] and nearby and (
                signal["ctas"] or signal["commercial"] or signal["metadata"]):
            seeds.append(i)
        elif not signal["opener"] and nearby and (
                signal["ctas"] or signal["commercial"] or signal["metadata"]):
            seeds.append(i)
    seeds.extend(_edge_seeds(segments, signals, times))

    blocks = [_grow(seed, segments, signals, lookahead, times)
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
        explicit_opener_hits = sum(1 for signal in block_signals
                                   if signal["explicitOpener"])
        offer_phrases = {phrase.casefold() for signal in block_signals
                         for phrase in signal["ctas"]}
        action_phrases = {phrase.casefold() for signal in block_signals
                          for phrase in signal["actionCtas"]}
        commercial_phrases = {phrase.casefold() for signal in block_signals
                              for phrase in signal["commercial"]}
        strong_offer_hits = sum(not WEAK_OFFER.search(phrase)
                                for phrase in offer_phrases)
        strong_commercial_hits = sum(not WEAK_COMMERCIAL.search(phrase)
                                     for phrase in commercial_phrases)
        cta_hits = sum(len(signal["ctas"]) + len(signal["actionCtas"])
                       for signal in block_signals)
        commercial_hits = len(commercial_phrases)
        weak_opener_hits = opener_hits - explicit_opener_hits
        strong = (explicit_opener_hits > 0 or
                  (weak_opener_hits > 0 and
                   (len(offer_phrases) + commercial_hits) > 0) or
                  (len(offer_phrases) >= 2 and strong_offer_hits >= 1) or
                  (commercial_hits >= 2 and strong_commercial_hits >= 1) or
                  (len(offer_phrases) >= 1 and commercial_hits >= 1) or
                  (len(offer_phrases) >= 1 and len(action_phrases) >= 1) or
                  (len(action_phrases) >= 1 and commercial_hits >= 2))
        if not strong:
            continue
        if end_sec - start_sec < min_sec:
            continue
        phrases = []
        for signal in block_signals:
            phrases.extend(signal["openers"] + signal["ctas"] + signal["actionCtas"] +
                           signal["urls"] + signal["commercial"])
        output.append({
            "startLine": start,
            "endLine": end,
            "startSec": _round2(start_sec),
            "endSec": _round2(end_sec),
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
