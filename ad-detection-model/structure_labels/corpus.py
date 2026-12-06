"""Build ``structure-corpus-v1``: typed chapters over every v1 episode.

The package holds labels only. Transcripts stay in ``text-corpus-v1``, whose
inventory hash the manifest pins. Each eligible episode gets one file:

- ``chapters``: Gemma 4's voted chapters plus the corpus ads, covering every
  word (all 822 voted episodes and the 2 that are all ads);
- ``ads_only``: the corpus ads, with every other word in ``unknown`` spans.
  Training uses these only for ad versus the rest, so the ad side keeps all
  episodes, the long ones included.

Episodes held out for chapter evaluation (the reviewed pilot episodes and the
publisher-chaptered ones) are marked, not removed: training skips them.
"""

import argparse
from collections import Counter, defaultdict
import hashlib
import json
from pathlib import Path
import statistics

from structure_labels import TAXONOMY_VERSION
from structure_labels import episodes as E

VERSION = "structure-corpus-v1"
CHAPTER_METHODS = {"vote", "all_ads"}


def ads_only(ep: E.LabelEpisode) -> list[dict]:
    """Corpus ads as chapters; the words between them are ``unknown``."""
    spans: list[dict] = []
    chapter = -1
    for s in ep.sentences:
        kind = "ad" if s.ad is not None else "unknown"
        new_ad = s.ad is not None and s.index == ep.ads[s.ad].first_sentence
        if spans and spans[-1]["type"] == kind and not new_ad:
            spans[-1].update(last_word_id=s.last_word_id, end=round(s.end, 2))
            continue
        chapter += 1
        span = {"chapter": chapter, "type": kind, "title": "",
                "first_word_id": s.first_word_id, "last_word_id": s.last_word_id,
                "start": round(s.start, 2), "end": round(s.end, 2)}
        if kind == "ad":
            span.update(title=ep.ads[s.ad].sponsor or "", source="corpus",
                        chapter_start=True, votes=1.0)
        spans.append(span)
    return spans


def check(ep: E.LabelEpisode, words: list[str], spans: list[dict], status: str) -> None:
    """Coverage, order, exact corpus ads and titles; raises on any failure."""
    position = {w: i for i, w in enumerate(words)}
    expected = 0
    for span in spans:
        first, last = position[span["first_word_id"]], position[span["last_word_id"]]
        if first != expected or last < first:
            raise ValueError(f"{ep.episode_id}: span {span['chapter']} leaves a gap or overlaps")
        expected = last + 1
    if expected != len(words):
        raise ValueError(f"{ep.episode_id}: the last {len(words) - expected} words are uncovered")
    ads = [(s["first_word_id"], s["last_word_id"]) for s in spans if s["type"] == "ad"]
    corpus = [(a.first_word_id, a.last_word_id) for a in ep.ads]
    if ads != corpus:
        raise ValueError(f"{ep.episode_id}: ad chapters differ from the v1 annotation")
    if status == "chapters":
        if any(s["type"] == "unknown" for s in spans):
            raise ValueError(f"{ep.episode_id}: unknown span in a labeled episode")
        if any(s["type"] == "content" and not s["title"].strip() for s in spans):
            raise ValueError(f"{ep.episode_id}: content chapter without a title")


def sha256(path: Path) -> str:
    return hashlib.sha256(path.read_bytes()).hexdigest()


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--data", type=Path, default=Path("data"))
    parser.add_argument("--labels", type=Path, default=Path("runs/structure/full"),
                        help="collected labeling run (job.json, examples/records.jsonl)")
    parser.add_argument("--pilot", type=Path, default=Path("runs/structure/pilot"),
                        help="pilot run, for its reviewed episodes")
    parser.add_argument("--out", type=Path, default=None)
    args = parser.parse_args()
    out = args.out or args.data / VERSION
    if out.exists():
        raise SystemExit(f"{out} exists; build into a fresh directory")

    cat = E.catalog(args.data)
    job = json.loads((args.labels / "job.json").read_text())
    pilot = json.loads((args.pilot / "job.json").read_text())
    records = {}
    for line in (args.labels / job["variants"][0] / "records.jsonl").open():
        r = json.loads(line)
        records[r["episode_id"]] = r
    ids = lambda rows: [r if isinstance(r, str) else r["episode_id"] for r in rows]
    too_long = set(ids(job["skipped_too_long"]))
    held = {"review": set(ids(pilot["review"])), "publisher": set(ids(job["publisher_episodes"]))}

    (out / "episodes").mkdir(parents=True)
    rows, skipped = [], {}
    for episode_id in sorted(cat.roles):
        try:
            ep = E.load(cat, episode_id)
        except ValueError as error:
            skipped[episode_id] = str(error)
            continue
        transcript, _ = cat._payload(episode_id)
        words = [w["id"] for seg in transcript["segments"] for w in seg["words"]]
        r = records.get(episode_id)
        if r is not None and r["method"] in CHAPTER_METHODS:
            status, spans = "chapters", r["chapters"]
        else:
            status, spans = "ads_only", ads_only(ep)
        check(ep, words, spans, status)
        evaluation = sorted(k for k, v in held.items() if episode_id in v) \
            if status == "chapters" else []
        doc = {"episode_id": episode_id, "role": ep.role, "taxonomy": TAXONOMY_VERSION,
               "status": status, "held_out": evaluation,
               "why_ads_only": None if status == "chapters" else
               "prompt too long for any TPU" if episode_id in too_long else
               "no usable Gemma 4 answer" if r is None else f"labeling method {r['method']}",
               "agreement": r.get("agreement") if status == "chapters" else None,
               "suspected_ads": r.get("suspected_ads", []) if status == "chapters" else [],
               "duration": ep.duration, "chapters": spans}
        (out / "episodes" / f"{episode_id}.json").write_text(json.dumps(doc, indent=1) + "\n")
        rows.append(doc)

    # A small report on what the labels look like and what they cover.
    chapters = [d for d in rows if d["status"] == "chapters"]
    per_hour = defaultdict(list)
    for d in chapters:
        counts = Counter(s["type"] for s in d["chapters"] if s.get("chapter_start"))
        for t in ("teaser", "intro", "content", "ad", "promo", "housekeeping", "outro"):
            per_hour[t].append(counts[t] / max(d["duration"] / 3600, 1 / 60))
    titles = [len(s["title"].split()) for d in chapters for s in d["chapters"]
              if s["type"] == "content" and s.get("chapter_start")]
    votes = [s["votes"] for d in chapters for s in d["chapters"]
             if s.get("chapter_start") and s["type"] != "ad"]
    hours = lambda ds: [d["duration"] / 3600 for d in ds]
    bucket = lambda h: "under 1 h" if h < 1 else "1-2 h" if h < 2 else "over 2 h"
    report = {
        "episodes": len(rows), "skipped_ineligible": len(skipped),
        "status": dict(Counter(d["status"] for d in rows)),
        "chapters_by_role": dict(Counter(d["role"] for d in chapters)),
        "chapters_for_training_by_role": dict(Counter(d["role"] for d in chapters
                                                      if not d["held_out"])),
        "held_out": {k: sum(k in d["held_out"] for d in rows) for k in held},
        "ads_only_reasons": dict(Counter(d["why_ads_only"] for d in rows if d["why_ads_only"])),
        "chapter_starts_per_hour_median": {t: round(statistics.median(v), 2)
                                           for t, v in per_hour.items()},
        "content_title_words": {"median": statistics.median(titles), "max": max(titles)},
        "start_votes": {"median": statistics.median(votes),
                        "share_below_0.75": round(sum(v < 0.75 for v in votes) / len(votes), 3)},
        "duration_hours_median": {"chapters": round(statistics.median(hours(chapters)), 2),
                                  "ads_only": round(statistics.median(
                                      hours([d for d in rows if d["status"] == "ads_only"])), 2)},
        "duration_buckets": {s: dict(Counter(bucket(h) for h in hours(
            [d for d in rows if d["status"] == s]))) for s in ("chapters", "ads_only")},
    }
    (out / "report.json").write_text(json.dumps(report, indent=1) + "\n")
    manifest = {
        "version": VERSION, "taxonomy": TAXONOMY_VERSION,
        "source": {"corpus": "text-corpus-v1",
                   "corpus_inventory_sha256": sha256(args.data / "text-corpus-v1" / "SHA256SUMS.json")},
        "labels": {"model": job["model"], "variant": job["variants"][0],
                   "samples": job["samples"], "queue_sha256": job["queue_sha256"],
                   "records_sha256": sha256(args.labels / job["variants"][0] / "records.jsonl")},
        "skipped_ineligible": skipped,
        "files": len(rows),
    }
    (out / "manifest.json").write_text(json.dumps(manifest, indent=1) + "\n")
    inventory = {str(p.relative_to(out)): sha256(p) for p in sorted(out.rglob("*.json"))}
    (out / "SHA256SUMS.json").write_text(json.dumps(inventory, indent=1) + "\n")
    print(json.dumps(report, indent=1))
    print(f"-> {out}")


if __name__ == "__main__":
    main()
