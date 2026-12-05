"""Combine several sampled answers into one chapter list.

A start is kept when enough samples put a start within one sentence of it.
Each kept chapter's type is the time-weighted majority over samples, and its
title is the medoid of the titles samples gave there. Every start keeps its
vote fraction, which training uses as a soft target.
"""

from collections import Counter
import itertools
import math

from structure_labels.validate import repair

TOLERANCE = 1  # sentences
KEEP_FRACTION = 5 / 8


def _first_open(meta):
    return next((i for i, ad in enumerate(meta["ad"]) if not ad), None)


def _support(position, starts_per_sample):
    return sum(any(abs(position - s) <= TOLERANCE for s in starts) for starts in starts_per_sample)


def _words(title):
    return set(title.casefold().split())


def _medoid(titles):
    titles = [t for t in titles if t]
    if not titles:
        return ""
    if len(titles) <= 2:
        return Counter(titles).most_common(1)[0][0]

    def jaccard(a, b):
        wa, wb = _words(a), _words(b)
        return len(wa & wb) / len(wa | wb) if wa | wb else 1.0

    return max(titles, key=lambda t: (sum(jaccard(t, o) for o in titles), -len(t)))


def _type_per_sentence(answer, n):
    out = [None] * n
    chapters = answer["chapters"]
    for k, c in enumerate(chapters):
        end = chapters[k + 1]["start"] if k + 1 < len(chapters) else n
        for i in range(c["start"], end):
            out[i] = c["type"]
    return out


def boundary_f1(a, b):
    """Agreement of two start sets, matching starts within the tolerance."""
    if not a and not b:
        return 1.0
    if not a or not b:
        return 0.0
    hits_a = sum(any(abs(x - y) <= TOLERANCE for y in b) for x in a)
    hits_b = sum(any(abs(y - x) <= TOLERANCE for x in a) for y in b)
    precision, recall = hits_a / len(a), hits_b / len(b)
    return 0.0 if precision + recall == 0 else 2 * precision * recall / (precision + recall)


def agreement(samples, first_open):
    sets = [{c["start"] for c in s["chapters"]} - {first_open} for s in samples]
    pairs = list(itertools.combinations(sets, 2))
    return sum(boundary_f1(a, b) for a, b in pairs) / len(pairs) if pairs else None


def combine(samples: list[dict], greedy: dict | None, meta: dict, requested: int) -> dict:
    """``samples`` and ``greedy`` are answers already normalized by ``check``."""
    n = len(meta["ad"])
    first_open = _first_open(meta)
    report = {"samples_requested": requested, "samples_valid": len(samples),
              "agreement": agreement(samples, first_open)}
    if first_open is None:
        return {**report, "method": "all_ads", "chapters": [], "suspected_ads": []}
    pool = samples or ([greedy] if greedy else [])
    if not pool:
        return {**report, "method": "failed", "chapters": [], "suspected_ads": []}

    starts_per_sample = [{c["start"] for c in s["chapters"]} for s in pool]
    exact = Counter(s for starts in starts_per_sample for s in starts)
    needed = max(1, math.ceil(KEEP_FRACTION * requested)) if samples else 1
    kept = {first_open: 1.0}
    candidates = sorted(exact, key=lambda p: (-_support(p, starts_per_sample), -exact[p], p))
    for p in candidates:
        if any(abs(p - q) <= 2 * TOLERANCE for q in kept):
            continue
        support = _support(p, starts_per_sample)
        if support >= needed:
            kept[p] = support / max(requested, len(pool))

    starts = sorted(kept)
    per_sample_types = [_type_per_sentence(s, n) for s in pool]
    weight = [0.0 if meta["ad"][i] else max(0.01, meta["ends"][i] - meta["starts"][i]) for i in range(n)]
    chapters = []
    for k, start in enumerate(starts):
        end = starts[k + 1] if k + 1 < len(starts) else n
        tally = Counter()
        for types in per_sample_types:
            for i in range(start, end):
                if types[i]:
                    tally[types[i]] += weight[i]
        kind = tally.most_common(1)[0][0] if tally else "content"
        titles = [c["title"] for s in pool + ([greedy] if greedy else [])
                  for c in s["chapters"] if abs(c["start"] - start) <= TOLERANCE and c["type"] == kind]
        if kind == "content" and not any(titles):
            titles = [c["title"] for s in pool for c in s["chapters"]
                      if c["type"] == "content" and start <= c["start"] < end]
        chapters.append({"start": start, "type": kind, "title": _medoid(titles),
                         "votes": round(kept[start], 3)})

    flagged = Counter(i for s in pool for i in s.get("suspected_ads", []))
    suspected = sorted(i for i, c in flagged.items() if c * 2 >= len(pool))
    votes = {c["start"]: c["votes"] for c in chapters}
    fixed, errors = repair({"chapters": chapters, "suspected_ads": suspected}, meta)
    if not errors:
        # A merged-away start drops out; the survivors keep their votes.
        for c in fixed["chapters"]:
            c["votes"] = votes.get(c["start"], 1.0)
        return {**report, "method": "vote", **fixed}

    # Voting can produce a rule break (a kept start leaves a too-short
    # chapter). Fall back to one coherent answer rather than patching.
    fallback = greedy or max(pool, key=lambda s: sum(
        boundary_f1({c["start"] for c in s["chapters"]}, o) for o in starts_per_sample))
    votes = {c["start"]: round(_support(c["start"], starts_per_sample) / max(requested, len(pool)), 3)
             for c in fallback["chapters"]}
    votes[first_open] = 1.0
    return {**report, "method": "greedy" if fallback is greedy else "best_sample",
            "vote_errors": errors,
            "chapters": [{**c, "votes": votes[c["start"]]} for c in fallback["chapters"]],
            "suspected_ads": fallback.get("suspected_ads", [])}
